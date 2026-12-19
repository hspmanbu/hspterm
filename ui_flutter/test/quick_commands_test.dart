import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/settings.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/src/rust/shortcut_settings.dart';
import 'package:hspterm/workbench/app.dart';
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/quick_commands.dart';
import 'package:hspterm/workbench/quick_commands_bar.dart';
import 'package:hspterm/workbench/quick_commands_dialog.dart';
import 'package:hspterm/workbench/quick_commands_settings.dart';
import 'package:hspterm/workbench/store.dart';

import 'support/fake_backend.dart';
import 'support/terminal_cleanup.dart';

/// In-memory stand-in for the device-local record.
class MemoryGateway implements QuickCommandsGateway {
  QuickCommandsData? stored;
  bool failLoad = false, failSave = false;
  final saves = <QuickCommandsData>[];

  @override
  Future<QuickCommandsData?> load() async {
    if (failLoad) throw StateError('locked');
    return stored;
  }

  @override
  Future<void> save(QuickCommandsData value) async {
    saves.add(value);
    if (failSave) throw StateError('disk full');
    stored = value;
  }
}

QuickCommand q(
  String id,
  String command, {
  String? label,
  String group = '',
  String? hostId,
  bool sendEnter = true,
}) => QuickCommand(
  id: id,
  label: label ?? command,
  command: command,
  group: group,
  hostId: hostId,
  sendEnter: sendEnter,
);

Future<void> _pumpBar(
  WidgetTester tester, {
  required QuickCommandsController controller,
  String? hostId,
  Map<String, String> variables = const {},
  bool canSend = true,
  void Function(QuickCommand, String)? onSend,
  Size size = const Size(1200, 800),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: QuickCommandsBar(
            controller: controller,
            hostId: hostId,
            variables: variables,
            canSend: canSend,
            hosts: const [('web', '生产 · Web'), ('api', '生产 · API')],
            onSend: onSend ?? (_, _) {},
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _chip(String id) => find.byKey(ValueKey('quick-command-$id'));
Finder _key(String id) => find.byKey(ValueKey(id));

/// The arrow of the group field of the management dialog's form.
Finder _groupArrow() => find.descendant(
  of: _key('quick-command-field-group'),
  matching: find.byType(IconButton),
);

/// What the group field currently holds.
String _groupText(WidgetTester tester) => _groupField(tester).controller!.text;

/// Whether the group field has the keyboard focus.
bool _groupFocused(WidgetTester tester) =>
    _groupField(tester).focusNode!.hasFocus;

TextField _groupField(WidgetTester tester) => tester.widget<TextField>(
  find.descendant(
    of: _key('quick-command-field-group'),
    matching: find.byType(TextField),
  ),
);

void main() {
  group('store', () {
    test(
      'a fresh device starts with the presets; defaults wrap by group',
      () async {
        final c = QuickCommandsController(gateway: MemoryGateway());
        addTearDown(c.dispose);
        expect(c.loaded, isFalse);
        await c.load();
        expect(c.loaded, isTrue);
        expect(c.error, isNull);
        expect(
          c.commands.map((e) => e.id),
          quickCommandPresets.map((e) => e.id),
        );
        expect(c.commands.any((e) => e.command == 'ls -lah'), isTrue);
        expect(c.commands.any((e) => e.command == 'df -h'), isTrue);
        expect(c.commands.any((e) => e.command.startsWith('tail -f')), isTrue);
        expect(c.commands.any((e) => e.command.startsWith('ps aux')), isTrue);
        expect(
          c.commands.any((e) => e.command.startsWith('systemctl status')),
          isTrue,
        );
        expect(c.commands.any((e) => e.command == 'docker ps'), isTrue);
        expect(c.commands.any((e) => e.command == 'cd ..'), isTrue);
        expect(c.commands.any((e) => e.command == 'clear'), isTrue);
        expect(c.prefs.value.enabled, isTrue);
        expect(c.prefs.value.position, QuickCommandsPosition.below);
        expect(c.prefs.value.mode, QuickCommandsBarMode.multi);
        // Entries that need an argument do not send Enter.
        final tail = c.commands.firstWhere((e) => e.id == 'preset-tail');
        expect(tail.sendEnter, isFalse);
      },
    );

    test(
      'a stored document replaces the presets; loading twice asks once',
      () async {
        final gateway = MemoryGateway()
          ..stored = QuickCommandsData(
            commands: [
              q('a', 'uptime'),
              q('b', 'docker ps', hostId: 'web'),
            ],
            prefs: const QuickCommandsPrefs(
              enabled: false,
              position: QuickCommandsPosition.above,
              mode: QuickCommandsBarMode.multi,
            ),
          );
        final c = QuickCommandsController(gateway: gateway);
        addTearDown(c.dispose);
        await c.load();
        await c.load();
        expect(c.commands.map((e) => e.id), ['a', 'b']);
        expect(c.prefs.value.enabled, isFalse);
        expect(c.prefs.value.position, QuickCommandsPosition.above);
        expect(c.prefs.value.mode, QuickCommandsBarMode.multi);
      },
    );

    test(
      'scope: global commands show on every host, host ones only there',
      () async {
        final c = QuickCommandsController(gateway: MemoryGateway());
        addTearDown(c.dispose);
        await c.add(q('g', 'ls'));
        await c.add(q('w', 'systemctl restart nginx', hostId: 'web'));
        expect(c.commandsFor('web').map((e) => e.id), containsAll(['g', 'w']));
        expect(c.commandsFor('api').map((e) => e.id), contains('g'));
        expect(c.commandsFor('api').map((e) => e.id), isNot(contains('w')));
        expect(c.commandsFor(null).map((e) => e.id), isNot(contains('w')));
      },
    );

    test(
      'add, update, move, remove, merge and reset all go through the store',
      () async {
        final gateway = MemoryGateway();
        final c = QuickCommandsController(gateway: gateway);
        addTearDown(c.dispose);
        await c.load();
        await c.resetToPresets();
        await c.remove('preset-clear');
        expect(c.commands.any((e) => e.id == 'preset-clear'), isFalse);
        await c.add(q('x', 'echo one', group: '自定义'));
        final index = c.commands.length - 1;
        await c.move('x', -1);
        expect(c.commands[index - 1].id, 'x');
        expect(await c.update(q('x', 'echo two', group: '自定义')), isTrue);
        expect(await c.update(q('missing', 'nope')), isFalse);
        expect(c.commands[index - 1].command, 'echo two');
        expect(
          await c.merge([q('x', 'duplicate id'), q('y', 'echo three')]),
          1,
        );
        expect(c.commands.map((e) => e.id), containsAll(['x', 'y']));
        expect(c.commands.where((e) => e.id == 'x').length, 1);
        expect(await c.remove('x'), isTrue);
        expect(await c.remove('x'), isFalse);
        expect(gateway.saves.last.commands.map((e) => e.id), contains('y'));
        await c.setEnabled(false);
        await c.setPosition(QuickCommandsPosition.above);
        await c.setMode(QuickCommandsBarMode.collapsed);
        expect(gateway.stored!.prefs.enabled, isFalse);
        expect(gateway.stored!.prefs.position, QuickCommandsPosition.above);
        expect(gateway.stored!.prefs.mode, QuickCommandsBarMode.collapsed);
      },
    );

    test(
      'a failed save keeps the change for this run and is reported',
      () async {
        final gateway = MemoryGateway()..failSave = true;
        final c = QuickCommandsController(gateway: gateway);
        addTearDown(c.dispose);
        var notified = 0;
        c.addListener(() => notified++);
        await c.load();
        expect(c.error, isNull);
        await c.add(q('x', 'uptime'));
        expect(c.commands.any((e) => e.id == 'x'), isTrue);
        expect(c.error, contains('保存快捷命令失败'));
        expect(notified, greaterThanOrEqualTo(2));
      },
    );

    test('a failed read keeps the presets and says why', () async {
      final gateway = MemoryGateway()..failLoad = true;
      final c = QuickCommandsController(gateway: gateway);
      addTearDown(c.dispose);
      await c.load();
      expect(c.commands, quickCommandPresets);
      expect(c.loaded, isFalse);
      expect(c.error, contains('读取快捷命令失败'));
    });

    test('placeholders: known ones are replaced, unknown ones stay', () {
      expect(
        expandQuickCommand('ssh {user}@{host} -p {port} && cd {path} {nope}', {
          'host': 'web-01.example.test',
          'user': 'operator',
          'port': '2222',
          'path': '/var/log',
        }),
        'ssh operator@web-01.example.test -p 2222 && cd /var/log {nope}',
      );
    });

    test(
      'file gateway round-trips; damaged or foreign documents fall back',
      () async {
        final dir = await Directory.systemTemp.createTemp(
          'hspterm-quick-commands',
        );
        addTearDown(() => dir.delete(recursive: true));
        final gateway = FileQuickCommandsGateway(directory: () async => dir);
        expect(await gateway.load(), isNull, reason: 'nothing stored yet');
        await gateway.save(
          QuickCommandsData(
            commands: [
              q('a', 'ls -lah', group: '查看'),
              q('b', 'cd ..'),
            ],
            prefs: const QuickCommandsPrefs(mode: QuickCommandsBarMode.multi),
          ),
        );
        final loaded = await gateway.load();
        expect(loaded!.commands, [
          q('a', 'ls -lah', group: '查看'),
          q('b', 'cd ..'),
        ]);
        expect(loaded.prefs.mode, QuickCommandsBarMode.multi);
        expect(
          await dir.list().where((e) => e.path.endsWith('.tmp')).toList(),
          isEmpty,
        );
        expect(parseQuickCommands('{"version":2,"commands":[]}'), isNull);
        expect(parseQuickCommands('not json'), isNull);
        expect(
          parseQuickCommands(
            jsonEncode({
              'version': 1,
              'commands': [
                {'id': 'ok', 'label': 'x', 'command': 'uptime'},
                {'id': 'ok', 'label': 'dup', 'command': 'uptime'},
                {'id': 7, 'label': 'bad', 'command': 'uptime'},
                {'id': 'bad2', 'label': '', 'command': 'uptime'},
              ],
            }),
          )!.commands.map((e) => e.id),
          ['ok'],
        );
      },
    );

    test('export carries the commands only; import rejects other text', () {
      final text = encodeQuickCommandExport([
        q('a', 'ls -lah'),
        q('b', 'cd ..', hostId: 'web'),
      ]);
      final parsed = parseQuickCommandExport(text);
      expect(parsed.map((e) => e.id), ['a', 'b']);
      expect(parsed[1].hostId, 'web');
      expect(parseQuickCommandExport('{"version":1,"commands":[]}'), isEmpty);
      expect(() => parseQuickCommandExport('ls -lah'), throwsFormatException);
    });
  });

  group('area', () {
    late QuickCommandsController c;
    setUp(() async {
      c = QuickCommandsController(gateway: MemoryGateway());
      await c.load();
    });
    tearDown(() => c.dispose());

    testWidgets(
      'by default the presets show by group; collapsing the area hides them',
      (tester) async {
        await _pumpBar(tester, controller: c);
        expect(_key('quick-commands-bar'), findsOneWidget);
        expect(_key('quick-commands-multi'), findsOneWidget);
        expect(_key('quick-commands-single'), findsNothing);
        expect(_chip('preset-ls'), findsOneWidget);
        expect(_key('quick-command-group-查看'), findsOneWidget);
        expect(_key('quick-command-group-服务'), findsOneWidget);
        expect(find.text('快捷命令'), findsOneWidget);
        // Collapsed: the title row stays, the buttons go.
        await tester.tap(_key('quick-commands-toggle'));
        await tester.pumpAndSettle();
        expect(c.prefs.value.mode, QuickCommandsBarMode.collapsed);
        expect(_chip('preset-ls'), findsNothing);
        expect(_key('quick-commands-multi'), findsNothing);
        expect(_key('quick-commands-bar'), findsOneWidget);
        await tester.tap(_key('quick-commands-toggle'));
        await tester.pumpAndSettle();
        expect(_chip('preset-ls'), findsOneWidget);
        // The layout menu offers the two shapes (no one-row layout any
        // more) and remembers the choice.
        await tester.tap(_key('quick-commands-layout'));
        await tester.pumpAndSettle();
        expect(_key('quick-commands-layout-single'), findsNothing);
        await tester.tap(_key('quick-commands-layout-collapsed'));
        await tester.pumpAndSettle();
        expect(c.prefs.value.mode, QuickCommandsBarMode.collapsed);
        await tester.tap(_key('quick-commands-layout'));
        await tester.pumpAndSettle();
        await tester.tap(_key('quick-commands-layout-multi'));
        await tester.pumpAndSettle();
        expect(c.prefs.value.mode, QuickCommandsBarMode.multi);
        expect(_key('quick-commands-multi'), findsOneWidget);
        expect(_chip('preset-ls'), findsOneWidget);
      },
    );

    testWidgets(
      "a click sends the expanded text with its entry; Enter follows the entry's own flag",
      (tester) async {
        // Only the variable command and one preset: everything fits without
        // scrolling.
        for (final command in c.commands) {
          await c.remove(command.id);
        }
        await c.add(q('who', 'ssh {user}@{host} -p {port}', group: '自定义'));
        await c.add(q('ls', 'ls -lah'));
        // Multi-row: every button is built, the new one included.
        await c.setMode(QuickCommandsBarMode.multi);
        final sent = <(String, String)>[];
        await _pumpBar(
          tester,
          controller: c,
          variables: const {'host': 'web-01', 'user': 'op', 'port': '22'},
          onSend: (command, text) => sent.add((command.id, text)),
        );
        await tester.tap(_chip('ls'));
        await tester.pumpAndSettle();
        await tester.tap(_chip('who'));
        await tester.pumpAndSettle();
        expect(sent, [('ls', 'ls -lah'), ('who', 'ssh op@web-01 -p 22')]);
        // The button's tooltip names what will be sent.
        await tester.longPress(_chip('who'));
        await tester.pump(const Duration(milliseconds: 600));
        expect(find.textContaining('ssh op@web-01 -p 22'), findsWidgets);
      },
    );

    testWidgets('no connected terminal: the buttons stay but do nothing', (
      tester,
    ) async {
      var sent = 0;
      await _pumpBar(
        tester,
        controller: c,
        canSend: false,
        onSend: (_, _) => sent++,
      );
      final button = tester.widget<TextButton>(_chip('preset-ls'));
      expect(button.onPressed, isNull);
      expect(find.textContaining('未连接'), findsOneWidget);
      await tester.tap(_chip('preset-ls'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(sent, 0);
    });

    testWidgets(
      'host-scoped commands show only on their host; an empty host offers adding',
      (tester) async {
        await c.add(
          q('nginx', 'systemctl restart nginx', hostId: 'web', group: '服务'),
        );
        await _pumpBar(tester, controller: c, hostId: 'web');
        expect(_chip('nginx'), findsOneWidget);
        await _pumpBar(tester, controller: c, hostId: 'api');
        expect(_chip('nginx'), findsNothing);
        expect(_chip('preset-ls'), findsOneWidget);
        for (final command in c.commands) {
          await c.remove(command.id);
        }
        await _pumpBar(tester, controller: c, hostId: 'api');
        expect(_key('quick-commands-empty'), findsOneWidget);
        expect(_key('quick-commands-add'), findsOneWidget);
      },
    );

    testWidgets('switched off in the settings the area takes no space', (
      tester,
    ) async {
      await c.setEnabled(false);
      await _pumpBar(tester, controller: c);
      expect(_key('quick-commands-bar'), findsNothing);
      expect(_chip('preset-ls'), findsNothing);
    });

    testWidgets('the manage entry opens the management dialog', (tester) async {
      await _pumpBar(tester, controller: c, hostId: 'web');
      await tester.tap(_key('quick-commands-manage'));
      await tester.pumpAndSettle();
      expect(_key('quick-commands-dialog'), findsOneWidget);
      expect(_key('quick-command-row-preset-ls'), findsOneWidget);
      await tester.tap(_key('quick-command-close'));
      await tester.pumpAndSettle();
      expect(_key('quick-commands-dialog'), findsNothing);
    });
  });

  group('management dialog', () {
    late QuickCommandsController c;
    late MemoryGateway gateway;
    const hosts = [('web', '生产 · Web'), ('api', '生产 · API')];

    setUp(() async {
      gateway = MemoryGateway();
      c = QuickCommandsController(gateway: gateway);
      await c.load();
    });
    tearDown(() => c.dispose());

    Future<void> mount(WidgetTester tester, {String? hostId}) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 900);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                key: const ValueKey('open'),
                onPressed: () => showQuickCommandsDialog(
                  context,
                  c,
                  hosts: hosts,
                  currentHostId: hostId,
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(_key('open'));
      await tester.pumpAndSettle();
      expect(_key('quick-commands-dialog'), findsOneWidget);
    }

    testWidgets(
      'add: label, command, group, scope and Enter flag reach the list and the store',
      (tester) async {
        await mount(tester);
        await tester.tap(_key('quick-command-add-new'));
        await tester.pumpAndSettle();
        await tester.enterText(
          _key('quick-command-field-command'),
          'tail -n 100 {path}/app.log',
        );
        await tester.enterText(_key('quick-command-field-group'), '日志');
        // Pick the second host of the scope dropdown.
        await tester.tap(find.byType(DropdownButtonFormField<String?>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('生产 · Web').last);
        await tester.pumpAndSettle();
        await tester.tap(_key('quick-command-field-enter'));
        await tester.pumpAndSettle();
        await tester.tap(_key('quick-command-save'));
        await tester.pumpAndSettle();
        final added = c.commands.last;
        expect(added.command, 'tail -n 100 {path}/app.log');
        expect(added.group, '日志');
        expect(added.hostId, 'web');
        expect(added.sendEnter, isFalse);
        expect(
          added.label,
          'tail -n 100 {path}/app.log',
          reason: 'blank label shows the command',
        );
        expect(_key('quick-command-row-${added.id}'), findsOneWidget);
        expect(find.text('已保存：tail -n 100 {path}/app.log'), findsOneWidget);
        expect(gateway.stored!.commands.last.id, added.id);
      },
    );

    testWidgets('group: the arrow lists the saved groups once each, in order; '
        'a pick fills the field and saves', (tester) async {
      // One duplicate of a preset group and one that sorts first.
      await c.add(q('dup', 'uptime', group: '服务'));
      await c.add(q('alias', 'alias ll', group: 'Alias'));
      await mount(tester);
      await tester.tap(_key('quick-command-add-new'));
      await tester.pumpAndSettle();
      await tester.enterText(_key('quick-command-field-command'), 'git status');
      // Nothing typed into the field: the arrow alone opens the list.
      await tester.tap(_groupArrow());
      await tester.pumpAndSettle();
      // The arrow opens the list and leaves the field ready for typing.
      expect(_groupText(tester), isEmpty);
      expect(_groupFocused(tester), isTrue);
      const listed = ['Alias', '导航', '服务', '查看'];
      for (final name in listed) {
        expect(find.widgetWithText(MenuItemButton, name), findsOneWidget);
      }
      expect(find.byType(MenuItemButton), findsNWidgets(listed.length));
      final tops = [
        for (final name in listed)
          tester.getTopLeft(find.widgetWithText(MenuItemButton, name)).dy,
      ];
      expect(tops, orderedEquals(tops.toList()..sort()));
      // The arrow toggles the list; so does a tap into the field.
      await tester.tap(_groupArrow());
      await tester.pumpAndSettle();
      expect(find.byType(MenuItemButton), findsNothing);
      await tester.tap(_key('quick-command-field-group'));
      await tester.pumpAndSettle();
      expect(find.byType(MenuItemButton), findsNWidgets(listed.length));
      await tester.tap(_key('quick-command-field-group'));
      await tester.pumpAndSettle();
      expect(find.byType(MenuItemButton), findsNothing);
      await tester.tap(_groupArrow());
      await tester.pumpAndSettle();
      expect(find.byType(MenuItemButton), findsNWidgets(listed.length));
      await tester.tap(find.widgetWithText(MenuItemButton, '服务'));
      await tester.pumpAndSettle();
      expect(find.byType(MenuItemButton), findsNothing);
      expect(_groupText(tester), '服务');
      await tester.tap(_key('quick-command-save'));
      await tester.pumpAndSettle();
      expect(c.commands.last.group, '服务');
      expect(gateway.stored!.commands.last.group, '服务');
    });

    testWidgets('group: a typed name the list does not know saves as typed; '
        'Enter with no match keeps it', (tester) async {
      await mount(tester);
      await tester.tap(_key('quick-command-add-new'));
      await tester.pumpAndSettle();
      await tester.enterText(
        _key('quick-command-field-command'),
        'tail -f app.log',
      );
      await tester.enterText(_key('quick-command-field-group'), '日志');
      await tester.pumpAndSettle();
      // Typing opened the list too; nothing is highlighted for an unknown
      // name, and Enter closes it without replacing the text.
      expect(find.widgetWithText(MenuItemButton, '查看'), findsOneWidget);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(find.byType(MenuItemButton), findsNothing);
      expect(_groupText(tester), '日志');
      await tester.tap(_key('quick-command-save'));
      await tester.pumpAndSettle();
      expect(c.commands.last.group, '日志');
      // The new group is in the list next time the arrow opens it.
      await tester.tap(_key('quick-command-add-new'));
      await tester.pumpAndSettle();
      await tester.tap(_groupArrow());
      await tester.pumpAndSettle();
      expect(find.widgetWithText(MenuItemButton, '日志'), findsOneWidget);
    });

    testWidgets('group: typing highlights the first match and Enter fills it', (
      tester,
    ) async {
      await mount(tester);
      await tester.tap(_key('quick-command-add-new'));
      await tester.pumpAndSettle();
      await tester.enterText(_key('quick-command-field-group'), '查');
      await tester.pumpAndSettle();
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(_groupText(tester), '查看');
      expect(find.byType(MenuItemButton), findsNothing);
    });

    testWidgets('group: with no saved groups the list says so', (tester) async {
      for (final command in c.commands) {
        await c.remove(command.id);
      }
      await mount(tester);
      await tester.tap(_key('quick-command-add-new'));
      await tester.pumpAndSettle();
      await tester.tap(_groupArrow());
      await tester.pumpAndSettle();
      expect(find.widgetWithText(MenuItemButton, '暂无分组'), findsOneWidget);
      expect(find.byType(MenuItemButton), findsOneWidget);
      // The field still takes a new name.
      await tester.tap(_key('quick-command-field-group'));
      await tester.pumpAndSettle();
      await tester.enterText(_key('quick-command-field-group'), '首个');
      expect(_groupText(tester), '首个');
    });

    testWidgets('edit and delete apply at once; an empty command is refused', (
      tester,
    ) async {
      await mount(tester);
      await tester.tap(_key('quick-command-edit-preset-df'));
      await tester.pumpAndSettle();
      await tester.enterText(_key('quick-command-field-command'), 'df -h /var');
      await tester.enterText(_key('quick-command-field-label'), '磁盘');
      await tester.tap(_key('quick-command-save'));
      await tester.pumpAndSettle();
      final edited = c.commands.firstWhere((e) => e.id == 'preset-df');
      expect(edited.command, 'df -h /var');
      expect(edited.label, '磁盘');
      expect(find.text('磁盘'), findsWidgets);
      await tester.tap(_key('quick-command-edit-preset-df'));
      await tester.pumpAndSettle();
      await tester.enterText(_key('quick-command-field-command'), '   ');
      await tester.tap(_key('quick-command-save'));
      await tester.pumpAndSettle();
      expect(find.text('命令不能为空。'), findsOneWidget);
      expect(
        c.commands.firstWhere((e) => e.id == 'preset-df').command,
        'df -h /var',
      );
      await tester.tap(_key('quick-command-delete-preset-df'));
      await tester.pumpAndSettle();
      expect(c.commands.any((e) => e.id == 'preset-df'), isFalse);
      expect(_key('quick-command-row-preset-df'), findsNothing);
      expect(gateway.stored!.commands.any((e) => e.id == 'preset-df'), isFalse);
    });

    testWidgets(
      'reorder moves an entry within the list and persists the order',
      (tester) async {
        await mount(tester);
        final before = c.commands.map((e) => e.id).toList();
        await tester.tap(_key('quick-command-down-preset-ls'));
        await tester.pumpAndSettle();
        final after = c.commands.map((e) => e.id).toList();
        expect(after[1], 'preset-ls');
        expect(after[0], before[1]);
        expect(gateway.stored!.commands.map((e) => e.id).toList(), after);
        // The first entry cannot move up.
        await tester.tap(
          _key('quick-command-up-${after.first}'),
          warnIfMissed: false,
        );
        await tester.pumpAndSettle();
        expect(c.commands.map((e) => e.id).toList(), after);
      },
    );

    testWidgets('the filter narrows the list to global or one host', (
      tester,
    ) async {
      await c.add(q('api-only', 'pm2 list', hostId: 'api'));
      await mount(tester);
      // The list starts unfiltered (the new row sits past the fold); the
      // host filter is what brings it into view.
      expect(find.text('全部命令'), findsOneWidget);
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('生产 · API').last);
      await tester.pumpAndSettle();
      expect(_key('quick-command-row-api-only'), findsOneWidget);
      expect(_key('quick-command-row-preset-ls'), findsNothing);
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全局命令').last);
      await tester.pumpAndSettle();
      expect(_key('quick-command-row-api-only'), findsNothing);
      expect(_key('quick-command-row-preset-ls'), findsOneWidget);
    });

    testWidgets(
      'a new entry starts scoped to the host the list is filtered to',
      (tester) async {
        await mount(tester);
        await tester.tap(find.byType(DropdownButtonFormField<String>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('生产 · Web').last);
        await tester.pumpAndSettle();
        await tester.tap(_key('quick-command-add-new'));
        await tester.pumpAndSettle();
        await tester.enterText(_key('quick-command-field-command'), 'nginx -t');
        await tester.tap(_key('quick-command-save'));
        await tester.pumpAndSettle();
        expect(c.commands.last.hostId, 'web');
      },
    );

    testWidgets(
      'restoring the presets asks first and keeps the display settings',
      (tester) async {
        await c.add(q('mine', 'uptime'));
        await c.setMode(QuickCommandsBarMode.multi);
        await mount(tester);
        await tester.tap(_key('quick-command-reset'));
        await tester.pumpAndSettle();
        expect(find.text('恢复预置快捷命令？'), findsOneWidget);
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(c.commands.any((e) => e.id == 'mine'), isTrue);
        await tester.tap(_key('quick-command-reset'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '恢复预置'));
        await tester.pumpAndSettle();
        expect(
          c.commands.map((e) => e.id),
          quickCommandPresets.map((e) => e.id),
        );
        expect(c.prefs.value.mode, QuickCommandsBarMode.multi);
      },
    );

    testWidgets(
      'export copies JSON; import appends the clipboard entries after confirmation',
      (tester) async {
        String? clipboard;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboard =
                  (call.arguments as Map<Object?, Object?>)['text'] as String;
            }
            if (call.method == 'Clipboard.getData') return {'text': clipboard};
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await mount(tester);
        await tester.tap(_key('quick-command-export'));
        await tester.pumpAndSettle();
        expect(
          parseQuickCommandExport(clipboard!).map((e) => e.id),
          quickCommandPresets.map((e) => e.id),
        );
        expect(find.text('已复制 10 条到剪贴板（JSON）。'), findsOneWidget);
        // Import: only the new entries are appended, after a confirmation.
        clipboard = encodeQuickCommandExport([
          q('preset-ls', 'ls -lah'),
          q('imported', 'journalctl -xe', group: '导入'),
        ]);
        await tester.tap(_key('quick-command-import'));
        await tester.pumpAndSettle();
        expect(find.text('导入快捷命令？'), findsOneWidget);
        await tester.tap(find.text('追加导入'));
        await tester.pumpAndSettle();
        expect(
          c.commands.map((e) => e.id),
          containsAll(['imported', 'preset-ls']),
        );
        expect(c.commands.where((e) => e.id == 'preset-ls').length, 1);
        expect(find.text('已导入 1 条命令。'), findsOneWidget);
        // Anything that is not an export is refused.
        clipboard = 'rm -rf /';
        await tester.tap(_key('quick-command-import'));
        await tester.pumpAndSettle();
        expect(find.text('剪贴板内容不是快捷命令导出（JSON）。'), findsOneWidget);
        expect(c.commands.length, quickCommandPresets.length + 1);
      },
    );
  });

  group('settings', () {
    testWidgets('the switch hides the area; position and layout save at once', (
      tester,
    ) async {
      final gateway = MemoryGateway();
      final c = QuickCommandsController(gateway: gateway);
      addTearDown(c.dispose);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 800);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [
                QuickCommandsSettingsPanel(
                  controller: c,
                  hosts: const [('web', '生产 · Web')],
                ),
                QuickCommandsBar(controller: c, onSend: (_, _) {}),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(_key('quick-commands-bar'), findsOneWidget);
      final enable = tester.widget<SwitchListTile>(
        _key('quick-commands-enabled'),
      );
      expect(enable.value, isTrue);
      await tester.tap(_key('quick-commands-enabled'));
      await tester.pumpAndSettle();
      expect(c.prefs.value.enabled, isFalse);
      expect(gateway.stored!.prefs.enabled, isFalse);
      expect(_key('quick-commands-bar'), findsNothing);
      await tester.tap(_key('quick-commands-enabled'));
      await tester.pumpAndSettle();
      expect(_key('quick-commands-bar'), findsOneWidget);
      await tester.tap(_key('quick-commands-position'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('终端上方（标签栏之下）').last);
      await tester.pumpAndSettle();
      expect(c.prefs.value.position, QuickCommandsPosition.above);
      await tester.tap(_key('quick-commands-mode'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('折叠 · 仅标题栏').last);
      await tester.pumpAndSettle();
      expect(c.prefs.value.mode, QuickCommandsBarMode.collapsed);
      expect(gateway.stored!.prefs.mode, QuickCommandsBarMode.collapsed);
      await tester.tap(_key('quick-commands-mode'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('多行 · 按分类分段 · 自动换行').last);
      await tester.pumpAndSettle();
      expect(c.prefs.value.mode, QuickCommandsBarMode.multi);
      expect(_key('quick-commands-multi'), findsOneWidget);
      // The manager opens from the settings too.
      await tester.tap(_key('quick-commands-open-manager'));
      await tester.pumpAndSettle();
      expect(_key('quick-commands-dialog'), findsOneWidget);
      await tester.tap(_key('quick-command-close'));
      await tester.pumpAndSettle();
    });

    testWidgets(
      'a failed save is shown under the switch and the value stays in effect',
      (tester) async {
        final c = QuickCommandsController(
          gateway: MemoryGateway()..failSave = true,
        );
        addTearDown(c.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ListView(
                children: [QuickCommandsSettingsPanel(controller: c)],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(_key('quick-commands-enabled'));
        await tester.pumpAndSettle();
        expect(c.prefs.value.enabled, isFalse);
        expect(find.textContaining('保存快捷命令失败'), findsOneWidget);
      },
    );

    testWidgets(
      'settings page: desktop shows the entry under 终端与输入; the touch shell does not',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1400, 900);
        addTearDown(tester.view.reset);
        final model = WorkbenchModel()..show(WorkPage.settings);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SettingsPage(
                model: model,
                quickCommandsSettingsBuilder: (_) =>
                    const Text('QC-SETTINGS-ENTRY'),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(_key('settings-终端与输入'));
        await tester.pumpAndSettle();
        expect(find.text('QC-SETTINGS-ENTRY'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        touchShellOverride = true;
        addTearDown(() => touchShellOverride = null);
        final touchModel = WorkbenchModel()..show(WorkPage.settings);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SettingsPage(
                model: touchModel,
                quickCommandsSettingsBuilder: (_) =>
                    const Text('QC-SETTINGS-ENTRY'),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(_key('settings-终端与输入'));
        await tester.pumpAndSettle();
        expect(find.text('QC-SETTINGS-ENTRY'), findsNothing);
      },
    );
  });

  group('terminal column', () {
    Future<void> mount(
      WidgetTester tester,
      WorkbenchModel model, {
      required ValueNotifier<bool> above,
    }) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 900);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        PrototypeApp(
          model: model,
          terminalBuilder: (_, _) =>
              const SizedBox.expand(key: ValueKey('fake-terminal')),
          quickCommandsBuilder: (_) =>
              const SizedBox(key: ValueKey('fake-quick-commands'), height: 40),
          quickCommandsAbove: above,
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'desktop: the area sits under the terminal, or above it per the preference',
      (tester) async {
        final model = WorkbenchModel()
          ..demo()
          ..transfers.clear();
        final above = ValueNotifier(false);
        addTearDown(above.dispose);
        await mount(tester, model, above: above);
        final terminal = tester.getRect(
          find.byKey(const ValueKey('fake-terminal')),
        );
        final area = tester.getRect(
          find.byKey(const ValueKey('fake-quick-commands')),
        );
        expect(area.top, greaterThanOrEqualTo(terminal.bottom - 1));
        expect(area.bottom, lessThanOrEqualTo(900));
        above.value = true;
        await tester.pumpAndSettle();
        final moved = tester.getRect(
          find.byKey(const ValueKey('fake-quick-commands')),
        );
        final shifted = tester.getRect(
          find.byKey(const ValueKey('fake-terminal')),
        );
        expect(moved.bottom, lessThanOrEqualTo(shifted.top + 1));
        expect(shifted.top, greaterThanOrEqualTo(moved.top));
      },
    );

    testWidgets(
      'without a builder the terminal column is exactly what it was',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1400, 900);
        addTearDown(tester.view.reset);
        final model = WorkbenchModel()
          ..demo()
          ..transfers.clear();
        await tester.pumpWidget(
          PrototypeApp(
            model: model,
            terminalBuilder: (_, _) =>
                const SizedBox.expand(key: ValueKey('fake-terminal')),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('fake-quick-commands')), findsNothing);
        expect(find.byKey(const ValueKey('fake-terminal')), findsOneWidget);
      },
    );
  });

  group('workbench', () {
    testWidgets(
      'a click sends text then Enter to the focused terminal; never a local shell',
      (tester) async {
        final backend = FakeBackend();
        final model = _QuickCommandsModel(backend);
        final gateway = MemoryGateway()
          ..stored = QuickCommandsData(
            commands: [
              q('lines', 'echo a\necho b'),
              q('noenter', 'tail -f ', sendEnter: false),
              q(
                'scoped',
                'pm2 list',
                hostId: 'host-00000000000000000000000000000001',
              ),
              q('other', 'uptime', hostId: 'someone-else'),
            ],
          );
        // The catalog load runs real async work (store, typography); under
        // the widget clock it needs runAsync to complete.
        await tester.runAsync(() async {
          await model.load();
          model.openHost(model.hosts.single);
          await Future<void>.delayed(Duration.zero);
        });
        final source = model.focus! as LiveTerminalSession;
        source.controller.phase = 'Connected';
        source.controller.generation = 1;
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1400, 900);
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          WorkbenchApp(model: model, quickCommandsGateway: gateway),
        );
        // A live terminal keeps scheduling frames (cursor blink); bounded
        // pumps instead of pumpAndSettle, which would never settle.
        Future<void> settle() async {
          for (var n = 0; n < 6; n++) {
            await tester.pump(const Duration(milliseconds: 100));
          }
        }

        await settle();
        try {
          expect(_key('quick-commands-bar'), findsOneWidget);
          // Opening the host writes the device-local recent list, which
          // this fixture has no Rust core for; the transient failure notice
          // would otherwise cover the area for the next few seconds.
          ScaffoldMessenger.maybeOf(tester.element(_key('quick-commands-bar')))
              ?.clearSnackBars();
          await settle();
          expect(_chip('scoped'), findsOneWidget);
          expect(_chip('other'), findsNothing, reason: 'other host only');
          expect(backend.texts, isEmpty);
          // The input queue chains on work scheduled in both clocks (the
          // model's real-async setup and the widget clock): a tap lands on
          // the widget clock, the queue settles across both.
          await tester.tap(_chip('lines'));
          await drainAsync(tester, source.controller.flushInput());
          expect(backend.texts, ['echo a', 'echo b']);
          expect(backend.keys.map((k) => k.key), ['Enter', 'Enter']);
          expect(
            backend.keys.every((k) => k.modifiers == 0 && k.kind == 0),
            isTrue,
          );
          await tester.tap(_chip('noenter'));
          await drainAsync(tester, source.controller.flushInput());
          expect(backend.texts.last, 'tail -f ');
          expect(
            backend.keys.length,
            2,
            reason: 'no Enter for a no-Enter entry',
          );
          // A disconnected terminal: the button stays, a click sends nothing
          // and reconnects nothing.
          final sent = backend.texts.length, entered = backend.keys.length;
          final connects = backend.connects;
          source.controller.phase = 'Disconnected';
          model.changed();
          await settle();
          final button = tester.widget<TextButton>(_chip('scoped'));
          expect(button.onPressed, isNull);
          await tester.tap(_chip('scoped'), warnIfMissed: false);
          await settle();
          // The drop also armed the model's delayed auto-reconnect check;
          // let it fire so nothing is left pending (and nothing reconnects).
          await tester.pump(const Duration(seconds: 4));
          expect(backend.texts.length, sent);
          expect(backend.keys.length, entered);
          expect(backend.connects, connects);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await drainAsync(tester, model.shutdown());
          // Shutting the controller down reads as a drop to the model, which
          // arms its (here inert) delayed reconnect check; let it expire.
          await tester.pump(const Duration(seconds: 4));
          model.dispose();
        }
      },
    );
  });
}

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

/// Router-only fixture: no preview cache, no native library, a fake core.
class _QuickCommandsModel extends LiveWorkbenchModel {
  _QuickCommandsModel(FakeBackend backend)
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
