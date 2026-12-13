import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';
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
    'wide Android keeps the side-by-side split and no navigation bar',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      await mount(tester, m, size: const Size(1100, 800));
      expect(find.byKey(const ValueKey('touch-nav')), findsNothing);
      expect(find.byKey(const ValueKey('sidebar-grip')), findsOneWidget);
      expect(find.byType(TerminalWorkspace), findsOneWidget);
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(tester.getSize(find.byType(SftpSidebar)).width, lessThan(500));
      // The side-by-side layout has no queue strip either: the queue stays
      // the page behind the SFTP header button.
      expect(find.byKey(const ValueKey('queue-grip')), findsNothing);
      expect(find.text('传输队列'), findsNothing);
      expect(find.byKey(const ValueKey('sftp-queue')), findsOneWidget);
      expect(find.byTooltip('关闭窗口'), findsNothing);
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
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    m.dispose();
  });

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
    'key strip: hidden with the keyboard by default, or kept right under the terminal',
    (tester) => onAndroid(() async {
      final m = demoWithoutTiles();
      var preference = true;
      await mount(
        tester,
        m,
        keyboard: 0,
        keybar: (_, keyboardOpen) =>
            touchKeybarShows(
              keyboardOpen: keyboardOpen,
              hideWhenKeyboardClosed: preference,
            )
            ? const SizedBox(key: ValueKey('touch-keybar'), height: 66)
            : const SizedBox.shrink(),
      );
      final keybar = find.byKey(const ValueKey('touch-keybar'));
      // Default preference, keyboard closed: no strip.
      expect(keybar, findsNothing);
      // The user turned the hiding off: the strip stays with the keyboard
      // closed, directly under the terminal pane and above the navigation
      // and status line, which keep their places.
      preference = false;
      m.changed();
      await tester.pumpAndSettle();
      expect(keybar, findsOneWidget);
      final nav = find.byKey(const ValueKey('touch-nav'));
      expect(nav, findsOneWidget);
      expect(
        tester.getBottomLeft(keybar).dy,
        tester.getTopLeft(nav).dy,
        reason: 'the strip sits right above the bottom navigation',
      );
      expect(find.text('UI 原型 · 模拟数据'), findsOneWidget);
      // The keyboard opens: navigation and status step aside, and the strip
      // ends exactly at the top edge of the IME, as with the default.
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      expect(nav, findsNothing);
      expect(find.text('UI 原型 · 模拟数据'), findsNothing);
      expect(tester.getBottomLeft(keybar).dy, 900 - 300);
      expect(keybar, findsOneWidget);
      // Back to the default with the keyboard closed: gone again, at once.
      tester.view.viewInsets = const FakeViewPadding();
      preference = true;
      m.changed();
      await tester.pumpAndSettle();
      expect(keybar, findsNothing);
      expect(nav, findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );
}
