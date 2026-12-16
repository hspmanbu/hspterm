import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart' show quietNoticeNotifier;
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/local_files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/platform/touch_shell.dart';

/// Android bottom navigation before any connection: 终端 and SFTP are greyed
/// and a tap says 请先连接主机 instead of opening an empty pane; 本地文件
/// works without a host. Once a host is connected the two unlock, and a
/// pane tab leaves the quick-connect page for the workbench.
void main() {
  Future<void> mount(WidgetTester tester, WorkbenchModel model) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(480, 900);
    tester.view.viewInsets = const FakeViewPadding();
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: PrototypeApp(
          model: model,
          terminalBuilder: (_, _) =>
              const SizedBox.expand(key: ValueKey('fake-terminal')),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Color? tint(WidgetTester tester, String id) => tester
      .widget<Icon>(
        find.descendant(
          of: find.byKey(ValueKey('touch-nav-$id')),
          matching: find.byType(Icon),
        ),
      )
      .color;

  testWidgets(
    'Android: without a connection 终端 and SFTP are greyed and say 请先连接主机; 本地文件 opens',
    (tester) async {
      touchShellOverride = true;
      addTearDown(() => touchShellOverride = null);
      final m = WorkbenchModel();
      expect(m.sessions, isEmpty);
      expect(m.startPage, isTrue);
      await mount(tester, m);
      expect(find.byKey(const ValueKey('touch-nav')), findsOneWidget);
      // The start page is up; the pane tabs are dimmed, the others not.
      expect(find.text('开始新的连接'), findsOneWidget);
      final terminal = tint(tester, 'terminal')!, sftp = tint(tester, 'sftp')!;
      final local = tint(tester, 'local')!, hosts = tint(tester, 'hosts')!;
      expect(terminal, sftp);
      expect(terminal, isNot(local));
      expect(hosts, local);
      // Tapping a locked tab: the hint, and nothing opens.
      await tester.tap(find.byKey(const ValueKey('touch-nav-terminal')));
      await tester.pumpAndSettle();
      expect(find.text('请先连接主机'), findsOneWidget);
      // The hint SnackBar floats above the navigation, so the tabs stay
      // tappable while it shows.
      expect(
        tester.getRect(find.text('请先连接主机')).bottom,
        lessThanOrEqualTo(
          tester.getRect(find.byKey(const ValueKey('touch-nav'))).top,
        ),
      );
      expect(find.byKey(const ValueKey('fake-terminal')), findsNothing);
      expect(
        find.byKey(const ValueKey('touch-nav-terminal')).first,
        findsOneWidget,
      );
      expect(
        tester
            .widget<Semantics>(
              find
                  .ancestor(
                    of: find.byKey(const ValueKey('touch-nav-terminal')),
                    matching: find.byType(Semantics),
                  )
                  .first,
            )
            .properties
            .enabled,
        isFalse,
      );
      await tester.tap(find.byKey(const ValueKey('touch-nav-sftp')));
      await tester.pumpAndSettle();
      expect(find.text('请先连接主机'), findsOneWidget);
      expect(find.byType(FilesPanel), findsNothing);
      expect(find.byType(LocalFilesPanel), findsNothing);
      expect(m.sidebar, isTrue, reason: 'nothing changed');
      // The hint goes away on its own.
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(find.text('请先连接主机'), findsNothing);
      // 本地文件 needs no host.
      await tester.tap(find.byKey(const ValueKey('touch-nav-local')));
      await tester.pumpAndSettle();
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      // The pane's caption and the tab's label.
      expect(find.text('本地文件'), findsNWidgets(2));
      expect(m.localFiles, isTrue);
      expect(find.text('请先连接主机'), findsNothing);
      expect(find.text('请先连接主机'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'Android: once a host is connected the tabs unlock, and a pane tab leaves the quick-connect page',
    (tester) async {
      touchShellOverride = true;
      addTearDown(() => touchShellOverride = null);
      final m = WorkbenchModel();
      await mount(tester, m);
      // Locked before the first host.
      final locked = tint(tester, 'sftp')!;
      expect(locked, isNot(tint(tester, 'hosts')));
      // Connect from the start page: the workbench appears, both tabs lit
      // like the other entries.
      m.openHost(m.hosts.first);
      m.changed();
      await tester.pumpAndSettle();
      expect(m.sessions, hasLength(1));
      expect(tint(tester, 'sftp'), tint(tester, 'hosts'));
      expect(tint(tester, 'sftp'), isNot(locked));
      await tester.tap(find.byKey(const ValueKey('touch-nav-sftp')));
      await tester.pumpAndSettle();
      expect(find.text('请先连接主机'), findsNothing);
      expect(find.byType(FilesPanel), findsOneWidget);
      // The + strip's new tab puts the quick-connect page up with the
      // session still there: 终端 / SFTP / 本地文件 return to the workbench.
      m.newTab();
      await tester.pumpAndSettle();
      expect(m.startPage, isTrue);
      expect(find.text('开始新的连接'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('touch-nav-terminal')));
      await tester.pumpAndSettle();
      expect(m.startPage, isFalse);
      expect(find.byKey(const ValueKey('fake-terminal')), findsOneWidget);
      expect(find.text('开始新的连接'), findsNothing);
      m.newTab();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('touch-nav-local')));
      await tester.pumpAndSettle();
      expect(m.startPage, isFalse);
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      m.newTab();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('touch-nav-sftp')));
      await tester.pumpAndSettle();
      expect(m.startPage, isFalse);
      expect(find.byType(FilesPanel), findsOneWidget);
      // The last session closed: the tabs lock again.
      m.closeTab(m.tabs.single.id);
      m.changed();
      await tester.pumpAndSettle();
      expect(m.sessions, isEmpty);
      expect(tint(tester, 'terminal'), locked);
      expect(tint(tester, 'sftp'), locked);
      await tester.tap(find.byKey(const ValueKey('touch-nav-terminal')));
      await tester.pumpAndSettle();
      expect(find.text('请先连接主机'), findsOneWidget);
      expect(find.byType(FilesPanel), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets('desktop: the touch navigation and its lock do not exist', (
    tester,
  ) async {
    expect(touchShellOverride, isNull);
    // The process-wide quiet notice of an earlier touch test must not
    // count as a desktop element here.
    quietNoticeNotifier.value = null;
    final m = WorkbenchModel();
    await mount(tester, m);
    expect(find.byKey(const ValueKey('touch-nav')), findsNothing);
    expect(find.text('请先连接主机'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('nav-hosts')));
    await tester.pumpAndSettle();
    expect(find.text('请先连接主机'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    m.dispose();
  });
}
