import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/workbench/quick_commands.dart';
import 'package:hspterm/workbench/quick_commands_bar.dart';
import 'package:hspterm/workbench/quick_commands_settings.dart';

import 'support/quick_commands_fakes.dart';

Finder _chip(String id) => find.byKey(ValueKey('quick-command-$id'));
Finder _key(String id) => find.byKey(ValueKey(id));
Finder _segment(String group) => _key('quick-commands-segment-$group');
Finder _label(String group) => _key('quick-command-group-$group');

Future<void> _pumpBar(
  WidgetTester tester, {
  required QuickCommandsController controller,
  Size size = const Size(1200, 800),
  double? maxBodyHeight,
  ThemeData? theme,
  void Function(QuickCommand, String)? onSend,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: theme,
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: QuickCommandsBar(
            controller: controller,
            hosts: const [('web', '生产 · Web')],
            maxBodyHeight: maxBodyHeight,
            onSend: onSend ?? (_, _) {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// The chips of [ids] that are on screen, by their top edge: how many
/// rows they wrap to.
Set<double> _rowsOf(WidgetTester tester, Iterable<String> ids) => {
  for (final id in ids) tester.getRect(_chip(id)).top,
};

Finder _scrollable() => find.descendant(
  of: _key('quick-commands-scroll'),
  matching: find.byType(Scrollable),
);

/// Drags the command area down past the end of its list; the scroll
/// clamps there, however many rows the buttons wrap to.
Future<void> _dragToEnd(WidgetTester tester) async {
  final extent = tester.state<ScrollableState>(_scrollable()).position;
  await tester.drag(
    _key('quick-commands-scroll'),
    Offset(0, -extent.maxScrollExtent - 200),
  );
  await tester.pumpAndSettle();
}

void main() {
  group('layout', () {
    late QuickCommandsController c;
    setUp(() async {
      c = fakeController();
      await c.load();
    });
    tearDown(() => c.dispose());

    testWidgets('every group owns a segment: its name at the left, the '
        'buttons to its right, stacked in display order', (tester) async {
      // One untagged command, moved to the top: its segment leads.
      await c.add(q('mine', 'uptime'));
      await c.move('mine', -c.commands.length + 1);
      await _pumpBar(tester, controller: c);
      expect(_key('quick-commands-single'), findsNothing);
      expect(_key('quick-commands-multi'), findsOneWidget);
      const order = ['', '查看', '服务', '导航'];
      for (final group in order) {
        expect(_segment(group), findsOneWidget);
      }
      // Stacked top to bottom in display order, one segment per group.
      final tops = [
        for (final group in order) tester.getRect(_segment(group)).top,
      ];
      expect(tops, orderedEquals(tops.toList()..sort()));
      for (var i = 1; i < order.length; i++) {
        expect(
          tester.getRect(_segment(order[i - 1])).bottom,
          lessThanOrEqualTo(tops[i]),
        );
      }
      // Each segment: its name at the left, its own buttons only, all to
      // the right of the name and inside the segment.
      final members = QuickCommandsBar.groupsOf(c.commandsFor(null));
      for (final group in order) {
        final segment = tester.getRect(_segment(group));
        final name = tester.getRect(_label(group));
        expect(name.left, greaterThanOrEqualTo(segment.left));
        expect(name.width, lessThan(segment.width / 4), reason: group);
        for (final command in members[group]!) {
          final rect = tester.getRect(_chip(command.id));
          expect(rect.left, greaterThanOrEqualTo(name.right), reason: group);
          expect(rect.right, lessThanOrEqualTo(segment.right + 0.5));
          expect(rect.top, greaterThanOrEqualTo(segment.top));
          expect(rect.bottom, lessThanOrEqualTo(segment.bottom + 0.5));
        }
      }
      // The untagged segment carries a placeholder name; it folds too.
      expect(find.text('未分组'), findsOneWidget);
      expect(_chip('mine'), findsOneWidget);
      // A single row of buttons makes one short area; the segments grow
      // it only as far as the buttons need.
      expect(
        tester.getSize(_key('quick-commands-multi')).height,
        lessThan(QuickCommandsBar.bodyCapFor(800)),
      );
    });

    testWidgets('a name centers over the rows its buttons wrap to', (
      tester,
    ) async {
      for (final command in c.commands) {
        await c.remove(command.id);
      }
      for (var i = 0; i < 12; i++) {
        await c.add(q('cmd-$i', 'echo $i', group: '查看'));
      }
      await c.add(q('one', 'cd ..', group: '导航'));
      // Narrow: the twelve buttons wrap over several rows.
      await _pumpBar(tester, controller: c, size: const Size(360, 600));
      final segment = tester.getRect(_segment('查看'));
      final name = tester.getRect(find.text('查看'));
      expect(
        _rowsOf(tester, [for (var i = 0; i < 12; i++) 'cmd-$i']).length,
        greaterThanOrEqualTo(3),
      );
      expect(name.center.dy, closeTo(segment.center.dy, 0.5));
      // Buttons above and below the name's line, to its right.
      final above = _chip('cmd-0');
      final below = _chip('cmd-11');
      expect(tester.getRect(above).top, lessThan(name.top));
      expect(tester.getRect(below).bottom, greaterThan(name.bottom));
      expect(tester.getRect(above).left, greaterThanOrEqualTo(name.right));
      // A one-row group: its name sits on that row.
      final single = tester.getRect(_segment('导航'));
      expect(
        tester.getRect(find.text('导航')).center.dy,
        closeTo(single.center.dy, 0.5),
      );
      expect(single.height, lessThan(segment.height));
    });

    testWidgets('buttons wrap within the width; the area scrolls '
        'vertically only', (tester) async {
      for (var i = 0; i < 10; i++) {
        await c.add(q('svc-$i', 'systemctl status service-$i', group: '服务'));
      }
      await _pumpBar(tester, controller: c, size: const Size(320, 500));
      final bar = tester.getRect(_key('quick-commands-bar'));
      final scroll = tester.widget<SingleChildScrollView>(
        _key('quick-commands-scroll'),
      );
      expect(scroll.scrollDirection, Axis.vertical);
      expect(find.byType(ListView), findsNothing);
      for (final element in find.byType(TextButton).evaluate()) {
        final rect = tester.getRect(find.byWidget(element.widget));
        expect(rect.left, greaterThanOrEqualTo(bar.left));
        expect(rect.right, lessThanOrEqualTo(bar.right), reason: '$rect');
      }
      // The buttons of one group take several rows.
      expect(
        _rowsOf(tester, [for (var i = 0; i < 10; i++) 'svc-$i']).length,
        greaterThanOrEqualTo(3),
      );
    });

    testWidgets('beyond the height cap the segments scroll inside the '
        'area; below it the area takes what the buttons need', (tester) async {
      for (var i = 0; i < 40; i++) {
        await c.add(q('log-$i', 'journalctl -u service-$i', group: '日志'));
      }
      // Explicit cap: the area is exactly that tall and scrolls.
      await _pumpBar(tester, controller: c, maxBodyHeight: 100);
      final body = tester.getRect(_key('quick-commands-multi'));
      expect(body.height, 100);
      final last = _chip('log-39');
      expect(tester.getRect(last).top, greaterThanOrEqualTo(body.bottom));
      final scrollable = _scrollable();
      expect(tester.state<ScrollableState>(scrollable).position.pixels, 0);
      await _dragToEnd(tester);
      expect(
        tester.state<ScrollableState>(scrollable).position.pixels,
        greaterThan(0),
      );
      expect(tester.getRect(last).bottom, lessThanOrEqualTo(body.bottom + 1));
      // A click after scrolling still sends that entry.
      final sent = <String>[];
      await _pumpBar(
        tester,
        controller: c,
        maxBodyHeight: 100,
        onSend: (_, text) => sent.add(text),
      );
      await _dragToEnd(tester);
      await tester.tap(last);
      await tester.pumpAndSettle();
      expect(sent, ['journalctl -u service-39']);
      // Derived cap (40% of an 800px window = 320, above the floor of
      // three rows): the same list is held at 320 and scrolls.
      await _pumpBar(tester, controller: c);
      expect(QuickCommandsBar.bodyCapFor(800), 320);
      expect(tester.getSize(_key('quick-commands-multi')).height, 320);
      expect(
        tester.state<ScrollableState>(scrollable).position.maxScrollExtent,
        greaterThan(0),
      );
      // A short column: never fewer than three rows (90), so the floor
      // applies and the list scrolls inside them.
      expect(QuickCommandsBar.bodyCapFor(100), 90);
      expect(QuickCommandsBar.bodyCapFor(225), 90);
      await _pumpBar(tester, controller: c, size: const Size(1200, 225));
      expect(tester.getSize(_key('quick-commands-multi')).height, 90);
      expect(
        tester.state<ScrollableState>(scrollable).position.maxScrollExtent,
        greaterThan(0),
      );
      // Below the cap the area takes only what the buttons need.
      for (var i = 12; i < 40; i++) {
        await c.remove('log-$i');
      }
      await _pumpBar(tester, controller: c);
      expect(
        tester.getSize(_key('quick-commands-multi')).height,
        lessThan(320),
      );
      expect(
        tester.state<ScrollableState>(scrollable).position.maxScrollExtent,
        0,
      );
    });
  });

  group('folding a group', () {
    late MemoryQuickCommandsGateway gateway;
    late FakeQuickCommandsStore store;
    late QuickCommandsController c;
    setUp(() async {
      gateway = MemoryQuickCommandsGateway();
      store = FakeQuickCommandsStore();
      c = fakeController(gateway: gateway, store: store);
      await c.load();
    });
    tearDown(() => c.dispose());

    testWidgets('a click on the name folds the group to its name row with '
        'a count; the other groups stay; the state survives a remount, '
        'a reload and the file', (tester) async {
      await c.add(q('mine', 'uptime'));
      // Narrow enough for 查看 to wrap to two rows: folding it shrinks
      // the area.
      await _pumpBar(tester, controller: c, size: const Size(420, 600));
      final before = tester.getSize(_key('quick-commands-multi')).height;
      expect(find.byTooltip('折叠「查看」'), findsOneWidget);
      await tester.tap(_label('查看'));
      await tester.pumpAndSettle();
      // The name row with the count at its right; the buttons gone.
      expect(_key('quick-commands-folded-查看'), findsOneWidget);
      expect(find.text('已折叠 5 条'), findsOneWidget);
      expect(find.byTooltip('展开「查看」'), findsOneWidget);
      expect(_chip('preset-ls'), findsNothing);
      expect(_chip('preset-docker-ps'), findsOneWidget, reason: '服务 stays');
      expect(_chip('preset-cd'), findsOneWidget, reason: '导航 stays');
      final folded = tester.getRect(_segment('查看'));
      expect(folded.height, quickCommandsRowHeight);
      expect(
        tester.getRect(find.text('已折叠 5 条')).right,
        lessThanOrEqualTo(folded.right),
      );
      // The area shrank with it.
      final after = tester.getSize(_key('quick-commands-multi')).height;
      expect(after, lessThan(before));
      expect(c.isGroupCollapsed('查看'), isTrue);
      expect(gateway.stored!.prefs.collapsedGroups, {'查看'});
      // The untagged group folds under its placeholder too.
      await tester.tap(_label(''));
      await tester.pumpAndSettle();
      expect(find.text('已折叠 1 条'), findsOneWidget);
      expect(_chip('mine'), findsNothing);
      // Remounting the area (a new panel, same controller) keeps both.
      await tester.pumpWidget(const SizedBox());
      await _pumpBar(tester, controller: c);
      expect(_key('quick-commands-folded-查看'), findsOneWidget);
      expect(_key('quick-commands-folded-'), findsOneWidget);
      expect(_chip('preset-df'), findsNothing);
      expect(_chip('preset-docker-ps'), findsOneWidget);
      // Unfolding restores the buttons and the store.
      await tester.tap(_label('查看'));
      await tester.pumpAndSettle();
      expect(_chip('preset-ls'), findsOneWidget);
      expect(_key('quick-commands-folded-查看'), findsNothing);
      expect(gateway.stored!.prefs.collapsedGroups, {''});
      final saves = gateway.saves.length;
      // Folding the whole area from the title row still works, and the
      // per-group state stays as it was.
      await tester.tap(_key('quick-commands-toggle'));
      await tester.pumpAndSettle();
      expect(c.prefs.value.mode, QuickCommandsBarMode.collapsed);
      expect(find.text('11 条 · 已折叠'), findsOneWidget);
      expect(_key('quick-commands-multi'), findsNothing);
      expect(_chip('preset-ls'), findsNothing);
      expect(_key('quick-commands-folded-'), findsNothing);
      await tester.tap(_key('quick-commands-toggle'));
      await tester.pumpAndSettle();
      expect(c.prefs.value.mode, QuickCommandsBarMode.multi);
      expect(_chip('preset-ls'), findsOneWidget);
      expect(_key('quick-commands-folded-'), findsOneWidget);
      expect(gateway.stored!.prefs.collapsedGroups, {''});
      expect(gateway.saves.length, saves + 2);
      // A restart: a new controller over the same library and record
      // reads both back.
      final again = fakeController(gateway: gateway, store: store);
      addTearDown(again.dispose);
      await again.load();
      expect(again.isGroupCollapsed(''), isTrue);
      expect(again.isGroupCollapsed('查看'), isFalse);
      await tester.pumpWidget(const SizedBox());
      await _pumpBar(tester, controller: again);
      expect(_key('quick-commands-folded-'), findsOneWidget);
      expect(_chip('mine'), findsNothing);
      expect(_chip('preset-ls'), findsOneWidget);
    });

    test('the file carries the folded groups with the other preferences; '
        'the one-row layout reads as the wrapped one; exports do not', () async {
      final dir = await Directory.systemTemp.createTemp('hspterm-quick-fold');
      addTearDown(() => dir.delete(recursive: true));
      final gateway = FileQuickCommandsGateway(directory: () async => dir);
      await gateway.save(const QuickCommandsPrefs(collapsedGroups: {'查看', ''}));
      final raw = jsonDecode(
        await File(
          '${dir.path}${Platform.pathSeparator}${FileQuickCommandsGateway.fileName}',
        ).readAsString(),
      ) as Map<String, dynamic>;
      expect(raw['prefs']['collapsedGroups'], ['', '查看']);
      // Commands live in the vault: the file never carries them.
      expect(raw.containsKey('commands'), isFalse);
      final loaded = (await gateway.load())!.prefs;
      expect(loaded.collapsedGroups, {'查看', ''});
      expect(loaded, const QuickCommandsPrefs(collapsedGroups: {'', '查看'}));
      expect(
        loaded.hashCode,
        const QuickCommandsPrefs(collapsedGroups: {'查看', ''}).hashCode,
      );
      expect(loaded, isNot(const QuickCommandsPrefs()));
      expect(loaded, isNot(const QuickCommandsPrefs(collapsedGroups: {'查看'})));
      // Documents from earlier builds: the one-row layout becomes the
      // wrapped one; odd entries in the list are skipped; the rest of
      // the preferences stand.
      final prefs = parseQuickCommands(
        jsonEncode({
          'version': 1,
          'commands': [
            {'id': 'a', 'label': 'x', 'command': 'uptime'},
          ],
          'prefs': {
            'enabled': false,
            'mode': 'single',
            'collapsedGroups': ['服务', 7, null, '服务'],
          },
        }),
      )!;
      expect(prefs.prefs.enabled, isFalse);
      expect(prefs.prefs.mode, QuickCommandsBarMode.multi);
      expect(prefs.prefs.collapsedGroups, {'服务'});
      expect(prefs.commands.single.id, 'a');
      expect(
        parseQuickCommands(
          jsonEncode({
            'version': 1,
            'commands': [],
            'prefs': {'collapsedGroups': '查看'},
          }),
        )!.prefs.collapsedGroups,
        isEmpty,
      );
      // A controller reads such a document through the same gate.
      final memory = MemoryQuickCommandsGateway()
        ..stored = QuickCommandsData(commands: const [], prefs: prefs.prefs);
      final c = fakeController(gateway: memory);
      addTearDown(c.dispose);
      await c.load();
      expect(c.prefs.value.mode, QuickCommandsBarMode.multi);
      expect(c.isGroupCollapsed('服务'), isTrue);
      // An export carries commands only: no preferences, nothing folded.
      final export = encodeQuickCommandExport(const []);
      expect(export, isNot(contains('collapsedGroups')));
      expect(export, isNot(contains('prefs')));
    });

    testWidgets('a group that fits on one row does not grow when folded: '
        'the folded row is exactly one row of buttons, the count on the '
        "name's line", (tester) async {
      for (final command in c.commands) {
        await c.remove(command.id);
      }
      await c.add(q('a', 'uptime', group: '单行'));
      await c.add(q('b', 'df -h', group: '单行'));
      // The desktop's compact density: it used to trim the buttons, so a
      // row came out shorter than the row a folded group is pinned to.
      await _pumpBar(
        tester,
        controller: c,
        theme: ThemeData(visualDensity: VisualDensity.compact),
      );
      expect(_rowsOf(tester, ['a', 'b']).length, 1);
      final expanded = tester.getRect(_segment('单行')).height;
      expect(expanded, quickCommandsRowHeight);
      await tester.tap(_label('单行'));
      await tester.pumpAndSettle();
      final folded = tester.getRect(_segment('单行'));
      // Folding never takes more room than the one row the group had.
      expect(folded.height, lessThanOrEqualTo(expanded));
      expect(folded.height, expanded);
      // The count sits on the name's line and adds nothing to the row.
      final name = tester.getRect(find.text('单行'));
      final count = tester.getRect(find.text('已折叠 2 条'));
      expect(count.center.dy, closeTo(name.center.dy, 0.5));
      expect(count.height, lessThanOrEqualTo(folded.height));
    });

    testWidgets('a group wrapped over several rows folds down to one row: '
        'clearly shorter', (tester) async {
      for (final command in c.commands) {
        await c.remove(command.id);
      }
      for (var i = 0; i < 12; i++) {
        await c.add(q('w-$i', 'echo $i', group: '多行'));
      }
      await _pumpBar(tester, controller: c, size: const Size(360, 600));
      final expanded = tester.getRect(_segment('多行')).height;
      expect(
        _rowsOf(tester, [for (var i = 0; i < 12; i++) 'w-$i']).length,
        greaterThanOrEqualTo(3),
      );
      await tester.tap(_label('多行'));
      await tester.pumpAndSettle();
      final folded = tester.getRect(_segment('多行')).height;
      expect(folded, quickCommandsRowHeight);
      // Clearly shorter: at least two rows of buttons are gone.
      expect(
        expanded - folded,
        greaterThanOrEqualTo(2 * quickCommandsRowHeight),
      );
    });

    test('folding what is already folded saves nothing', () async {
      await c.setGroupCollapsed('查看', true);
      final saves = gateway.saves.length;
      await c.setGroupCollapsed('查看', true);
      await c.toggleGroupCollapsed('查看');
      await c.toggleGroupCollapsed('查看');
      expect(gateway.saves.length, saves + 2);
      expect(c.isGroupCollapsed('查看'), isTrue);
    });

    testWidgets('settings: the layout choice offers no one-row layout; '
        'a device that had it shows the wrapped one', (tester) async {
      // Its own record, read by the panel when it mounts.
      final local = MemoryQuickCommandsGateway()
        ..stored = QuickCommandsData(
          commands: const [],
          prefs: QuickCommandsPrefs.fromJson({'mode': 'single'})!,
        );
      final sc = fakeController(gateway: local);
      addTearDown(sc.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [
                QuickCommandsSettingsPanel(
                  controller: sc,
                  hosts: const [('web', '生产 · Web')],
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(sc.prefs.value.mode, QuickCommandsBarMode.multi);
      await tester.tap(_key('quick-commands-mode'));
      await tester.pumpAndSettle();
      expect(find.text('一行 · 横向滚动'), findsNothing);
      expect(find.text('折叠 · 仅标题栏'), findsOneWidget);
      expect(find.text('多行 · 按分类分段 · 自动换行'), findsWidgets);
      await tester.tap(find.text('折叠 · 仅标题栏').last);
      await tester.pumpAndSettle();
      expect(sc.prefs.value.mode, QuickCommandsBarMode.collapsed);
      expect(local.stored!.prefs.mode, QuickCommandsBarMode.collapsed);
      expect(local.stored!.prefs.collapsedGroups, isEmpty);
    });
  });
}
