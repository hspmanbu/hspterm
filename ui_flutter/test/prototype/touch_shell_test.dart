import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart' show quietNoticeNotifier;
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';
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
      // is back right above the IME, whatever is in front.
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      expect(nav, findsNothing);
      expect(tester.getBottomLeft(keybar).dy, 900 - 300);
      expect(keybar, findsOneWidget);
      // Keyboard closed, terminal in front again, the user asked the strip
      // to hide with the keyboard: gone at once.
      await tester.tap(find.byTooltip('队列在侧栏内最大化'));
      await tester.pumpAndSettle();
      tester.view.viewInsets = const FakeViewPadding();
      await tester.pumpAndSettle();
      expect(keybar, findsNothing, reason: 'over the files, keyboard closed');
      await tester.tap(find.byKey(const ValueKey('touch-nav-terminal')));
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
}
