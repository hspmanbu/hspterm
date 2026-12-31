import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/local_files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/queue.dart';
import 'package:hspterm/workbench/local_files_model.dart';

/// The icon rail's panel switching on the desktop: SFTP and 本地文件 are one
/// panel slot that the rail swaps. Round-8 regression — the swap rebuilt the
/// panel (a new State, a new ScrollController) and every list came back at
/// the top. Now each panel keeps its element for the workbench's life: the
/// scroll offset (and with it every other piece of panel state) survives a
/// switch to the other list, the queue, and a collapse/reopen; a fresh
/// start (a new element) is at the top, nothing is persisted.

/// The demo workspace without its transfer tiles (they overflow their fixed
/// height in the test font — a pre-existing prototype issue unrelated to the
/// rail).
WorkbenchModel _demo() {
  final m = WorkbenchModel()..demo();
  m.transfers.clear();
  m.focus!.disconnected = false;
  return m;
}

/// A local directory long enough to scroll in the panel.
class ManyStore extends MemoryLocalStorage {
  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async => [
    for (var i = 0; i < 120; i++)
      LocalEntry(
        name: 'entry-$i.txt',
        directory: false,
        size: 100 + i,
        modifiedMillis: 1765400000000 + i,
      ),
  ];
}

Finder rail(String id) => find.byKey(ValueKey('side-rail-$id'));

final localPanel = find.byType(LocalFilesPanel);
final sftpPanel = find.byType(FilesPanel);

/// The local panel counted whether on stage or offstage.
final localPanelAlive = find.byType(LocalFilesPanel, skipOffstage: false);

/// Whether the keyboard focus sits inside the local panel.
bool get focusInLocalPanel =>
    FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<LocalFilesPanel>() !=
    null;

/// The long list of a panel that is on stage: its vertical scroll position.
ScrollableState verticalScroll(WidgetTester tester, Finder panel) => tester
    .stateList<ScrollableState>(
      find.descendant(of: panel, matching: find.byType(Scrollable)),
    )
    .firstWhere(
      (s) =>
          s.position.axis == Axis.vertical && s.position.maxScrollExtent > 500,
    );

double offset(WidgetTester tester, Finder panel) =>
    verticalScroll(tester, panel).position.pixels;

Future<void> mount(WidgetTester tester, WorkbenchModel model) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1200, 800);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    PrototypeApp(
      model: model,
      terminalBuilder: (_, _) =>
          const SizedBox.expand(key: ValueKey('fake-terminal')),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  tearDown(() => quietNoticeNotifier.value = null);

  testWidgets('switching SFTP ↔ 本地文件 keeps each list where it was scrolled', (
    tester,
  ) async {
    final m = _demo();
    m.localStore = LocalFilesController(backend: ManyStore());
    m.focus!.files.addAll([
      for (var i = 0; i < 120; i++)
        DemoFile('many-$i', 'remote-$i.txt', size: '1 KB', kind: '文本'),
    ]);
    await mount(tester, m);
    try {
      // 本地文件 in front, scrolled down.
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      expect(localPanel, findsOneWidget);
      final localState = tester.state(localPanel);
      // A press on a row gives the list the keyboard focus.
      await tester.tapAt(
        tester.getCenter(find.byKey(const ValueKey('local-file-entry-5.txt'))),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(focusInLocalPanel, isTrue);
      verticalScroll(tester, localPanel).position.jumpTo(200);
      await tester.pump();
      expect(offset(tester, localPanel), 200);

      // SFTP in front: the local panel is offstage, not gone — and it gave
      // up the focus, so a hidden list never takes Delete / F2; SFTP
      // scrolled to a different place.
      await tester.tap(rail('sftp'));
      await tester.pumpAndSettle();
      expect(
        localPanel,
        findsNothing,
        reason: 'offstage while SFTP is in front',
      );
      expect(localPanelAlive, findsOneWidget, reason: 'still alive');
      expect(
        focusInLocalPanel,
        isFalse,
        reason: 'the hidden list has no focus',
      );
      expect(sftpPanel, findsOneWidget);
      final sftpState = tester.state(sftpPanel);
      verticalScroll(tester, sftpPanel).position.jumpTo(150);
      await tester.pump();
      expect(offset(tester, sftpPanel), 150);

      // Back to 本地文件: the same State, the same offset.
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      expect(localPanel, findsOneWidget);
      expect(sftpPanel, findsNothing);
      expect(tester.state(localPanel), same(localState));
      expect(offset(tester, localPanel), 200, reason: 'not back at the top');

      // And back to SFTP: likewise.
      await tester.tap(rail('sftp'));
      await tester.pumpAndSettle();
      expect(tester.state(sftpPanel), same(sftpState));
      expect(offset(tester, sftpPanel), 150);

      // The queue in between (a panel of its own, which also maximizes the
      // queue page inside the SFTP panel) leaves both where they were.
      await tester.tap(rail('queue'));
      await tester.pumpAndSettle();
      expect(find.byType(TransferQueue), findsOneWidget);
      expect(localPanel, findsNothing);
      expect(sftpPanel, findsNothing);
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      expect(offset(tester, localPanel), 200);
      await tester.tap(rail('sftp'));
      await tester.pumpAndSettle();
      expect(tester.state(sftpPanel), same(sftpState));
      expect(
        offset(tester, sftpPanel),
        150,
        reason: 'the list outlived the queue page',
      );

      // Collapsing the panel (the lit entry again) and reopening it keeps
      // the list too: the element stays, only the slot goes offstage.
      await tester.tap(rail('sftp'));
      await tester.pumpAndSettle();
      expect(sftpPanel, findsNothing);
      expect(localPanelAlive, findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(rail('sftp'));
      await tester.pumpAndSettle();
      expect(sftpPanel, findsOneWidget);
      expect(tester.state(sftpPanel), same(sftpState));
      expect(offset(tester, sftpPanel), 150);
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      expect(localPanel, findsOneWidget);
      expect(tester.state(localPanel), same(localState));
      expect(offset(tester, localPanel), 200);
    } finally {
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }
  });

  testWidgets(
    'a fresh start of the panels begins at the top: nothing is persisted',
    (tester) async {
      final m = _demo();
      m.localStore = LocalFilesController(backend: ManyStore());
      m.focus!.files.addAll([
        for (var i = 0; i < 120; i++)
          DemoFile('many-$i', 'remote-$i.txt', size: '1 KB', kind: '文本'),
      ]);
      await mount(tester, m);
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      verticalScroll(tester, localPanel).position.jumpTo(200);
      await tester.pump();
      await tester.tap(rail('sftp'));
      await tester.pumpAndSettle();
      verticalScroll(tester, sftpPanel).position.jumpTo(150);
      await tester.pump();
      expect(tester.takeException(), isNull);

      // The workbench is rebuilt (the app restarted with the same model
      // state: the panel open with SFTP in front): new panel elements,
      // every list at the top.
      await tester.pumpWidget(const SizedBox());
      await mount(tester, m);
      try {
        // Whichever list the model remembered in front, bring SFTP up
        // without toggling it closed.
        if (sftpPanel.evaluate().isEmpty) {
          await tester.tap(rail('sftp'));
          await tester.pumpAndSettle();
        }
        expect(sftpPanel, findsOneWidget);
        expect(offset(tester, sftpPanel), 0);
        await tester.tap(rail('local'));
        await tester.pumpAndSettle();
        expect(offset(tester, localPanel), 0);
      } finally {
        await tester.pumpWidget(const SizedBox());
        m.dispose();
      }
    },
  );
}
