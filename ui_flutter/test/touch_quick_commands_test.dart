import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart' show resetAppNoticeDedupe;
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/workspace.dart' show TerminalWorkspace;
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/src/rust/shortcut_settings.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/touch_keybar.dart';
import 'package:hspterm/terminal/view.dart';
import 'package:hspterm/workbench/app.dart';
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/quick_commands.dart';
import 'package:hspterm/workbench/quick_commands_bar.dart';
import 'package:hspterm/workbench/store.dart';
import 'package:hspterm/workbench/touch_quick_commands.dart';

import 'support/fake_backend.dart';
import 'support/quick_commands_fakes.dart';
import 'support/terminal_cleanup.dart';

/// Keys are matched regardless of stage: a row at the very edge of the
/// sheet's list counts as offstage for Flutter's default finder while it
/// is on screen; [Finder.hitTestable] decides visibility where it matters.
Finder _key(String id) => find.byKey(ValueKey(id), skipOffstage: false);
Finder _row(String id) => _key('touch-quick-row-$id');

Future<void> onAndroid(Future<void> Function() body) async {
  touchShellOverride = true;
  try {
    await body();
  } finally {
    touchShellOverride = null;
  }
}

int keyboardShows(WidgetTester tester) => tester.testTextInput.log
    .where((call) => call.method == 'TextInput.show')
    .length;

/// What the sheet handed to the owner: the entry, its expanded text and
/// the Enter override (null: the entry's own flag decides).
final _sent = <(QuickCommand, String, bool?)>[];
final _keys = <TouchKey>[];

/// The sheet over a plain page, opened through the production function with
/// a controller of a few entries beyond the presets: a host-scoped one, a
/// no-Enter one, and one with a variable.
Future<QuickCommandsController> mountSheet(
  WidgetTester tester, {
  bool canSend = true,
  Size size = const Size(480, 900),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final c = fakeController();
  await c.load();
  await c.add(q('scoped', 'pm2 list', hostId: 'web'));
  await c.add(q('noenter', 'tail -f ', sendEnter: false));
  await c.add(q('path', 'cd {path}', group: '导航'));
  _sent.clear();
  _keys.clear();
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => Center(
            child: TextButton(
              key: const ValueKey('open'),
              onPressed: () => showTouchQuickCommandsSheet(
                context,
                controller: c,
                onSend: (command, text, {sendEnter}) =>
                    _sent.add((command, text, sendEnter)),
                onKey: _keys.add,
                hostId: 'web',
                variables: const {'path': '~'},
                canSend: canSend,
                hosts: const [('web', '生产 · Web'), ('api', '生产 · API')],
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    ),
  );
  addTearDown(c.dispose);
  return c;
}

Future<void> open(WidgetTester tester) async {
  await tester.tap(_key('open'));
  await tester.pumpAndSettle();
  expect(_key('touch-quick-sheet'), findsOneWidget);
}

Future<void> longPress(WidgetTester tester, Finder finder) async {
  await tester.longPress(finder);
  await tester.pumpAndSettle();
}

/// The live fixture has no Rust core for the device-local writes the
/// workbench does (the recent list, the layout memory): their transient
/// failure notices float over the bottom of the shell, where the strip is,
/// so they are put away before a tap.
Future<void> quiet(WidgetTester tester, Future<void> Function() settle) async {
  ScaffoldMessenger.maybeOf(tester.element(find.byType(Scaffold).first))
      ?.clearSnackBars();
  await settle();
}

/// Drags the sheet's one scrolling piece to its end, where the footer is.
Future<void> _scrollToEnd(WidgetTester tester) async {
  await tester.drag(
    find
        .descendant(
          of: _key('touch-quick-sheet'),
          matching: find.byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
          ),
        )
        .first,
    const Offset(0, -2000),
  );
  await tester.pumpAndSettle();
}

/// Picks an entry of the long-press menu.
Future<void> pick(WidgetTester tester, String action) async {
  await tester.tap(_key('touch-quick-menu-$action'));
  await tester.pumpAndSettle();
}

/// The list of [scope] (the sheet or the manager) is lazy: scrolls it — by
/// its position, so a row of any size lands whole in a viewport of any
/// size — until the row of [id] (key [prefix] + id) is on screen, whole.
Future<void> reveal(
  WidgetTester tester,
  String id, {
  String scope = 'touch-quick-sheet',
  String prefix = 'touch-quick-row-',
}) async {
  final row = _key('$prefix$id');
  final scrollable = find
      .descendant(
        of: _key(scope),
        matching: find.byWidgetPredicate(
          (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
        ),
      )
      .first;
  final position = tester.state<ScrollableState>(scrollable).position;
  bool whole() {
    if (row.hitTestable().evaluate().isEmpty) return false;
    final r = tester.getRect(row), s = tester.getRect(_key(scope));
    return r.top >= s.top && r.bottom <= s.bottom;
  }

  // Back to the top first, so the search below only ever goes one way.
  if (!whole()) {
    position.jumpTo(0);
    await tester.pumpAndSettle();
  }
  for (var n = 0; n < 60; n++) {
    if (whole()) return;
    if (row.evaluate().isNotEmpty) {
      // Built but cut at an edge: move it exactly into view.
      final r = tester.getRect(row), s = tester.getRect(_key(scope));
      final delta = r.top < s.top ? r.top - s.top : r.bottom - s.bottom;
      position.jumpTo(
        (position.pixels + delta).clamp(0, position.maxScrollExtent),
      );
      await tester.pumpAndSettle();
      if (whole()) return;
    }
    // Not built yet: half a viewport further down, to the end at most.
    final next = position.pixels + position.viewportDimension / 2;
    position.jumpTo(next.clamp(0, position.maxScrollExtent));
    await tester.pumpAndSettle();
    if (position.pixels >= position.maxScrollExtent) {
      await tester.drag(scrollable, const Offset(0, -200));
      await tester.pumpAndSettle();
      if (whole()) return;
      break;
    }
  }
  fail('$id never came fully into view');
}

void main() {
  group('sheet', () {
    testWidgets(
      'a tap sends the expanded text with its entry and closes the sheet; Enter follows the entry',
      (tester) async {
        await mountSheet(tester);
        await open(tester);
        // The header says where a tap goes; the row shows the name over the
        // command preview in a small monospace face.
        expect(_row('preset-ls'), findsOneWidget);
        expect(find.textContaining('点击发送到当前终端'), findsOneWidget);
        // Name over the command preview in a small monospace face.
        expect(
          find.descendant(
            of: _row('preset-ls'),
            matching: find.text('ls -lah'),
          ),
          findsNWidgets(2),
        );
        final preview = tester.widget<Text>(
          find.descendant(
            of: _row('preset-ls'),
            matching: find.byWidgetPredicate(
              (w) => w is Text && w.style?.fontFamily != null,
            ),
          ),
        );
        expect(preview.style!.fontSize, lessThan(12));
        await tester.tap(_row('preset-ls'));
        await tester.pumpAndSettle();
        expect(_key('touch-quick-sheet'), findsNothing);
        expect(_sent, hasLength(1));
        expect(_sent.single.$1.id, 'preset-ls');
        expect(_sent.single.$2, 'ls -lah');
        expect(_sent.single.$3, isNull, reason: 'the entry decides Enter');
        // Variables expand like on the desktop.
        await open(tester);
        await reveal(tester, 'path');
        await tester.tap(_row('path'));
        await tester.pumpAndSettle();
        expect(_sent.last.$2, 'cd ~');
        // A no-Enter entry goes without one (its own flag).
        await open(tester);
        await reveal(tester, 'noenter');
        await tester.tap(_row('noenter'));
        await tester.pumpAndSettle();
        expect(_sent.last.$1.sendEnter, isFalse);
        expect(_sent.last.$2, 'tail -f ');
        expect(_sent.last.$3, isNull);
        // Nothing else reached a terminal: the sheet sends no keys of its own.
        expect(_keys, isEmpty);
      },
    );

    testWidgets(
      'the sheet raises no keyboard by itself; the search field gets the IME only when tapped',
      (tester) async {
        await mountSheet(tester);
        await open(tester);
        expect(keyboardShows(tester), 0);
        expect(tester.testTextInput.isVisible, isFalse);
        // A bottom sheet: it leaves the top of the window (the terminal)
        // in view, and stands as tall as its share.
        final sheet = tester.getRect(_key('touch-quick-sheet'));
        expect(sheet.top, greaterThan(0));
        expect(sheet.bottom, 900);
        expect(
          sheet.height,
          closeTo(
            touchQuickCommandsSheetCap(
              MediaQuery.of(tester.element(_key('touch-quick-sheet'))),
            ),
            1,
          ),
        );
        expect(sheet.height, closeTo((900 - 48) * 0.72, 1));
        // Tapping the search field is the one thing that opens the IME.
        await tester.tap(_key('touch-quick-search'));
        await tester.pumpAndSettle();
        expect(keyboardShows(tester), 1);
        expect(tester.testTextInput.isVisible, isTrue);
        // Closing the sheet puts the keyboard away again.
        await tester.tap(_key('touch-quick-close'));
        await tester.pumpAndSettle();
        expect(_key('touch-quick-sheet'), findsNothing);
        expect(tester.testTextInput.isVisible, isFalse);
      },
    );

    testWidgets('search and group tabs narrow the list', (tester) async {
      final c = await mountSheet(tester);
      await open(tester);
      expect(c.commandsFor('web'), hasLength(13));
      // The list is lazy and the sheet a share of the window: the first
      // rows are built, the rest wait for a scroll.
      expect(_row('preset-ls'), findsOneWidget);
      expect(_row('scoped'), findsNothing);
      expect(
        tester
            .state<ScrollableState>(
              find
                  .descendant(
                    of: _key('touch-quick-sheet'),
                    matching: find.byWidgetPredicate(
                      (w) =>
                          w is Scrollable &&
                          w.axisDirection == AxisDirection.down,
                    ),
                  )
                  .first,
            )
            .position
            .maxScrollExtent,
        greaterThan(0),
      );
      // The tabs: 全部 and every group of this host's commands.
      for (final group in ['all', '', '查看', '服务', '导航']) {
        expect(_key('touch-quick-group-$group'), findsOneWidget);
      }
      expect(_key('touch-quick-group-all'), findsOneWidget);
      // A group tab: its commands only, in display order.
      await tester.tap(_key('touch-quick-group-服务'));
      await tester.pumpAndSettle();
      expect(_row('preset-docker-ps'), findsOneWidget);
      expect(_row('preset-ls'), findsNothing);
      expect(_row('scoped'), findsNothing, reason: 'unscoped to a group');
      // Search narrows within the tab, by name, command or group.
      await tester.enterText(_key('touch-quick-search'), 'status');
      await tester.pumpAndSettle();
      expect(_row('preset-systemctl'), findsOneWidget);
      expect(_row('preset-docker-ps'), findsNothing);
      // Back to 全部 with the search: matches from every group.
      await tester.tap(_key('touch-quick-group-all'));
      await tester.pumpAndSettle();
      expect(_row('preset-systemctl'), findsOneWidget);
      expect(_row('preset-cd'), findsNothing);
      // The search reads the command and the group too: 'docker' finds the
      // docker entries of 服务, '导航' its own group.
      await tester.enterText(_key('touch-quick-search'), 'docker');
      await tester.pumpAndSettle();
      expect(_row('preset-docker-ps'), findsOneWidget);
      expect(_row('preset-docker-logs'), findsOneWidget);
      expect(_row('preset-systemctl'), findsNothing);
      await tester.enterText(_key('touch-quick-search'), '导航');
      await tester.pumpAndSettle();
      expect(_row('preset-cd'), findsOneWidget);
      expect(_row('preset-clear'), findsOneWidget);
      expect(_row('preset-docker-ps'), findsNothing);
      // The clear button restores everything, back at the top of the list.
      await tester.tap(_key('touch-quick-search-clear'));
      await tester.pumpAndSettle();
      expect(_row('preset-ls'), findsOneWidget);
      await reveal(tester, 'scoped');
      expect(_row('scoped'), findsOneWidget);
      // Nothing matches: the sentence, with the footer still in place.
      await tester.enterText(_key('touch-quick-search'), 'zzz-nothing');
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的命令。'), findsOneWidget);
      expect(_key('touch-quick-more-keys'), findsOneWidget);
      expect(_key('touch-quick-new'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('long press: 不带回车发送, 复制命令, 编辑 and 删除', (tester) async {
      final c = await mountSheet(tester);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      String? copied;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      // 不带回车发送: the text alone, whatever the entry's flag says.
      await open(tester);
      await longPress(tester, _row('preset-ls'));
      for (final action in ['send-noenter', 'copy', 'edit', 'delete']) {
        expect(_key('touch-quick-menu-$action'), findsOneWidget);
      }
      await pick(tester, 'send-noenter');
      expect(_sent.single.$1.id, 'preset-ls');
      expect(_sent.single.$2, 'ls -lah');
      expect(_sent.single.$3, isFalse);
      // 复制命令: the expanded command is on the clipboard; the sheet stays.
      await open(tester);
      await reveal(tester, 'path');
      await longPress(tester, _row('path'));
      await pick(tester, 'copy');
      expect(copied, 'cd ~');
      expect(_key('touch-quick-sheet'), findsOneWidget);
      expect(find.textContaining('已复制命令：cd {path}'), findsOneWidget);
      // 编辑: the form opens over the sheet with the entry filled in; a
      // saved change shows in the list and the vault.
      await longPress(tester, _row('path'));
      await pick(tester, 'edit');
      expect(_key('touch-quick-form'), findsOneWidget);
      expect(
        tester
            .widget<TextField>(_key('touch-quick-form-name'))
            .controller!
            .text,
        'cd {path}',
      );
      await tester.enterText(_key('touch-quick-form-name'), 'home');
      await tester.enterText(_key('touch-quick-form-command'), 'cd ~/srv');
      await tester.tap(_key('touch-quick-form-save'));
      await tester.pumpAndSettle();
      expect(_key('touch-quick-form'), findsNothing);
      expect(
        c.commands.where((q) => q.id == 'path').single.command,
        'cd ~/srv',
      );
      await reveal(tester, 'path');
      expect(find.text('home'), findsOneWidget);
      expect(find.textContaining('已保存'), findsOneWidget);
      // 删除: at once, like the desktop; the row goes.
      await reveal(tester, 'scoped');
      await longPress(tester, _row('scoped'));
      await pick(tester, 'delete');
      await tester.pumpAndSettle();
      expect(_row('scoped'), findsNothing);
      expect(c.commands.any((q) => q.id == 'scoped'), isFalse);
      expect(find.textContaining('已删除'), findsOneWidget);
    });

    testWidgets('the 更多按键 row sends Del, | and ~ through the strip key path', (
      tester,
    ) async {
      await mountSheet(tester);
      await open(tester);
      expect(_key('touch-quick-more-keys'), findsOneWidget);
      expect(_key('touch-more-key-del'), findsOneWidget);
      expect(_key('touch-more-key-pipe'), findsOneWidget);
      expect(_key('touch-more-key-tilde'), findsOneWidget);
      for (final key in touchMoreKeys) {
        await tester.tap(_key('touch-more-key-${key.id}'));
        await tester.pump();
      }
      expect(_keys.map((k) => k.id), ['del', 'pipe', 'tilde']);
      expect(_keys.first, same(touchMoreKeys.first));
      // The sheet stays open: several keys may follow.
      expect(_key('touch-quick-sheet'), findsOneWidget);
      expect(_sent, isEmpty);
    });

    testWidgets(
      'no connected terminal: the header says so; the owner still decides',
      (tester) async {
        await mountSheet(tester, canSend: false);
        await open(tester);
        expect(find.text('未连接'), findsOneWidget);
        expect(find.textContaining('点击发送到当前终端'), findsNothing);
        await tester.tap(_row('preset-ls'));
        await tester.pumpAndSettle();
        // The command is handed over; the owner reports the dead terminal.
        expect(_sent.single.$1.id, 'preset-ls');
      },
    );

    testWidgets('新建 opens the form over the sheet with the shared validation', (
      tester,
    ) async {
      final c = await mountSheet(tester);
      await open(tester);
      await tester.tap(_key('touch-quick-new'));
      await tester.pumpAndSettle();
      expect(_key('touch-quick-form'), findsOneWidget);
      expect(find.text('新建命令'), findsOneWidget);
      // A blank command is refused with the desktop's sentence.
      await tester.tap(_key('touch-quick-form-save'));
      await tester.pump();
      expect(find.text('命令不能为空。'), findsOneWidget);
      // A filled form: name, command, a group typed, no Enter.
      await tester.enterText(_key('touch-quick-form-command'), 'uptime');
      await tester.enterText(_key('touch-quick-form-name'), 'up');
      await tester.enterText(_key('touch-quick-form-group'), '查看');
      await tester.tap(_key('touch-quick-form-enter')); // no Enter
      await tester.pumpAndSettle();
      await tester.tap(_key('touch-quick-form-save'));
      await tester.pumpAndSettle();
      expect(_key('touch-quick-form'), findsNothing);
      final added = c.commands.firstWhere(
        (q) => q.id != 'preset-ls' && q.label == 'up',
      );
      expect(added.command, 'uptime');
      expect(added.group, '查看');
      expect(added.sendEnter, isFalse);
      expect(added.hostId, 'web', reason: 'scoped to the focused saved host');
      // Back in the sheet, the new entry shows (at the end of its scope).
      expect(_key('touch-quick-sheet'), findsOneWidget);
      await reveal(tester, added.id);
      expect(_row(added.id), findsOneWidget);
      // 取消 writes nothing.
      await tester.tap(_key('touch-quick-new'));
      await tester.pumpAndSettle();
      await tester.enterText(_key('touch-quick-form-command'), 'whoami');
      await tester.tap(_key('touch-quick-form-cancel'));
      await tester.pumpAndSettle();
      expect(c.commands.any((q) => q.command == 'whoami'), isFalse);
    });

    testWidgets('管理 opens the manager: filter by scope, move, edit, delete', (
      tester,
    ) async {
      final c = await mountSheet(tester);
      await open(tester);
      await tester.tap(_key('touch-quick-manage'));
      await tester.pumpAndSettle();
      expect(_key('touch-quick-manager'), findsOneWidget);
      // Every scope: the host-scoped entry is listed too (at the end).
      await reveal(
        tester,
        'scoped',
        scope: 'touch-quick-manager',
        prefix: 'touch-quick-manage-row-',
      );
      expect(_key('touch-quick-manage-row-scoped'), findsOneWidget);
      // The filter narrows to the global scope.
      await tester.tap(_key('touch-quick-manage-filter'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全局命令').last);
      await tester.pumpAndSettle();
      expect(_key('touch-quick-manage-row-scoped'), findsNothing);
      await reveal(
        tester,
        'preset-ls',
        scope: 'touch-quick-manager',
        prefix: 'touch-quick-manage-row-',
      );
      expect(_key('touch-quick-manage-row-preset-ls'), findsOneWidget);
      // Down moves within the scope; the sheet's order follows.
      final before = c.commandsInScope(null).map((q) => q.id).toList();
      await tester.tap(_key('touch-quick-down-preset-ls'));
      await tester.pumpAndSettle();
      final after = c.commandsInScope(null).map((q) => q.id).toList();
      expect(after[0], before[1]);
      expect(after[1], before[0]);
      // The first row has no up, the last no down.
      expect(
        tester
            .widget<IconButton>(_key('touch-quick-up-${after.first}'))
            .onPressed,
        isNull,
      );
      // A tap edits through the form.
      await tester.tap(_key('touch-quick-manage-row-preset-df'));
      await tester.pumpAndSettle();
      expect(_key('touch-quick-form'), findsOneWidget);
      await tester.enterText(_key('touch-quick-form-name'), 'disk');
      await tester.tap(_key('touch-quick-form-save'));
      await tester.pumpAndSettle();
      expect(c.commands.firstWhere((q) => q.id == 'preset-df').label, 'disk');
      // The bin deletes at once.
      await reveal(
        tester,
        'preset-cd',
        scope: 'touch-quick-manager',
        prefix: 'touch-quick-manage-row-',
      );
      await tester.tap(_key('touch-quick-delete-preset-cd'));
      await tester.pumpAndSettle();
      expect(c.commands.any((q) => q.id == 'preset-cd'), isFalse);
      expect(_key('touch-quick-manage-row-preset-cd'), findsNothing);
      // Closing the manager returns to the sheet, which followed the list.
      await tester.tap(_key('touch-quick-manage-close'));
      await tester.pumpAndSettle();
      expect(_key('touch-quick-manager'), findsNothing);
      expect(_key('touch-quick-sheet'), findsOneWidget);
      expect(find.text('disk'), findsOneWidget);
      expect(_row('preset-cd'), findsNothing);
    });

    testWidgets(
      'the sheet keeps its feet on a landscape phone, with the IME up too',
      (tester) async {
        await mountSheet(tester, size: const Size(800, 400));
        await open(tester);
        final sheet = tester.getRect(_key('touch-quick-sheet'));
        expect(sheet.bottom, 400);
        // Nearly three quarters of the window, drag handle aside. Too short
        // for the fixed parts around a list: everything scrolls in one
        // piece — the search row on top, the footer a scroll away.
        expect(sheet.top, closeTo(400 - (400 - 48) * 0.72, .5));
        expect(sheet.height, lessThan(touchQuickCommandsPinnedMinHeight));
        expect(_key('touch-quick-search').hitTestable(), findsOneWidget);
        expect(_row('preset-ls').hitTestable(), findsOneWidget);
        expect(_key('touch-quick-close').hitTestable(), findsNothing);
        await reveal(tester, 'preset-cd');
        await _scrollToEnd(tester);
        expect(_key('touch-more-key-del').hitTestable(), findsOneWidget);
        expect(_key('touch-quick-close').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        // The search field's keyboard covers most of the window: the sheet
        // shrinks to the room that is left and still lays out — the search
        // row on top, nothing overflowing, the footer a scroll away.
        await tester.tap(_key('touch-quick-close'));
        await tester.pumpAndSettle();
        await open(tester);
        await tester.tap(_key('touch-quick-search'));
        tester.view.viewInsets = const FakeViewPadding(bottom: 250);
        await tester.pumpAndSettle();
        final raised = tester.getRect(_key('touch-quick-sheet'));
        expect(raised.bottom, lessThanOrEqualTo(400 - 250 + 1));
        expect(raised.top, greaterThanOrEqualTo(0));
        expect(raised.height, lessThan(touchQuickCommandsPinnedMinHeight));
        expect(_key('touch-quick-search').hitTestable(), findsOneWidget);
        expect(_key('touch-quick-close').hitTestable(), findsNothing);
        await reveal(tester, 'preset-cd');
        await _scrollToEnd(tester);
        expect(_key('touch-quick-close').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('shell', () {
    WorkbenchModel demo() => WorkbenchModel()
      ..demo()
      ..transfers.clear();

    /// The landscape shell over real terminal views on fake cores, with the
    /// workbench's own two builders for the touch shell: the key strip
    /// (快 wired to the sheet) and the segmented area under the terminal.
    Future<
      ({
        WorkbenchModel m,
        QuickCommandsController c,
        List<TerminalController> terminals,
      })
    >
    mount(WidgetTester tester, {Size size = const Size(1100, 800)}) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.viewInsets = const FakeViewPadding();
      addTearDown(tester.view.reset);
      final m = demo();
      final c = fakeController();
      await c.load();
      final terminals = <TerminalController>[];
      final bySession = <String, TerminalController>{};
      for (final session in m.sessions) {
        final controller = TerminalController(FakeBackend());
        await controller.start();
        controller.phase = 'Connected';
        controller.generation = 1;
        controller.applyFrame(fixture(line: 'prompt', cursorRow: 1));
        terminals.add(controller);
        bySession[session.id] = controller;
      }
      _sent.clear();
      _keys.clear();
      await tester.pumpWidget(
        PrototypeApp(
          model: m,
          terminalBuilder: (_, session) => TerminalView(
            key: ValueKey('term-${session.id}'),
            controller: bySession[session.id]!,
          ),
          touchKeybarBuilder: (context, keyboardOpen) {
            final controller = bySession[m.focus!.id]!;
            return TouchKeybar(
              controller: controller,
              singleLine: true,
              onKey: controller.key,
              onQuickCommands: () => showTouchQuickCommandsSheet(
                context,
                controller: c,
                onSend: (command, text, {sendEnter}) =>
                    _sent.add((command, text, sendEnter)),
                onKey: _keys.add,
              ),
            );
          },
          touchQuickCommandsBuilder: (context, keyboardOpen) => keyboardOpen
              ? const SizedBox.shrink()
              : QuickCommandsBar(
                  controller: c,
                  onSend: (command, text) => _sent.add((command, text, null)),
                  maxBodyHeight: touchQuickCommandsBarCap(size.height),
                ),
        ),
      );
      await tester.pumpAndSettle();
      addTearDown(c.dispose);
      return (m: m, c: c, terminals: terminals);
    }

    testWidgets(
      'landscape: the segmented quick-command area sits between the terminal and the strip, and 快 opens the sheet there too',
      (tester) => onAndroid(() async {
        final mounted = await mount(tester);
        final m = mounted.m;
        try {
          // The desktop's area: title row, groups at the left, chips.
          expect(_key('quick-commands-bar'), findsOneWidget);
          expect(_key('quick-commands-multi'), findsOneWidget);
          expect(_key('quick-command-group-查看'), findsOneWidget);
          expect(_key('quick-command-preset-ls'), findsOneWidget);
          // Directly under the terminal area, the strip under it.
          final terminal = tester.getRect(find.byType(TerminalWorkspace));
          final bar = tester.getRect(_key('quick-commands-bar'));
          final strip = tester.getRect(_key('touch-keybar'));
          expect(bar.top, terminal.bottom);
          expect(strip.top, bar.bottom);
          expect(
            strip.bottom,
            tester.getRect(_key('workbench-status-bar')).top,
          );
          // Under the terminal column alone, never under the panel.
          final panel = tester.getRect(find.byType(SftpSidebar));
          expect(bar.left, strip.left);
          expect(bar.left, panel.right + 7);
          expect(bar.right, 1100);
          // The body cap leaves the phone some terminal: a quarter of the
          // window at most for the command rows.
          expect(
            tester.getSize(_key('quick-commands-multi')).height,
            lessThanOrEqualTo(touchQuickCommandsBarCap(800) + 4),
          );
          expect(touchQuickCommandsBarCap(800), 200);
          expect(touchQuickCommandsBarCap(400), 100);
          expect(touchQuickCommandsBarCap(120), 60);
          // A chip sends like on the desktop.
          await tester.tap(_key('quick-command-preset-cd'));
          await tester.pumpAndSettle();
          expect(_sent.single.$2, 'cd ..');
          // The single-row strip still carries 快, and it opens the sheet.
          expect(_key('touch-keybar-row-single'), findsOneWidget);
          final quick = _key('touch-key-quick');
          expect(quick.hitTestable(), findsOneWidget);
          expect(keyboardShows(tester), 0);
          await tester.tap(quick);
          await tester.pumpAndSettle();
          expect(_key('touch-quick-sheet'), findsOneWidget);
          expect(find.textContaining('长按更多'), findsOneWidget);
          expect(keyboardShows(tester), 0);
          // 管理 from the sheet: the manager, over the area that shows the same list.
          await tester.tap(_key('touch-quick-manage'));
          await tester.pumpAndSettle();
          expect(_key('touch-quick-manager'), findsOneWidget);
          expect(_key('touch-quick-manage-row-preset-ls'), findsOneWidget);
          await tester.tap(_key('touch-quick-manage-close'));
          await tester.pumpAndSettle();
          await tester.tap(_key('touch-quick-close'));
          await tester.pumpAndSettle();
          expect(_key('touch-quick-sheet'), findsNothing);
          expect(keyboardShows(tester), 0);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          for (final t in mounted.terminals) {
            t.dispose();
          }
          m.dispose();
        }
      }),
    );
  });

  group('workbench', () {
    testWidgets(
      'Android portrait: 快 opens the sheet without a keyboard or focus on the terminal; a tap sends with Enter, the menu without; the 更多按键 row sends Del; a dead terminal is reported',
      (tester) => onAndroid(() async {
        final backend = FakeBackend();
        final model = _TouchModel(backend);
        final gateway = MemoryQuickCommandsGateway();
        final store = FakeQuickCommandsStore(hosts: savedHosts);
        await tester.runAsync(() async {
          await model.load();
          model.openHost(model.hosts.single);
          await Future<void>.delayed(Duration.zero);
        });
        final source = model.focus! as LiveTerminalSession;
        source.controller.phase = 'Connected';
        source.controller.generation = 1;
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(480, 900);
        tester.view.viewInsets = const FakeViewPadding();
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          WorkbenchApp(
            model: model,
            quickCommandsGateway: gateway,
            quickCommandsStore: store,
          ),
        );
        // A live terminal keeps scheduling frames (cursor blink); bounded
        // pumps instead of pumpAndSettle, which would never settle.
        Future<void> settle() async {
          for (var n = 0; n < 8; n++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        /// The fixture has no Rust core for the device-local writes the
        /// workbench does (the recent list, the layout memory): their
        /// transient failure notices float over the bottom of the shell,
        /// where the strip is, so they are put away before a tap.
        await settle();
        // The terminal pane in front (the phone shows one pane at a time).
        model.sidebar = false;
        model.startPage = false;
        model.changed();
        await quiet(tester, settle);
        try {
          // The strip sits under the terminal with 快; portrait has no
          // command area — the sheet is the way to the commands.
          expect(_key('touch-keybar'), findsOneWidget);
          expect(_key('touch-key-quick').hitTestable(), findsOneWidget);
          expect(_key('touch-key-del'), findsNothing);
          expect(_key('quick-commands-bar'), findsNothing);
          // The controller was loaded after the unlock on the touch shell.
          expect(store.lists, greaterThanOrEqualTo(1));
          expect(store.ids, isNotEmpty);
          // Connecting focuses the terminal (wanted) but raises no keyboard.
          expect(keyboardShows(tester), 0);
          expect(tester.testTextInput.isVisible, isFalse);
          // 快: the sheet opens, the keyboard does not, the focus stays off
          // the terminal, and closing changes neither.
          await tester.tap(_key('touch-key-quick'));
          await settle();
          expect(_key('touch-quick-sheet'), findsOneWidget);
          expect(_row('preset-ls'), findsOneWidget);
          expect(keyboardShows(tester), 0, reason: 'no focus request sent');
          expect(tester.testTextInput.isVisible, isFalse);
          expect(terminalFocused(tester, source), isFalse);
          // A tap: the sheet closes and the text travels the terminal's
          // input path with Enter — never a local shell.
          await tester.tap(_row('preset-ls'));
          await settle();
          await drainAsync(tester, source.controller.flushInput());
          expect(_key('touch-quick-sheet'), findsNothing);
          expect(backend.texts, ['ls -lah']);
          expect(backend.keys.map((k) => k.key), ['Enter']);
          expect(keyboardShows(tester), 0, reason: 'sending raises no IME');
          // The menu's 不带回车发送 sends the text alone.
          await quiet(tester, settle);
          await tester.tap(_key('touch-key-quick'));
          await settle();
          await longPress(tester, _row('preset-df'));
          expect(_key('touch-quick-menu-send-noenter'), findsOneWidget);
          await pick(tester, 'send-noenter');
          await settle();
          await drainAsync(tester, source.controller.flushInput());
          expect(backend.texts, ['ls -lah', 'df -h']);
          expect(backend.keys.map((k) => k.key), ['Enter']);
          // 更多按键: Del reaches the terminal through the strip's key path.
          await quiet(tester, settle);
          await tester.tap(_key('touch-key-quick'));
          await settle();
          await tester.tap(_key('touch-more-key-del'));
          await settle();
          await drainAsync(tester, source.controller.flushInput());
          expect(backend.keys.map((k) => k.key), ['Enter', 'Delete']);
          expect(_key('touch-quick-sheet'), findsOneWidget);
          // No connection: the header says so, the tap sends nothing and the
          // warning is shown where the user sees it.
          source.controller.phase = 'Disconnected';
          model.changed();
          await settle();
          await tester.tap(_key('touch-quick-close'));
          await settle();
          await quiet(tester, settle);
          resetAppNoticeDedupe();
          await tester.tap(_key('touch-key-quick'));
          await settle();
          expect(find.text('未连接'), findsOneWidget);
          await tester.tap(_row('preset-free'));
          await settle();
          expect(backend.texts, ['ls -lah', 'df -h']);
          expect(find.text(noConnectedTerminalMessage), findsOneWidget);
          expect(keyboardShows(tester), 0);
          expect(terminalFocused(tester, source), isFalse);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await drainAsync(tester, model.shutdown());
          await tester.pump(const Duration(seconds: 4));
          model.dispose();
        }
      }),
    );

    testWidgets(
      'Android landscape: the segmented area under the terminal, the strip under it with 快; the area steps aside while the IME is up',
      (tester) => onAndroid(() async {
        final backend = FakeBackend();
        final model = _TouchModel(backend);
        final store = FakeQuickCommandsStore(hosts: savedHosts);
        await tester.runAsync(() async {
          await model.load();
          model.openHost(model.hosts.single);
          await Future<void>.delayed(Duration.zero);
        });
        final source = model.focus! as LiveTerminalSession;
        source.controller.phase = 'Connected';
        source.controller.generation = 1;
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1100, 800);
        tester.view.viewInsets = const FakeViewPadding();
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          WorkbenchApp(
            model: model,
            quickCommandsGateway: MemoryQuickCommandsGateway(),
            quickCommandsStore: store,
          ),
        );
        Future<void> settle() async {
          for (var n = 0; n < 8; n++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        await settle();
        model.startPage = false;
        model.changed();
        await quiet(tester, settle);
        try {
          // Landscape: the desktop's area between the terminal and the
          // single-row strip, under the terminal column alone.
          expect(_key('quick-commands-bar'), findsOneWidget);
          expect(_key('quick-commands-multi'), findsOneWidget);
          expect(_key('touch-keybar-row-single'), findsOneWidget);
          final bar = tester.getRect(_key('quick-commands-bar'));
          final strip = tester.getRect(_key('touch-keybar'));
          expect(strip.top, bar.bottom);
          expect(
            strip.bottom,
            tester.getRect(_key('workbench-status-bar')).top,
          );
          expect(bar.left, strip.left);
          expect(
            tester.getSize(_key('quick-commands-multi')).height,
            lessThanOrEqualTo(touchQuickCommandsBarCap(800) + 4),
          );
          // A chip sends with Enter, like the desktop's.
          await tester.tap(_key('quick-command-preset-cd'));
          await settle();
          await drainAsync(tester, source.controller.flushInput());
          expect(backend.texts, ['cd ..']);
          expect(backend.keys.map((k) => k.key), ['Enter']);
          // 快 opens the sheet here too (the manager's way in).
          await quiet(tester, settle);
          await tester.tap(_key('touch-key-quick'));
          await settle();
          expect(_key('touch-quick-sheet'), findsOneWidget);
          expect(keyboardShows(tester), 0);
          await tester.tap(_key('touch-quick-close'));
          await settle();
          // The IME comes up over a landscape phone: the area gives its
          // height back, the strip stays under the terminal — above the
          // status line, which the wide layout keeps while typing.
          tester.view.viewInsets = const FakeViewPadding(bottom: 250);
          await settle();
          expect(_key('quick-commands-bar'), findsNothing);
          expect(_key('touch-keybar'), findsOneWidget);
          final status = tester.getRect(_key('workbench-status-bar'));
          expect(tester.getRect(_key('touch-keybar')).bottom, status.top);
          expect(status.bottom, lessThanOrEqualTo(800 - 250 + 1));
          expect(_key('touch-key-quick').hitTestable(), findsOneWidget);
          // Down again: the area returns under the terminal.
          tester.view.viewInsets = const FakeViewPadding();
          await settle();
          expect(_key('quick-commands-bar'), findsOneWidget);
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await drainAsync(tester, model.shutdown());
          await tester.pump(const Duration(seconds: 4));
          model.dispose();
        }
      }),
    );
  });
}

/// Whether the focused session's terminal node holds the focus (the live
/// workbench builds the view of the focused session over its controller).
bool terminalFocused(WidgetTester tester, LiveTerminalSession source) => tester
    .widget<Focus>(
      find
          .descendant(
            of: find.byWidgetPredicate(
              (w) =>
                  w is TerminalView &&
                  identical(w.controller, source.controller),
            ),
            matching: find.byType(Focus),
          )
          .first,
    )
    .focusNode!
    .hasFocus;

/// Router-only fixture: no preview cache, no native library, a fake core
/// (the quick-commands fixture of the desktop test, on the touch shell).
class _Catalog extends Fake implements HostStore {
  @override
  Future<List<rust.HostConfig>> hosts() async => [
    rust.HostConfig(
      id: 'host-00000000000000000000000000000001',
      name: 'Quick commands fixture',
      address: '127.0.0.1',
      port: 22,
      username: 'fixture',
      privateKey: true,
      groupId: 'group-default',
      favorite: false,
      note: '',
      credentialSet: true,
      timeoutSeconds: 30,
      keepaliveSeconds: 30,
      keepaliveFailures: 3,
      openSftp: false,
    ),
  ];

  @override
  Future<List<rust.HostGroupConfig>> groups() async => [
    rust.HostGroupConfig(id: 'group-default', name: '未分组'),
  ];

  @override
  Future<List<rust.HostConfig>> drafts() async => [];
}

class _TouchModel extends LiveWorkbenchModel {
  _TouchModel(FakeBackend backend)
    : super(
        store: _Catalog(),
        backendFactory: () => backend,
        paletteLoader: () async => const PaletteShortcutView(
          vaultScope: 'fake-scope',
          revision: 'fake-revision',
          enabled: false,
          key: 'KeyP',
          modifiers: 5,
          applicationInTerminal: false,
        ),
      );
  @override
  Future<void> initializePreviewCache() async {}
}
