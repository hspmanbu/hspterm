import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/queue.dart';

/// Android touch SFTP: the list scrolls with the finger, a long press starts
/// multi-select with an action bar, a tap opens; a lost connection shows a
/// banner whose button reconnects the same tab by hand; the queue is a page
/// behind the header button, never a strip under the list; the row being
/// renamed stays visible, keyboard included.
Future<void> onAndroid(Future<void> Function() body) async {
  touchShellOverride = true;
  try {
    await body();
  } finally {
    touchShellOverride = null;
  }
}

String? lastNotice() => quietNoticeNotifier.value?.message;

/// A demo session whose listing is long enough to scroll.
void longListing(TerminalSession source) {
  for (var i = 0; i < 60; i++) {
    source.files.add(
      DemoFile('extra-$i', 'extra-$i.txt', size: '1 KB', byteSize: 1024),
    );
  }
}

Future<void> mount(WidgetTester tester, WorkbenchModel m) async {
  await tester.pumpWidget(
    MaterialApp(
      home: AnimatedBuilder(
        animation: m,
        builder: (_, _) => Scaffold(
          body: SizedBox(
            width: 400,
            child: FilesPanel(model: m, pane: m.focus!),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// A point inside a row's name cell. The rows are wider than the phone
/// viewport (six columns), so their geometric centre lies under the vertical
/// scrollbar track, whose own tap gesture pages the list.
Offset rowPoint(WidgetTester tester, Finder row) =>
    tester.getTopLeft(row) + const Offset(40, 16);

ScrollPosition listPosition(WidgetTester tester) => tester
    .state<ScrollableState>(
      find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first,
    )
    .position;

Finder row(String name) => find.byKey(ValueKey('file-$name'));

/// Long press at a point (the touch kind, like a finger).
Future<void> longPressAt(WidgetTester tester, Offset at) async {
  final gesture = await tester.startGesture(at, kind: PointerDeviceKind.touch);
  await tester.pump(kLongPressTimeout + kPressTimeout);
  await gesture.up();
}

void main() {
  testWidgets(
    'Android: a drag scrolls the list and selects nothing',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      longListing(m.focus!);
      await mount(tester, m);
      final position = listPosition(tester);
      expect(position.maxScrollExtent, greaterThan(0));
      final first = row('extra-0.txt');
      expect(first, findsOneWidget);
      final drag = await tester.startGesture(
        rowPoint(tester, first),
        kind: PointerDeviceKind.touch,
      );
      // Moving past the touch slop is a scroll, never a press-select or a
      // drag of the row.
      for (var i = 1; i <= 24; i++) {
        await drag.moveBy(const Offset(0, -12));
        await tester.pump();
      }
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(find.textContaining('已选'), findsNothing);
      await drag.up();
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(0));
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(find.textContaining('已选'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: long press multi-selects, tap toggles, cancel leaves',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      longListing(m.focus!);
      await mount(tester, m);
      final first = row('extra-0.txt'), second = row('extra-1.txt');
      // A press without movement selects nothing until the long press fires.
      final press = await tester.startGesture(
        rowPoint(tester, first),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump();
      expect(find.textContaining('已选'), findsNothing);
      await press.cancel();
      await tester.pumpAndSettle();
      // Long press: multi-select with that entry and the action bar.
      await longPressAt(tester, rowPoint(tester, first));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsOneWidget);
      expect(find.text('已选 1'), findsOneWidget);
      // The action bar: 移动 / 复制 / 粘贴 / 下载到本地文件 / 重命名 / 删除 /
      // 更多 — no plain 下载 button any more.
      for (final action in [
        'move',
        'copy',
        'paste',
        'download-local',
        'rename',
        'delete',
        'more',
      ]) {
        expect(
          find.byKey(ValueKey('sftp-action-$action')),
          findsOneWidget,
          reason: action,
        );
      }
      expect(find.byKey(const ValueKey('sftp-action-download')), findsNothing);
      IconButton pasteButton() => tester.widget<IconButton>(
        find.descendant(
          of: find.byKey(const ValueKey('sftp-action-paste')),
          matching: find.byType(IconButton),
        ),
      );
      expect(
        pasteButton().onPressed,
        isNull,
        reason: 'nothing to paste before a 复制',
      );
      // In multi-select a tap toggles instead of opening.
      await tester.tapAt(
        rowPoint(tester, second),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('已选 2'), findsOneWidget);
      IconButton renameButton() => tester.widget<IconButton>(
        find.descendant(
          of: find.byKey(const ValueKey('sftp-action-rename')),
          matching: find.byType(IconButton),
        ),
      );
      expect(
        renameButton().onPressed,
        isNull,
        reason: 'rename needs exactly one entry',
      );
      expect(find.textContaining('模拟文件预览'), findsNothing);
      await tester.tapAt(
        rowPoint(tester, second),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('已选 1'), findsOneWidget);
      // Cancel leaves multi-select.
      await tester.tap(find.byKey(const ValueKey('sftp-action-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(find.textContaining('已选'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 复制 fills the clipboard and enables 粘贴; 粘贴 copies into the directory shown',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      await mount(tester, m);
      final file = source.files.firstWhere((f) => !f.folder);
      await longPressAt(tester, rowPoint(tester, row(file.name)));
      await tester.pumpAndSettle();
      IconButton pasteButton() => tester.widget<IconButton>(
        find.descendant(
          of: find.byKey(const ValueKey('sftp-action-paste')),
          matching: find.byType(IconButton),
        ),
      );
      expect(pasteButton().onPressed, isNull);
      await tester.tap(find.byKey(const ValueKey('sftp-action-copy')));
      await tester.pumpAndSettle();
      // The selection bar closed after the action; a new long press shows
      // the bar with 粘贴 enabled now.
      expect(lastNotice(), contains('模拟文件剪贴板：1 项'));
      await longPressAt(tester, rowPoint(tester, row(file.name)));
      await tester.pumpAndSettle();
      expect(pasteButton().onPressed, isNotNull);
      // Navigate to another mock folder, long press the parent row's sibling
      // and paste there: the mock listing gains "… 副本" entries.
      final folder = source.files.firstWhere((f) => f.folder);
      await tester.tap(find.byKey(const ValueKey('sftp-action-cancel')));
      await tester.pumpAndSettle();
      await tester.tapAt(
        rowPoint(tester, row(folder.name)),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(source.path, isNot('/home/ubuntu/project'));
      await longPressAt(tester, rowPoint(tester, row(source.files.first.name)));
      await tester.pumpAndSettle();
      expect(pasteButton().onPressed, isNotNull);
      await tester.tap(find.byKey(const ValueKey('sftp-action-paste')));
      await tester.pumpAndSettle();
      expect(lastNotice(), contains('仅演示粘贴列表'));
      expect(source.files.where((f) => f.name.contains(' 副本')), hasLength(1));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 移动 picks a folder of this host from its root and moves there (mock)',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      source.directories['/'] = [
        DemoFile('/home', 'home', folder: true, kind: '文件夹'),
        DemoFile('/var', 'var', folder: true, kind: '文件夹'),
      ];
      await mount(tester, m);
      final file = source.files.firstWhere((f) => !f.folder);
      final name = file.name;
      await longPressAt(tester, rowPoint(tester, row(name)));
      await tester.pumpAndSettle();
      expect(find.byTooltip('移动到…'), findsNothing);
      expect(find.byTooltip('复制到…'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('sftp-action-move')));
      await tester.pumpAndSettle();
      // The picker starts at the remote root with its folders.
      expect(
        find.byKey(const ValueKey('remote-move-target-path')),
        findsOneWidget,
      );
      expect(find.text('移动 1 项到…'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('remote-move-target-folder-home')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('remote-move-target-folder-var')),
        findsOneWidget,
      );
      // Walking into a folder: the breadcrumb follows, 上级 returns.
      await tester.tap(
        find.byKey(const ValueKey('remote-move-target-folder-home')),
      );
      await tester.pumpAndSettle();
      expect(find.text('home'), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('remote-move-target-up')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('remote-move-target-folder-var')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('remote-move-target-confirm')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('remote-move-target-path')),
        findsNothing,
      );
      expect(lastNotice(), contains('模拟移动到 /var'));
      // The mock moved the entry: gone from the listing, present in /var.
      expect(source.files.where((f) => f.name == name), isEmpty);
      expect(
        source.directories['/var']!.where((f) => f.name == name),
        hasLength(1),
      );
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 更多 offers 打开为 under 打开 and 发送到本地文件',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      await mount(tester, m);
      final file = source.files.firstWhere((f) => !f.folder);
      await longPressAt(tester, rowPoint(tester, row(file.name)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sftp-action-more')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('file-menu-open-as')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('file-menu-send-local')),
        findsOneWidget,
      );
      // 打开为 sits right below 打开 in the menu column.
      final open = tester
          .getCenter(find.widgetWithText(MenuItemButton, '打开'))
          .dy;
      final openAs = tester.getCenter(find.text('打开为')).dy;
      final download = tester
          .getCenter(find.widgetWithText(MenuItemButton, '下载'))
          .dy;
      expect(open, lessThan(openAs));
      expect(openAs, lessThan(download));
      await tester.tap(find.byKey(const ValueKey('file-menu-open-as')));
      await tester.pumpAndSettle();
      for (final choice in ['text', 'media', 'package', 'other']) {
        expect(
          find.byKey(ValueKey('open-as-$choice')),
          findsOneWidget,
          reason: choice,
        );
      }
      // Mock: the choice names the MIME candidates it would offer.
      await tester.tap(find.byKey(const ValueKey('open-as-media')));
      await tester.pumpAndSettle();
      expect(lastNotice(), contains('作为 [audio/*, video/*] 打开'));
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: a tap enters a folder or opens a file',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      await mount(tester, m);
      final folder = source.files.firstWhere((f) => f.folder);
      final before = source.path;
      await tester.tapAt(
        rowPoint(tester, row(folder.name)),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(source.path, isNot(before));
      final file = source.files.firstWhere((f) => !f.folder);
      await tester.tapAt(
        rowPoint(tester, row(file.name)),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      // Mock listings open the demo preview instead of a real file.
      expect(find.textContaining('模拟文件预览'), findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: the queue opens from the SFTP panel',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      await mount(tester, m);
      expect(m.queueMaximized, isFalse);
      await tester.tap(find.byKey(const ValueKey('sftp-queue')));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: a lost connection shows a banner; the button reconnects by hand',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      await mount(tester, m);
      expect(
        find.byKey(const ValueKey('sftp-disconnected-banner')),
        findsNothing,
      );
      source.disconnected = true;
      m.changed();
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('sftp-disconnected-banner')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('sftp-reconnect')), findsOneWidget);
      expect(source.disconnected, isTrue, reason: 'no automatic reconnect');
      // The button is the same manual entry the terminal surface offers.
      await tester.tap(find.byKey(const ValueKey('sftp-reconnect')));
      await tester.pumpAndSettle();
      expect(source.disconnected, isFalse);
      expect(
        find.byKey(const ValueKey('sftp-disconnected-banner')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: before SFTP ever opened, a dropped connection is explained too',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!
        ..sftpEnabled = false
        ..disconnected = true;
      m.changed();
      await mount(tester, m);
      expect(
        find.byKey(const ValueKey('sftp-disconnected-banner')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('sftp-reconnect')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('sftp-reconnect')));
      await tester.pumpAndSettle();
      expect(source.disconnected, isFalse);
      expect(
        find.byKey(const ValueKey('sftp-disconnected-banner')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets('desktop: a press still selects at once and has no touch bar', (
    tester,
  ) async {
    expect(touchShellOverride, isNull);
    final m = WorkbenchModel()..demo();
    longListing(m.focus!);
    await mount(tester, m);
    expect(find.byKey(const ValueKey('sftp-queue')), findsNothing);
    final first = row('extra-0.txt');
    final press = await tester.startGesture(
      rowPoint(tester, first),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump();
    expect(find.textContaining('已选 1'), findsOneWidget);
    await press.cancel();
    await tester.pumpAndSettle();
    await longPressAt(tester, rowPoint(tester, first));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    m.dispose();
  });

  testWidgets(
    'Android: no queue strip under the file list; the header button opens the queue page',
    (tester) => onAndroid(() async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(480, 900);
      tester.view.viewInsets = const FakeViewPadding();
      addTearDown(tester.view.reset);
      final m = WorkbenchModel()..demo();
      // The demo tiles overflow their fixed height in the test font
      // (pre-existing prototype issue); the queue page itself is what
      // matters here.
      m.transfers.clear();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AnimatedBuilder(
              animation: m,
              builder: (_, _) => SftpSidebar(model: m),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // The file list owns the whole panel: no grip, no queue below it.
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(find.byKey(const ValueKey('queue-grip')), findsNothing);
      expect(find.byType(TransferQueue), findsNothing);
      expect(find.text('传输队列'), findsNothing);
      expect(tester.getSize(find.byType(FilesPanel)).height, 900);
      // The header button is the entry to the queue.
      expect(find.byKey(const ValueKey('sftp-queue')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('sftp-queue')));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isTrue);
      expect(find.byType(TransferQueue), findsOneWidget);
      expect(find.text('传输队列'), findsOneWidget);
      expect(find.byType(FilesPanel), findsNothing);
      expect(tester.getSize(find.byType(TransferQueue)).height, 900);
      // The queue's own restore button returns to the list, again without a
      // strip.
      await tester.tap(find.byKey(const ValueKey('maximize-queue')));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isFalse);
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(find.byType(TransferQueue), findsNothing);
      expect(find.byKey(const ValueKey('queue-grip')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: the renamed row is revealed, again once the keyboard is up',
    (tester) => onAndroid(() async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(480, 900);
      tester.view.viewInsets = const FakeViewPadding();
      addTearDown(tester.view.reset);
      final m = WorkbenchModel()..demo();
      longListing(m.focus!);
      await mount(tester, m);
      final position = listPosition(tester);
      Rect viewport() => tester.getRect(find.byType(ListView));
      bool inside(Finder finder, Rect rect) {
        final box = tester.getRect(finder);
        return box.top >= rect.top - 0.5 && box.bottom <= rect.bottom + 0.5;
      }

      // Select a row near the top, then scroll it far out of the list's
      // lazy cache window before asking for the rename.
      final target = row('extra-19.txt');
      await longPressAt(tester, rowPoint(tester, target));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsOneWidget);
      final drag = await tester.startGesture(
        const Offset(200, 700),
        kind: PointerDeviceKind.touch,
      );
      for (var i = 1; i <= 75; i++) {
        await drag.moveBy(const Offset(0, -14));
        await tester.pump();
      }
      await drag.up();
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(1000));
      expect(target, findsNothing, reason: 'the row left the cache window');

      // The editor opens on a row that is not even built at that moment.
      await tester.tap(find.byKey(const ValueKey('sftp-action-rename')));
      await tester.pumpAndSettle();
      final editor = find.byKey(const ValueKey('inline-rename-field'));
      expect(editor, findsOneWidget);
      expect(find.text('extra-19.txt'), findsWidgets);
      // Centred in the list viewport (row centre 643 minus half of ~830).
      expect(position.pixels, closeTo(228, 40), reason: 'scrolled back up');
      expect(inside(editor, viewport()), isTrue);
      // Centred in the list viewport, not merely peeking over an edge.
      expect(
        (tester.getRect(editor).center.dy - viewport().center.dy).abs(),
        lessThan(120),
      );

      // The soft keyboard takes the lower 520px of the screen; the list
      // shrinks with it and the row is brought back into what is left.
      final before = viewport();
      tester.view.viewInsets = const FakeViewPadding(bottom: 520);
      await tester.pumpAndSettle();
      final shrunk = viewport();
      expect(shrunk.height, lessThan(before.height - 500));
      expect(shrunk.bottom, lessThanOrEqualTo(900 - 520));
      expect(editor, findsOneWidget);
      expect(inside(editor, shrunk), isTrue, reason: 'not under the keyboard');
      // Comfortably above the keyboard, not just its last pixels: the whole
      // row sits near the middle of what the list has left.
      expect(
        shrunk.bottom - tester.getRect(editor).bottom,
        greaterThan(60),
        reason: 'clear of the keyboard edge',
      );
      // Editing still works there.
      await tester.enterText(editor, 'renamed.txt');
      await tester.pumpAndSettle();
      expect(inside(editor, shrunk), isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets('desktop: the queue strip stays and rename does not scroll', (
    tester,
  ) async {
    expect(touchShellOverride, isNull);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.viewInsets = const FakeViewPadding();
    addTearDown(tester.view.reset);
    final m = WorkbenchModel()..demo();
    longListing(m.focus!);
    m.transfers.clear();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AnimatedBuilder(
            animation: m,
            builder: (_, _) => SftpSidebar(model: m),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Desktop keeps the resizable queue strip under the file list.
    expect(find.byKey(const ValueKey('queue-grip')), findsOneWidget);
    expect(find.byType(TransferQueue), findsOneWidget);
    expect(find.byType(FilesPanel), findsOneWidget);
    expect(find.byKey(const ValueKey('sftp-queue')), findsNothing);
    // Desktop rename leaves the scroll position alone: the reveal belongs
    // to the touch shell only.
    final position = listPosition(tester);
    position.jumpTo(300);
    await tester.pumpAndSettle();
    final pixels = position.pixels;
    await tester.tapAt(rowPoint(tester, row('extra-12.txt')));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inline-rename-field')), findsOneWidget);
    expect(position.pixels, pixels);
    await tester.pumpWidget(const SizedBox());
    m.dispose();
  });
}
