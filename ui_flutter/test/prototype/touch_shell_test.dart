import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart' show quietNoticeNotifier;
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/local_files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/queue.dart';
import 'package:hspterm/prototype/tabs.dart';
import 'package:hspterm/prototype/workspace.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/workbench/touch_keybar_settings.dart';

const _task = MethodChannel('hspterm/android_task');

Future<void> mount(
  WidgetTester tester,
  WorkbenchModel model, {
  Size size = const Size(480, 900),
  double keyboard = 0,
  Widget Function(BuildContext, bool)? keybar,
  Future<bool?> Function(MethodCall)? native,
  ValueChanged<double>? onPanelWidthSettled,
  ValueListenable<double>? uiScale,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
  addTearDown(tester.view.reset);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_task, native);
  addTearDown(() => messenger.setMockMethodCallHandler(_task, null));
  await tester.pumpWidget(
    PrototypeApp(
      model: model,
      // The mock terminal preview's desktop toolbar overflows at phone
      // widths (pre-existing, unrelated to the shell); the real app builds
      // LiveTerminalSurface here.
      terminalBuilder: (_, _) =>
          const SizedBox.expand(key: ValueKey('fake-terminal')),
      touchKeybarBuilder: keybar,
      onPanelWidthSettled: onPanelWidthSettled,
      uiScale: uiScale,
    ),
  );
  await tester.pumpAndSettle();
}

/// The demo workspace's mock transfer rows overflow their fixed height in
/// the test font (pre-existing prototype issue); the shell tests need the
/// sessions, not the tiles.
WorkbenchModel demoWithoutTiles() {
  final m = WorkbenchModel()..demo();
  m.transfers.clear();
  return m;
}

Future<void> onAndroid(Future<void> Function() body) async {
  touchShellOverride = true;
  try {
    await body();
  } finally {
    touchShellOverride = null;
  }
}

Future<void> back(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'narrow: one pane at a time with bottom navigation',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      await mount(tester, m);
      expect(find.byKey(const ValueKey('touch-nav')), findsOneWidget);
      // The default open SFTP panel now covers the terminal instead of sharing
      // the row with it; the desktop rail and grips are gone.
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(find.byType(TerminalWorkspace), findsNothing);
      expect(find.byKey(const ValueKey('sidebar-grip')), findsNothing);
      expect(find.byKey(const ValueKey('expand-sftp')), findsNothing);
      expect(tester.getSize(find.byType(SftpSidebar)).width, 480);
      // No queue area under the file list: the list owns the whole pane and
      // the queue is only the page behind the SFTP header button.
      expect(find.byKey(const ValueKey('queue-grip')), findsNothing);
      expect(find.text('传输队列'), findsNothing);
      expect(
        tester.getSize(find.byType(FilesPanel)).height,
        tester.getSize(find.byType(SftpSidebar)).height,
      );
      // No desktop window chrome on the touch shell.
      expect(find.byTooltip('关闭窗口'), findsNothing);
      expect(find.byTooltip('最小化窗口'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('touch-nav-terminal')));
      await tester.pumpAndSettle();
      expect(m.sidebar, isFalse);
      expect(find.byKey(const ValueKey('fake-terminal')), findsOneWidget);
      expect(find.byType(FilesPanel), findsNothing);

      await tester.tap(find.byKey(const ValueKey('touch-nav-sftp')));
      await tester.pumpAndSettle();
      expect(m.sidebar, isTrue);
      expect(m.queueMaximized, isFalse);
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(find.byType(TerminalWorkspace), findsNothing);
      // The queue has no bottom-bar entry any more: the SFTP panel's own
      // button opens it, and the queue's restore button returns.
      expect(find.byKey(const ValueKey('touch-nav-queue')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('sftp-queue')));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isTrue);
      expect(find.byType(TerminalWorkspace), findsNothing);
      // The queue page fills the pane; the file list is not above it.
      expect(find.byType(FilesPanel), findsNothing);
      expect(find.text('传输队列'), findsOneWidget);
      await tester.tap(find.byTooltip('队列在侧栏内最大化'));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isFalse);
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(find.text('传输队列'), findsNothing);
      expect(find.byKey(const ValueKey('queue-grip')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'narrow: 退出应用 asks first, then shuts down and finishes the task',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      final calls = <String>[];
      await mount(
        tester,
        m,
        native: (call) async {
          calls.add(call.method);
          return true;
        },
      );
      final sessions = m.sessions.length;
      // The bottom bar offers the exit instead of the queue.
      expect(find.byKey(const ValueKey('touch-nav-exit')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('touch-nav-exit')));
      await tester.pumpAndSettle();
      expect(find.text('退出 HSPTerm 原型？'), findsOneWidget);
      // Cancelled: nothing is closed, finished or reconnected.
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      expect(m.sessions, hasLength(sessions));
      expect(find.byKey(const ValueKey('touch-nav-exit')), findsOneWidget);
      // Confirmed: the ordered shutdown runs, then the activity finishes.
      await tester.tap(find.byKey(const ValueKey('touch-nav-exit')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('退出'),
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, ['finish']);
      expect(find.text('退出 HSPTerm 原型？'), findsNothing);
      // Never the background hook, never a system back/exit through the
      // back-key policy.
      expect(calls, isNot(contains('moveTaskToBack')));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'narrow: a new session shows its terminal, not the SFTP pane',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel();
      await mount(tester, m);
      expect(m.touchNarrow, isTrue);
      expect(m.sidebar, isTrue);
      await tester.tap(find.byKey(const ValueKey('home-收藏主机-web')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(m.sessions, hasLength(1));
      expect(m.sidebar, isFalse);
      expect(find.byKey(const ValueKey('fake-terminal')), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'narrow: host page shows the list or the form, never both',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..show(WorkPage.hosts);
      await mount(tester, m);
      expect(find.byKey(const ValueKey('host-search')), findsOneWidget);
      expect(find.byKey(const ValueKey('host-form-back')), findsNothing);
      expect(find.byKey(const ValueKey('host-list-grip')), findsNothing);
      await tester.tap(find.byKey(ValueKey('host-row-${m.hosts.first.id}')));
      // The row also recognises a double tap, so the single tap is deferred.
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('host-search')), findsNothing);
      expect(find.byKey(const ValueKey('host-form-back')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('host-form-back')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('host-search')), findsOneWidget);
      expect(find.byKey(const ValueKey('host-form-back')), findsNothing);
      // The system back key leaves the secondary page for the workspace.
      await back(tester);
      expect(m.page, WorkPage.workspace);
      expect(find.byKey(const ValueKey('touch-nav-terminal')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'wide Android keeps the side-by-side split and no navigation bar, with the fixed rail',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      await mount(tester, m, size: const Size(1100, 800));
      expect(find.byKey(const ValueKey('touch-nav')), findsNothing);
      // The fixed left rail with the three panel entries replaces the
      // desktop's collapsed-strip icons.
      final rail = find.byKey(const ValueKey('touch-rail'));
      expect(rail, findsOneWidget);
      expect(tester.getRect(rail).left, 0);
      expect(tester.getRect(rail).width, 46);
      for (final id in ['sftp', 'queue', 'local']) {
        expect(find.byKey(ValueKey('touch-rail-$id')), findsOneWidget);
      }
      expect(find.byKey(const ValueKey('expand-sftp')), findsNothing);
      // No temporary maximize on the touch shell: the terminal always keeps
      // the remaining width beside the panel.
      expect(find.byKey(const ValueKey('maximize-files')), findsNothing);
      expect(find.byKey(const ValueKey('sidebar-grip')), findsOneWidget);
      expect(find.byType(TerminalWorkspace), findsOneWidget);
      expect(find.byType(FilesPanel), findsOneWidget);
      // The remembered default: about 380dp, beside the rail.
      final panel = tester.getRect(find.byType(SftpSidebar));
      expect(panel.width, 380);
      expect(panel.left, 46);
      final terminal = tester.getRect(
        find.byKey(const ValueKey('fake-terminal')),
      );
      expect(terminal.left, greaterThanOrEqualTo(panel.right));
      expect(terminal.right, greaterThan(1090));
      expect(terminal.right, lessThanOrEqualTo(1100));
      // The side-by-side layout has no queue strip either: the queue is the
      // rail's own panel entry.
      expect(find.byKey(const ValueKey('queue-grip')), findsNothing);
      expect(find.byType(TransferQueue), findsNothing);
      expect(find.byTooltip('关闭窗口'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'landscape: 退出 sits on the rail under 本地文件 and runs the bottom bar\'s exit flow — confirm, shutdown, finish',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      final calls = <String>[];
      await mount(
        tester,
        m,
        size: const Size(1100, 800),
        native: (call) async {
          calls.add(call.method);
          return true;
        },
      );
      // The landscape shell has no bottom bar; the rail carries the exit.
      final exit = find.byKey(const ValueKey('touch-rail-exit'));
      expect(exit, findsOneWidget);
      expect(find.byKey(const ValueKey('touch-nav-exit')), findsNothing);
      expect(
        find.descendant(of: exit, matching: find.text('退出')),
        findsOneWidget,
      );
      final local = tester.getRect(
        find.byKey(const ValueKey('touch-rail-local')),
      );
      final rect = tester.getRect(exit);
      expect(rect.top, greaterThan(local.bottom), reason: 'under 本地文件');
      final rail = tester.getRect(find.byKey(const ValueKey('touch-rail')));
      expect(rect.left, rail.left);
      expect(rect.right, rail.right);
      // Never a panel entry: nothing is selected for it.
      expect(
        tester
            .widget<Semantics>(
              find.ancestor(of: exit, matching: find.byType(Semantics)).first,
            )
            .properties
            .selected,
        isNull,
      );
      final sessions = m.sessions.length;
      await tester.tap(exit);
      await tester.pumpAndSettle();
      expect(find.text('退出 HSPTerm 原型？'), findsOneWidget);
      // Cancelled: nothing is closed, finished or reconnected.
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      expect(m.sessions, hasLength(sessions));
      expect(exit, findsOneWidget);
      // Confirmed: the ordered shutdown runs, then the activity finishes.
      await tester.tap(exit);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('退出'),
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, ['finish']);
      expect(find.text('退出 HSPTerm 原型？'), findsNothing);
      // Never the background hook, never a system back/exit through the
      // back-key policy.
      expect(calls, isNot(contains('moveTaskToBack')));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'landscape rail: the three panels switch, the open one is highlighted, a second tap collapses it',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      await mount(tester, m, size: const Size(1100, 800));
      bool selected(String id) => tester
          .widget<Semantics>(
            find
                .ancestor(
                  of: find.byKey(ValueKey('touch-rail-$id')),
                  matching: find.byType(Semantics),
                )
                .first,
          )
          .properties
          .selected!;
      Color tint(String id) => tester
          .widget<Icon>(
            find.descendant(
              of: find.byKey(ValueKey('touch-rail-$id')),
              matching: find.byType(Icon),
            ),
          )
          .color!;
      // SFTP open by default: its entry lit, the queue's and 本地文件's not.
      expect(selected('sftp'), isTrue);
      expect(selected('queue'), isFalse);
      expect(selected('local'), isFalse);
      expect(tint('sftp'), isNot(tint('queue')));
      expect(find.byType(FilesPanel), findsOneWidget);
      double terminalLeft() =>
          tester.getRect(find.byKey(const ValueKey('fake-terminal'))).left;
      final open = terminalLeft();
      expect(open, greaterThan(46 + 380));
      // 传输队列: a panel of its own beside the terminal — the queue itself,
      // never inside the SFTP panel.
      await tester.tap(find.byKey(const ValueKey('touch-rail-queue')));
      await tester.pumpAndSettle();
      expect(selected('queue'), isTrue);
      expect(selected('sftp'), isFalse);
      expect(selected('local'), isFalse);
      expect(find.byType(SftpSidebar), findsNothing);
      expect(find.byType(FilesPanel), findsNothing);
      expect(find.byType(TransferQueue), findsOneWidget);
      // The rail's own label and the queue's header both read 传输队列.
      expect(find.text('传输队列'), findsNWidgets(2));
      expect(find.byType(TerminalWorkspace), findsOneWidget);
      expect(terminalLeft(), open, reason: 'the panel kept its width');
      // 本地文件 takes the panel's place the same way.
      await tester.tap(find.byKey(const ValueKey('touch-rail-local')));
      await tester.pumpAndSettle();
      expect(selected('local'), isTrue);
      expect(selected('queue'), isFalse);
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      expect(find.byType(TransferQueue), findsNothing);
      expect(find.byType(TransferQueue), findsNothing);
      // Tapping the entry in front collapses the panel: no entry is lit and
      // the terminal takes everything right of the rail.
      await tester.tap(find.byKey(const ValueKey('touch-rail-local')));
      await tester.pumpAndSettle();
      expect(m.sidebar, isFalse);
      expect(selected('sftp'), isFalse);
      expect(selected('queue'), isFalse);
      expect(selected('local'), isFalse);
      expect(find.byKey(const ValueKey('sidebar-grip')), findsNothing);
      expect(find.byType(LocalFilesPanel), findsNothing);
      // Right of the rail (plus the terminal area's own 4dp padding and
      // 1dp pane border).
      expect(terminalLeft(), 51);
      expect(terminalLeft(), lessThan(open));
      // SFTP opens again on its entry; the queue's restore button inside the
      // panel returns to the files like before.
      await tester.tap(find.byKey(const ValueKey('touch-rail-sftp')));
      await tester.pumpAndSettle();
      expect(selected('sftp'), isTrue);
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(terminalLeft(), open);
      await tester.tap(find.byKey(const ValueKey('sftp-queue')));
      await tester.pumpAndSettle();
      expect(selected('queue'), isTrue);
      expect(find.byType(TransferQueue), findsOneWidget);
      expect(find.byType(SftpSidebar), findsNothing);
      // The queue page's own button hands the panel back to the files.
      await tester.tap(find.byKey(const ValueKey('maximize-queue')));
      await tester.pumpAndSettle();
      expect(selected('sftp'), isTrue);
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'landscape start page: the rail stands beside 开始新的连接 — SFTP and the queue greyed without a host, 本地文件 opens the panel while the page stays; a second tap and the back key close it',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel();
      final settled = <double>[];
      await mount(
        tester,
        m,
        size: const Size(1100, 800),
        onPanelWidthSettled: settled.add,
      );
      expect(m.sessions, isEmpty);
      // The page fills the terminal area; the rail stands at the left edge
      // exactly as beside the workbench, and nothing else does.
      expect(find.text('开始新的连接'), findsOneWidget);
      final rail = find.byKey(const ValueKey('touch-rail'));
      expect(rail, findsOneWidget);
      expect(tester.getRect(rail).left, 0);
      expect(tester.getRect(rail).width, 46);
      expect(find.byKey(const ValueKey('touch-nav')), findsNothing);
      expect(find.byType(TerminalWorkspace), findsNothing);
      expect(find.byKey(const ValueKey('fake-terminal')), findsNothing);
      expect(find.byKey(const ValueKey('sidebar-grip')), findsNothing);
      double pageLeft() => tester.getRect(find.text('开始新的连接')).left;
      expect(pageLeft(), greaterThan(46));
      expect(tester.getRect(find.byType(StartPage)).right, 1100);
      // SFTP and the queue are greyed like the phone's tabs (a tap says
      // 请先连接主机 and opens nothing); 本地文件 is not.
      bool enabled(String id) => tester
          .widget<Semantics>(
            find
                .ancestor(
                  of: find.byKey(ValueKey('touch-rail-$id')),
                  matching: find.byType(Semantics),
                )
                .first,
          )
          .properties
          .enabled!;
      bool selected(String id) => tester
          .widget<Semantics>(
            find
                .ancestor(
                  of: find.byKey(ValueKey('touch-rail-$id')),
                  matching: find.byType(Semantics),
                )
                .first,
          )
          .properties
          .selected!;
      Color tint(String id) => tester
          .widget<Icon>(
            find.descendant(
              of: find.byKey(ValueKey('touch-rail-$id')),
              matching: find.byType(Icon),
            ),
          )
          .color!;
      expect(enabled('sftp'), isFalse);
      expect(enabled('queue'), isFalse);
      expect(enabled('local'), isTrue);
      final lockedTint = tint('sftp');
      expect(tint('sftp'), tint('queue'));
      expect(tint('local'), isNot(tint('sftp')));
      await tester.tap(find.byKey(const ValueKey('touch-rail-sftp')));
      await tester.pumpAndSettle();
      expect(find.text('请先连接主机'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('touch-rail-queue')));
      await tester.pumpAndSettle();
      expect(find.text('请先连接主机'), findsOneWidget);
      expect(find.byType(FilesPanel), findsNothing);
      expect(find.byType(TransferQueue), findsNothing);
      expect(find.byKey(const ValueKey('sidebar-grip')), findsNothing);
      expect(find.text('开始新的连接'), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
      await tester.pumpAndSettle();
      expect(find.text('请先连接主机'), findsNothing);
      // 本地文件: the panel opens at its remembered width beside the page,
      // which keeps the terminal area — there is no session to show there.
      await tester.tap(find.byKey(const ValueKey('touch-rail-local')));
      await tester.pumpAndSettle();
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      expect(find.text('开始新的连接'), findsOneWidget);
      expect(find.byType(TerminalWorkspace), findsNothing);
      expect(m.startPage, isTrue);
      expect(m.sidebar, isTrue);
      expect(m.localFiles, isTrue);
      final panel = tester.getRect(find.byType(LocalFilesSidebar));
      expect(panel.left, 46);
      expect(panel.width, 380);
      expect(pageLeft(), greaterThanOrEqualTo(panel.right));
      expect(tester.getRect(find.byType(StartPage)).right, 1100);
      final grip = find.byKey(const ValueKey('sidebar-grip'));
      expect(tester.getRect(grip).left, panel.right);
      // Only 本地文件 is lit.
      expect(selected('local'), isTrue);
      expect(selected('sftp'), isFalse);
      expect(selected('queue'), isFalse);
      // The boundary drags as in the workbench and reports the width.
      final pageBefore = pageLeft();
      await tester.drag(grip, const Offset(60, 0));
      await tester.pumpAndSettle();
      expect(m.sidebarWidth, greaterThan(380));
      expect(settled.last, m.sidebarWidth);
      expect(pageLeft() - pageBefore, greaterThan(55));
      expect(find.text('开始新的连接'), findsOneWidget);
      // A second tap collapses the panel: the page alone with the rail.
      await tester.tap(find.byKey(const ValueKey('touch-rail-local')));
      await tester.pumpAndSettle();
      expect(m.sidebar, isFalse);
      expect(find.byType(LocalFilesPanel), findsNothing);
      expect(grip, findsNothing);
      expect(selected('local'), isFalse);
      expect(pageLeft(), lessThan(pageBefore));
      expect(tester.getRect(find.byType(StartPage)).left, 46);
      expect(find.text('开始新的连接'), findsOneWidget);
      // The system back closes the panel first: the page stays and nothing
      // is armed for the background.
      await tester.tap(find.byKey(const ValueKey('touch-rail-local')));
      await tester.pumpAndSettle();
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      await back(tester);
      expect(m.sidebar, isFalse);
      expect(find.byType(LocalFilesPanel), findsNothing);
      expect(m.startPage, isTrue);
      expect(find.text('开始新的连接'), findsOneWidget);
      expect(find.textContaining('再按一次'), findsNothing);
      // Connecting from the page opens the workbench: the page goes, the
      // rail stays, and the panel stays as it was (closed).
      await tester.tap(find.byKey(const ValueKey('home-收藏主机-web')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(m.sessions, hasLength(1));
      expect(m.startPage, isFalse);
      expect(find.text('开始新的连接'), findsNothing);
      expect(find.byType(TerminalWorkspace), findsOneWidget);
      expect(rail, findsOneWidget);
      expect(find.byType(FilesPanel), findsNothing);
      expect(find.byType(LocalFilesPanel), findsNothing);
      // The + strip's new tab puts the page back with the session behind
      // it: SFTP and the queue unlock, the page stands alone (nothing lit,
      // no panel), and a tap on SFTP leaves it for the workbench.
      m.newTab();
      await tester.pumpAndSettle();
      expect(m.startPage, isTrue);
      expect(find.text('开始新的连接'), findsOneWidget);
      expect(enabled('sftp'), isTrue);
      expect(enabled('queue'), isTrue);
      expect(tint('sftp'), isNot(lockedTint));
      expect(
        tint('sftp'),
        tint('local'),
        reason: 'lit like every unlocked entry',
      );
      expect(selected('sftp'), isFalse);
      expect(selected('local'), isFalse);
      expect(find.byType(LocalFilesPanel), findsNothing);
      expect(find.byType(TerminalWorkspace), findsNothing);
      // With 本地文件 open beside the page, a session pane tap still
      // reaches the workbench: the page goes and that panel opens.
      await tester.tap(find.byKey(const ValueKey('touch-rail-local')));
      await tester.pumpAndSettle();
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      expect(find.text('开始新的连接'), findsOneWidget);
      expect(m.startPage, isTrue);
      await tester.tap(find.byKey(const ValueKey('touch-rail-sftp')));
      await tester.pumpAndSettle();
      expect(m.startPage, isFalse);
      expect(find.text('开始新的连接'), findsNothing);
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(find.byType(LocalFilesPanel), findsNothing);
      expect(find.byType(TerminalWorkspace), findsOneWidget);
      expect(selected('sftp'), isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'turning to landscape with 本地文件 open and no host keeps the panel and puts the start page beside it',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel();
      await mount(tester, m);
      await tester.tap(find.byKey(const ValueKey('touch-nav-local')));
      await tester.pumpAndSettle();
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      expect(find.text('开始新的连接'), findsNothing);
      expect(m.startPage, isFalse);
      tester.view.physicalSize = const Size(1100, 800);
      await tester.pumpAndSettle();
      // No terminal exists to fill the area: the quick-connect page does,
      // and the panel stays where it was beside the rail.
      expect(find.text('开始新的连接'), findsOneWidget);
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      expect(find.byType(TerminalWorkspace), findsNothing);
      expect(find.byKey(const ValueKey('touch-rail')), findsOneWidget);
      final panel = tester.getRect(find.byType(LocalFilesSidebar));
      expect(panel.left, 46);
      expect(panel.width, 380);
      expect(
        tester.getRect(find.text('开始新的连接')).left,
        greaterThanOrEqualTo(panel.right),
      );
      // Back to the phone: the one-pane layout again, the pane still open
      // in front (no start page).
      tester.view.physicalSize = const Size(480, 900);
      await tester.pumpAndSettle();
      expect(find.text('开始新的连接'), findsNothing);
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      expect(tester.getSize(find.byType(LocalFilesSidebar)).width, 480);
      expect(find.byKey(const ValueKey('touch-rail')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'turning the phone switches between the bottom navigation and the rail with no other change',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      await mount(tester, m, size: const Size(1100, 800));
      expect(find.byKey(const ValueKey('touch-rail')), findsOneWidget);
      expect(find.byKey(const ValueKey('touch-nav')), findsNothing);
      expect(m.touchNarrow, isFalse);
      // Portrait: the one-pane layout at once — the breakpoints read the
      // view, which does not notify, so the shell must follow the window
      // by itself.
      tester.view.physicalSize = const Size(480, 900);
      await tester.pumpAndSettle();
      expect(m.touchNarrow, isTrue);
      expect(find.byKey(const ValueKey('touch-rail')), findsNothing);
      expect(find.byKey(const ValueKey('touch-nav')), findsOneWidget);
      expect(tester.getSize(find.byType(SftpSidebar)).width, 480);
      expect(find.byType(TerminalWorkspace), findsNothing);
      // Landscape again: the rail and the side-by-side split return.
      tester.view.physicalSize = const Size(1100, 800);
      await tester.pumpAndSettle();
      expect(m.touchNarrow, isFalse);
      expect(find.byKey(const ValueKey('touch-rail')), findsOneWidget);
      expect(find.byKey(const ValueKey('touch-nav')), findsNothing);
      expect(find.byType(TerminalWorkspace), findsOneWidget);
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(tester.getRect(find.byType(SftpSidebar)).width, 380);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'landscape: the panel boundary drags, the terminal keeps the rest, and the settled width is reported',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      final settled = <double>[];
      await mount(
        tester,
        m,
        size: const Size(1100, 800),
        onPanelWidthSettled: settled.add,
      );
      final before = m.sidebarWidth;
      expect(before, 380);
      final terminalBefore = tester.getRect(
        find.byKey(const ValueKey('fake-terminal')),
      );
      await tester.drag(
        find.byKey(const ValueKey('sidebar-grip')),
        const Offset(60, 0),
      );
      await tester.pumpAndSettle();
      expect(m.sidebarWidth, greaterThan(before));
      expect(settled.last, m.sidebarWidth);
      final terminalAfter = tester.getRect(
        find.byKey(const ValueKey('fake-terminal')),
      );
      expect(
        terminalAfter.left - terminalBefore.left,
        closeTo(m.sidebarWidth - before, .5),
      );
      expect(terminalAfter.right, greaterThan(1090));
      expect(terminalAfter.right, lessThanOrEqualTo(1100));
      // Narrower again: bounded by the panel's own minimum.
      await tester.drag(
        find.byKey(const ValueKey('sidebar-grip')),
        const Offset(-400, 0),
      );
      await tester.pumpAndSettle();
      expect(m.sidebarWidth, 276);
      expect(settled.last, 276);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets('desktop keeps its shell regardless of the window width', (
    tester,
  ) async {
    expect(touchShellOverride, isNull);
    final m = demoWithoutTiles();
    var built = 0;
    await mount(
      tester,
      m,
      size: const Size(1000, 1300),
      keybar: (_, _) {
        built++;
        return const SizedBox(key: ValueKey('touch-keybar'), height: 80);
      },
      keyboard: 300,
    );
    expect(find.byKey(const ValueKey('touch-nav')), findsNothing);
    expect(find.byKey(const ValueKey('touch-keybar')), findsNothing);
    expect(built, 0);
    expect(find.byType(TerminalWorkspace), findsOneWidget);
    expect(find.byType(FilesPanel), findsOneWidget);
    expect(find.byKey(const ValueKey('sidebar-grip')), findsOneWidget);
    expect(find.byTooltip('关闭窗口'), findsOneWidget);
    expect(find.byWidgetPredicate((w) => w is PopScope), findsNothing);
    expect(find.byKey(const ValueKey('sftp-download-line')), findsNothing);
    // The desktop title bar keeps its icon and caption, the group-layout
    // icon, and its application menu has no merged terminal entries.
    expect(find.text('HSPTerm'), findsOneWidget);
    expect(find.byIcon(Icons.terminal), findsOneWidget);
    expect(find.byTooltip('标签组布局'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('app-menu')));
    await tester.pumpAndSettle();
    expect(find.text('当前终端端口转发'), findsNothing);
    expect(find.text('远端资源与进程 · 可选'), findsNothing);
    expect(find.text('配置同步 / 导入导出 · 原型'), findsOneWidget);
    await tester.tapAt(const Offset(990, 1290));
    await tester.pumpAndSettle();
    // The new-tab button flows inside the scrolling tab area, as before.
    final strip = find.byType(TerminalTabStrip);
    final scroller = find.descendant(
      of: strip,
      matching: find.byType(SingleChildScrollView),
    );
    expect(scroller, findsOneWidget);
    expect(
      find.descendant(
        of: scroller,
        matching: find.byKey(const ValueKey('new-terminal')),
      ),
      findsOneWidget,
    );
    // Fixed desktop card width: (1000 - 6 - 56 - 12 - 40 - 32) / 3 → clamp 150
    // (+ the card's 2 leading margin, which the keyed draggable spans).
    for (final t in m.tabs) {
      expect(tester.getSize(find.byKey(ValueKey('tab-${t.id}'))).width, 152.0);
    }
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    m.dispose();
  });

  testWidgets(
    'narrow: tab strip shows every title in full at one width, keeps + pinned, drops the split icon and caption, and carries the terminal entries in the application menu',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      await mount(tester, m);
      await tester.tap(find.byKey(const ValueKey('touch-nav-terminal')));
      await tester.pumpAndSettle();
      // The bar starts with the host manager: no app icon, no caption.
      expect(tester.getTopLeft(find.byKey(const ValueKey('nav-hosts'))).dx, 6);
      expect(find.text('HSPTerm'), findsNothing);
      expect(find.byIcon(Icons.terminal), findsNothing);
      // No group-layout icon; its three terminal entries moved into the
      // application menu, and nothing about splitting remains there.
      expect(find.byTooltip('标签组布局'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('app-menu')));
      await tester.pumpAndSettle();
      expect(find.text('当前终端端口转发'), findsOneWidget);
      expect(find.text('应用内 Agent · 限时授权'), findsOneWidget);
      expect(find.text('远端资源与进程 · 可选'), findsOneWidget);
      expect(find.textContaining('分屏'), findsNothing);
      // Picking one runs the mock's own answer, exactly like the icon did
      // (a quiet notice, which the narrow shell shows in no status box).
      await tester.tap(find.text('远端资源与进程 · 可选'));
      await tester.pumpAndSettle();
      expect(quietNoticeNotifier.value?.message, contains('模拟终端不探测远端资源'));

      // Titles of different lengths: every card as wide as the widest needs
      // (the test font is 11.25 per glyph: 9 glyphs + chrome stay under the
      // half-strip cap).
      final names = ['web', 'gateway-1', 'db 主机'];
      for (final (i, t) in m.tabs.indexed) {
        t.name = names[i];
      }
      m.changed();
      await tester.pumpAndSettle();
      RenderParagraph title(TerminalTab t) =>
          tester.renderObject<RenderParagraph>(
            find.descendant(
              of: find.byKey(ValueKey('tab-${t.id}')),
              matching: find.byType(Text),
            ),
          );
      final widths = {
        for (final t in m.tabs)
          tester.getSize(find.byKey(ValueKey('tab-${t.id}'))).width,
      };
      expect(widths, hasLength(1), reason: 'one uniform card width');
      for (final t in m.tabs) {
        expect(
          title(t).didExceedMaxLines,
          isFalse,
          reason: 'full title: ${t.name}',
        );
      }
      // Wider than the old fixed minimum: the longest title needed it.
      expect(widths.single, greaterThan(90));
      // The new-tab button stands outside the scrolling area, at the right
      // edge of the strip, before the strip's own session menu and the
      // application menu (34).
      final plus = find.byKey(const ValueKey('new-terminal'));
      expect(plus, findsOneWidget);
      expect(tester.getTopRight(plus).dx, closeTo(480 - 34 - 32, .5));
      final scroller = find.descendant(
        of: find.byType(TerminalTabStrip),
        matching: find.byType(SingleChildScrollView),
      );
      expect(
        find.descendant(of: scroller, matching: plus),
        findsNothing,
        reason: 'not inside the scrolling tab area',
      );
      final plusLeft = tester.getTopLeft(plus);
      // More tabs than fit: the area scrolls, the button stays put.
      final before = m.tabs.length;
      for (var i = 0; i < 4; i++) {
        m.openHost(m.hosts[i % m.hosts.length]);
      }
      m.changed();
      await tester.pumpAndSettle();
      expect(m.tabs, hasLength(before + 4));
      final controller = tester
          .widget<SingleChildScrollView>(scroller)
          .controller!;
      expect(controller.position.maxScrollExtent, greaterThan(0));
      controller.jumpTo(controller.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(plus), plusLeft);
      // The cards renamed above still read in full; the added ones carry
      // their host's display name plus a peer number, which the half-strip
      // cap ellipsizes — every card alike, one width.
      for (final t in m.tabs.take(before)) {
        expect(
          title(t).didExceedMaxLines,
          isFalse,
          reason: 'full title: ${t.name}',
        );
      }
      expect({
        for (final t in m.tabs)
          tester.getSize(find.byKey(ValueKey('tab-${t.id}'))).width,
      }, hasLength(1));
      // Tapping it opens a new terminal, as before (the mock shows its
      // start page for that).
      await tester.tap(plus);
      await tester.pumpAndSettle();
      expect(m.startPage, isTrue);
      // A title longer than half the strip is the one thing that ellipsizes,
      // and the cap still applies to every card alike.
      m.tabs.first.name =
          'a-very-long-host-name-that-no-phone-can-show-in-full-0123456789';
      m.changed();
      await tester.pumpAndSettle();
      final capped = {
        for (final t in m.tabs)
          tester.getSize(find.byKey(ValueKey('tab-${t.id}'))).width,
      };
      expect(capped, hasLength(1));
      final stripWidth = 480 - 6 - 30 - 34;
      // The keyed draggable spans the card's 2 leading margin as well.
      expect(capped.single, closeTo((stripWidth - 32 - 30) * .5 + 2, .5));
      expect(title(m.tabs.first).didExceedMaxLines, isTrue);
      expect(tester.getTopLeft(plus), plusLeft);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'narrow: SFTP footer names the downloads in progress and leads to the queue; hidden otherwise',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      await mount(tester, m);
      // The mock queue's tiles overflow their fixed height in the test
      // font (pre-existing); the footer counts every download, so these
      // belong to a session whose tiles the "current session" queue omits.
      final other = m.sessions.firstWhere((s) => s.id != m.focus!.id).id;
      m.allTasks = false;
      m.changed();
      await tester.pumpAndSettle();
      // Nothing downloads: no footer.
      expect(find.byKey(const ValueKey('sftp-download-line')), findsNothing);
      // An upload alone does not count.
      final upload = DemoTransfer(
        't-up',
        other,
        'notes.txt',
        true,
        TransferState.active,
        .2,
      );
      m.transfers.add(upload);
      m.changed();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-download-line')), findsNothing);
      // A download starts: the footer shows at the bottom of the file list.
      final download = DemoTransfer(
        't-down',
        other,
        'backup.tar.gz',
        false,
        TransferState.active,
        .3,
      );
      m.transfers.add(download);
      m.changed();
      await tester.pumpAndSettle();
      final line = find.byKey(const ValueKey('sftp-download-line'));
      expect(line, findsOneWidget);
      expect(find.text('正在下载 1 个文件'), findsOneWidget);
      // Directly above the bottom navigation, spanning the pane.
      expect(
        tester.getRect(line).bottom,
        tester.getRect(find.byKey(const ValueKey('touch-nav'))).top,
      );
      expect(tester.getRect(line).left, 0);
      expect(tester.getRect(line).right, 480);
      // The file list ends where the footer begins.
      expect(
        tester.getRect(find.byType(FilesPanel)).bottom,
        tester.getRect(line).top,
      );
      // Its button opens the queue page; the footer belongs to the file
      // list alone and is not repeated there.
      await tester.tap(find.byKey(const ValueKey('sftp-download-queue')));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isTrue);
      expect(find.text('传输队列'), findsOneWidget);
      expect(line, findsNothing);
      await tester.tap(find.byTooltip('队列在侧栏内最大化'));
      await tester.pumpAndSettle();
      expect(line, findsOneWidget);
      // A second download: counted, mock has no speed to show.
      m.transfers.add(
        DemoTransfer(
          't-down-2',
          other,
          'assets/',
          false,
          TransferState.active,
          .1,
          folder: true,
        ),
      );
      m.changed();
      await tester.pumpAndSettle();
      expect(find.text('正在下载 2 个文件'), findsOneWidget);
      // Both finish: the footer goes away at once.
      m.setTransfer(['t-down', 't-down-2'], TransferState.complete);
      await tester.pumpAndSettle();
      expect(line, findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'back key: panel first, then arm, then background without exit',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      final calls = <String>[];
      await mount(
        tester,
        m,
        native: (call) async {
          calls.add(call.method);
          return true;
        },
      );
      expect(find.byWidgetPredicate((w) => w is PopScope), findsOneWidget);
      final sessions = m.sessions.length;
      expect(m.sidebar, isTrue);
      // 1. The open SFTP panel closes first.
      await back(tester);
      expect(m.sidebar, isFalse);
      expect(m.page, WorkPage.workspace);
      expect(find.textContaining('再按一次'), findsNothing);
      // 2. Terminal in front: the first press only arms.
      await back(tester);
      expect(find.textContaining('再按一次返回键退到后台'), findsOneWidget);
      expect(calls, isEmpty);
      // 3. The second press moves the task to the background; nothing is
      //    closed, exited or reconnected.
      await back(tester);
      expect(calls, ['moveTaskToBack']);
      expect(m.sessions, hasLength(sessions));
      expect(m.isClosing, isFalse);
      expect(find.text('退出 HSPTerm？'), findsNothing);
      expect(find.byType(TerminalWorkspace), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'back key: without the native hook the session is kept',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      var pops = 0;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'popSystemNavigator') pops++;
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      // What the engine answers when the Kotlin side is absent.
      await mount(
        tester,
        m,
        native: (call) async => throw MissingPluginException('no native side'),
      );
      m.sidebar = false;
      m.changed();
      await tester.pumpAndSettle();
      await back(tester);
      expect(find.textContaining('再按一次'), findsOneWidget);
      await back(tester);
      // No SystemNavigator.pop (which would finish the activity), no exit.
      expect(pops, 0);
      expect(m.isClosing, isFalse);
      expect(m.sessions, hasLength(3));
      expect(find.textContaining('尚未接入'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'keybar sits right above the IME and the shell yields space',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      var open = false;
      await mount(
        tester,
        m,
        keyboard: 300,
        keybar: (_, keyboardOpen) {
          open = keyboardOpen;
          return keyboardOpen
              ? const SizedBox(key: ValueKey('touch-keybar'), height: 84)
              : const SizedBox.shrink();
        },
      );
      // The SFTP pane is up first with the keyboard over it: no terminal on
      // screen, so the shell asks for no strip (it never sits over the SFTP
      // area).
      expect(m.sidebar, isTrue);
      expect(open, isFalse);
      expect(find.byKey(const ValueKey('touch-keybar')), findsNothing);
      // The terminal comes to the front (the navigation is hidden while the
      // keyboard is up, so the pane switches like the bottom tab would):
      // the strip sits right above the IME.
      m.sidebar = false;
      m.changed();
      await tester.pumpAndSettle();
      expect(open, isTrue);
      final keybar = find.byKey(const ValueKey('touch-keybar'));
      expect(keybar, findsOneWidget);
      // Bottom edge of the strip == top edge of the keyboard.
      expect(tester.getBottomLeft(keybar).dy, 900 - 300);
      // Navigation and status line step aside while typing.
      expect(find.byKey(const ValueKey('touch-nav')), findsNothing);
      expect(find.text('UI 原型 · 模拟数据'), findsNothing);
      // With the keyboard closed the shell restores both and asks for no strip.
      tester.view.viewInsets = const FakeViewPadding();
      await tester.pumpAndSettle();
      expect(open, isFalse);
      expect(keybar, findsNothing);
      expect(find.byKey(const ValueKey('touch-nav')), findsOneWidget);
      expect(find.text('UI 原型 · 模拟数据'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'key strip: stays under the terminal by default, hides with the keyboard on request, and never shows over the SFTP panel',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      var hide = false;
      await mount(
        tester,
        m,
        keyboard: 0,
        keybar: (_, keyboardOpen) =>
            touchKeybarShows(
              keyboardOpen: keyboardOpen,
              hideWhenKeyboardClosed: hide,
              terminalInFront: touchKeybarTerminalInFront(m),
            )
            ? const SizedBox(key: ValueKey('touch-keybar'), height: 66)
            : const SizedBox.shrink(),
      );
      final keybar = find.byKey(const ValueKey('touch-keybar'));
      // Default preference, keyboard closed: the SFTP pane is up first, and
      // the strip has no terminal to reach there.
      expect(m.sidebar, isTrue);
      expect(keybar, findsNothing);
      // The terminal comes to the front: the strip sits directly under the
      // terminal pane and above the navigation and status line, which keep
      // their places.
      await tester.tap(find.byKey(const ValueKey('touch-nav-terminal')));
      await tester.pumpAndSettle();
      expect(keybar, findsOneWidget);
      final nav = find.byKey(const ValueKey('touch-nav'));
      expect(nav, findsOneWidget);
      expect(
        tester.getBottomLeft(keybar).dy,
        tester.getTopLeft(nav).dy,
        reason: 'the strip sits right above the bottom navigation',
      );
      // Back to the SFTP pane with the keyboard closed: the strip steps
      // aside again; the queue page behind the SFTP button too.
      await tester.tap(find.byKey(const ValueKey('touch-nav-sftp')));
      await tester.pumpAndSettle();
      expect(keybar, findsNothing);
      await tester.tap(find.byKey(const ValueKey('sftp-queue')));
      await tester.pumpAndSettle();
      expect(keybar, findsNothing);
      // The keyboard opens over the SFTP panel (editing the path): the strip
      // belongs under the terminal area alone and never invades the SFTP
      // pane, so it does not show there.
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      expect(nav, findsNothing);
      expect(keybar, findsNothing, reason: 'no terminal on screen');
      // The terminal comes to the front with the keyboard still open: the
      // strip sits right above the IME.
      m.sidebar = false;
      m.queueMaximized = false;
      m.changed();
      await tester.pumpAndSettle();
      expect(keybar, findsOneWidget);
      expect(tester.getBottomLeft(keybar).dy, 900 - 300);
      // Keyboard closed, terminal in front again: the strip stays under the
      // terminal by default; the user asked the strip to hide with the
      // keyboard: gone at once.
      tester.view.viewInsets = const FakeViewPadding();
      await tester.pumpAndSettle();
      expect(keybar, findsOneWidget);
      hide = true;
      m.changed();
      await tester.pumpAndSettle();
      expect(keybar, findsNothing);
      expect(nav, findsOneWidget);
      // ...and with the keyboard open it shows regardless.
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      expect(keybar, findsOneWidget);
      expect(tester.getBottomLeft(keybar).dy, 900 - 300);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'landscape: the key strip sits under the terminal area alone, never under the side panel',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      await mount(
        tester,
        m,
        size: const Size(1100, 800),
        keyboard: 300,
        keybar: (_, keyboardOpen) => keyboardOpen
            ? const SizedBox(key: ValueKey('touch-keybar'), height: 33)
            : const SizedBox.shrink(),
      );
      final keybar = find.byKey(const ValueKey('touch-keybar'));
      final panel = tester.getRect(find.byType(SftpSidebar));
      final terminal = tester.getRect(
        find.byKey(const ValueKey('fake-terminal')),
      );
      // Right under the terminal, spanning the terminal column only: its
      // left edge is the panel's right edge, its right edge the terminal
      // area's (the wide layout keeps its status line below while typing).
      expect(keybar, findsOneWidget);
      final strip = tester.getRect(keybar);
      final status = tester.getRect(
        find.byKey(const ValueKey('workbench-status-bar')),
      );
      // Directly under the terminal area (the fake pane sits inside the
      // workspace's own padding and border).
      expect(strip.top, tester.getRect(find.byType(TerminalWorkspace)).bottom);
      expect(strip.top, terminal.bottom + 6);
      expect(strip.bottom, status.top);
      // The panel's right edge plus the 7dp boundary grip.
      expect(strip.left, panel.right + 7);
      // ...to the window's right edge (the workspace has its own padding).
      expect(strip.right, 1100);
      // Collapsing the panel moves the strip's left edge with the terminal.
      await tester.tap(find.byKey(const ValueKey('touch-rail-sftp')));
      await tester.pumpAndSettle();
      expect(tester.getRect(keybar).left, 46);
      expect(tester.getRect(keybar).right, 1100);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'interface scale: layout and text scale together, breakpoints count the width before it',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      final scale = ValueNotifier<double>(1.0);
      addTearDown(scale.dispose);
      await mount(tester, m, size: const Size(1100, 800), uiScale: scale);
      // The MediaQuery the shell's own widgets see (the scaled one inside
      // the root, not the window's).
      Size mediaSize() => MediaQuery.sizeOf(
        tester.element(find.byKey(const ValueKey('touch-rail'))),
      );
      double dpr() => MediaQuery.devicePixelRatioOf(
        tester.element(find.byKey(const ValueKey('touch-rail'))),
      );
      expect(mediaSize(), const Size(1100, 800));
      expect(dpr(), 1.0);
      // 2.0: the shell lays out for a 550x400 window and paints it twice as
      // large — the 46dp rail covers 92 window pixels, the whole 800px
      // height included.
      scale.value = 2.0;
      await tester.pumpAndSettle();
      expect(mediaSize(), const Size(550, 400));
      expect(dpr(), 2.0);
      final rail = tester.getRect(find.byKey(const ValueKey('touch-rail')));
      expect(rail.width, 92);
      expect(rail.left, 0);
      // The 44dp title bar above it is 88 window pixels at 2.0; the status
      // line below takes the rest.
      expect(rail.top, 88);
      expect(
        rail.bottom,
        tester.getRect(find.byKey(const ValueKey('workbench-status-bar'))).top,
      );
      // A 1100-wide window is landscape before the scale: the rail stays,
      // no bottom navigation, even though the scaled width is 550 (< 600).
      expect(find.byKey(const ValueKey('touch-rail')), findsOneWidget);
      expect(find.byKey(const ValueKey('touch-nav')), findsNothing);
      expect(find.byType(TerminalWorkspace), findsOneWidget);
      expect(find.byType(FilesPanel), findsOneWidget);
      // The panel's 380dp are 760 window pixels; the terminal gets the rest
      // up to the window's right edge.
      // 276 scaled dp: the scaled window (550) leaves the terminal no more.
      expect(tester.getRect(find.byType(SftpSidebar)).width, 552);
      final terminal = tester.getRect(
        find.byKey(const ValueKey('fake-terminal')),
      );
      // (the workspace padding and pane border are scaled too: 12px)
      expect(terminal.right, greaterThan(1080));
      expect(terminal.right, lessThanOrEqualTo(1100));
      // A tap lands where the enlarged entry is drawn.
      await tester.tap(find.byKey(const ValueKey('touch-rail-queue')));
      await tester.pumpAndSettle();
      expect(find.byType(TransferQueue), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      m.dispose();

      // A phone in portrait stays the narrow one-pane layout at any scale:
      // 480dp before the scale, 240dp after, still no rail.
      final phone = demoWithoutTiles();
      await mount(tester, phone, size: const Size(480, 900), uiScale: scale);
      final nav = find.byKey(const ValueKey('touch-nav'));
      expect(nav, findsOneWidget);
      expect(find.byKey(const ValueKey('touch-rail')), findsNothing);
      expect(MediaQuery.sizeOf(tester.element(nav)), const Size(240, 450));
      expect(phone.touchNarrow, isTrue);
      // 1.0 is the identity.
      scale.value = 1.0;
      await tester.pumpAndSettle();
      expect(MediaQuery.sizeOf(tester.element(nav)), const Size(480, 900));
      expect(nav, findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      phone.dispose();
    }),
  );
}
