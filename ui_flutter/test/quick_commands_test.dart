import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/design.dart' show Tool;
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/settings.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/src/rust/frb_generated.dart' show RustLib, RustLibApi;
import 'package:hspterm/src/rust/shortcut_settings.dart';
import 'package:hspterm/workbench/app.dart';
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/quick_commands.dart';
import 'package:hspterm/workbench/quick_commands_bar.dart';
import 'package:hspterm/workbench/quick_commands_dialog.dart';
import 'package:hspterm/workbench/quick_commands_settings.dart';
import 'package:hspterm/workbench/store.dart';

import 'support/fake_backend.dart';
import 'support/quick_commands_fakes.dart';
import 'support/terminal_cleanup.dart';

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

/// Scrolls the dialog's list until [finder] is built: its rows are lazy,
/// and a list of presets runs past the fold.
Future<void> _scrollRowIntoView(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    60,
    scrollable: find.descendant(
      of: find.byType(ListView),
      matching: find.byType(Scrollable),
    ),
  );
  await tester.pumpAndSettle();
}

/// A pre-vault device file: the preferences and the commands together,
/// as the build before the vault wrote it.
String legacyDocument(
  List<QuickCommand> commands, {
  QuickCommandsPrefs prefs = const QuickCommandsPrefs(),
}) => jsonEncode({
  'version': 1,
  'prefs': prefs.toJson(),
  'commands': [for (final c in commands) c.toJson()],
});

/// The bridge's four quick-command calls without the native library.
class _Bridge extends Fake implements RustLibApi {
  final stored = <rust.QuickCommandRecord>[];
  int lists = 0;
  final upserts = <rust.QuickCommandRecord>[];
  final deletes = <String>[];
  final reorders = <List<String>>[];

  @override
  Future<List<rust.QuickCommandRecord>> crateApiListQuickCommands() async {
    lists++;
    return [...stored]..sort(QuickCommandsController.displayOrder);
  }

  @override
  Future<rust.QuickCommandRecord> crateApiUpsertQuickCommand({
    required rust.QuickCommandRecord record,
  }) async {
    upserts.add(record);
    final stored_ = rust.QuickCommandRecord(
      id: record.id,
      name: record.name.trim(),
      command: record.command,
      groupName: record.groupName,
      hostId: record.hostId,
      sendEnter: record.sendEnter,
      sortOrder: record.sortOrder,
      updatedAt: 1,
    );
    final index = stored.indexWhere((r) => r.id == record.id);
    index < 0 ? stored.add(stored_) : stored[index] = stored_;
    return stored_;
  }

  @override
  Future<void> crateApiDeleteQuickCommand({required String id}) async {
    deletes.add(id);
    stored.removeWhere((r) => r.id == id);
  }

  @override
  Future<void> crateApiReorderQuickCommands({required List<String> ids}) async {
    reorders.add(List.of(ids));
    for (var i = 0; i < ids.length; i++) {
      final index = stored.indexWhere((r) => r.id == ids[i]);
      final record = stored[index];
      stored[index] = rust.QuickCommandRecord(
        id: record.id,
        name: record.name,
        command: record.command,
        groupName: record.groupName,
        hostId: record.hostId,
        sendEnter: record.sendEnter,
        sortOrder: i,
        updatedAt: record.updatedAt + 1,
      );
    }
  }
}

void main() {
  group('store', () {
    test('a fresh device starts with the presets, written into the empty library once', () async {
      final store = FakeQuickCommandsStore();
      final gateway = MemoryQuickCommandsGateway();
      final c = QuickCommandsController(store: store, gateway: gateway);
      addTearDown(c.dispose);
      expect(c.loaded, isFalse);
      await c.load();
      expect(c.loaded, isTrue);
      expect(c.error, isNull);
      expect(c.commands.map((e) => e.id), quickCommandPresets.map((e) => e.id));
      expect(c.commands, quickCommandPresets);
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
      // The presets went into the library in their order, all global.
      expect(store.upserts.length, quickCommandPresets.length);
      expect(store.upserts.map((r) => r.sortOrder), [
        for (var i = 0; i < quickCommandPresets.length; i++) i,
      ]);
      expect(store.upserts.every((r) => r.hostId == null), isTrue);
      expect(
        store.upserts.every((r) => r.updatedAt == 0),
        isTrue,
        reason: 'the vault stamps updated_at',
      );
      expect(store.ids, quickCommandPresets.map((e) => e.id));
      // The file written afterwards carries the preferences alone and
      // marks the device as seeded.
      expect(gateway.saves.length, 1);
      expect(gateway.stored!.commands, isEmpty);
      expect(gateway.stored!.prefs, const QuickCommandsPrefs());
      expect(c.migrated, 0);
      // The next start finds the library and the file: nothing is
      // seeded again.
      final again = QuickCommandsController(store: store, gateway: gateway);
      addTearDown(again.dispose);
      await again.load();
      expect(store.lists, 2);
      expect(store.upserts.length, quickCommandPresets.length);
      expect(
        again.commands.map((e) => e.id),
        quickCommandPresets.map((e) => e.id),
      );
    });

    test('seeding is once per device: a device whose file exists does not seed an emptied library', () async {
      // The user deleted every command; the file (default preferences)
      // stays and says so.
      final store = FakeQuickCommandsStore();
      final gateway = MemoryQuickCommandsGateway()
        ..stored = const QuickCommandsData();
      final c = QuickCommandsController(store: store, gateway: gateway);
      addTearDown(c.dispose);
      await c.load();
      expect(c.loaded, isTrue);
      expect(c.commands, isEmpty);
      expect(store.upserts, isEmpty);
      expect(gateway.saves, isEmpty);
      expect(c.error, isNull);
    });

    test(
      'a stored library replaces the presets; loading twice asks once',
      () async {
        final store = FakeQuickCommandsStore()
          ..seed([q('a', 'uptime'), q('b', 'docker ps', hostId: 'web')]);
        final gateway = MemoryQuickCommandsGateway()
          ..stored = const QuickCommandsData(
            commands: [],
            prefs: QuickCommandsPrefs(
              enabled: false,
              position: QuickCommandsPosition.above,
              mode: QuickCommandsBarMode.multi,
            ),
          );
        final c = QuickCommandsController(store: store, gateway: gateway);
        addTearDown(c.dispose);
        await c.load();
        await c.load();
        expect(c.commands.map((e) => e.id), ['a', 'b']);
        expect(store.lists, 1);
        expect(store.upserts, isEmpty, reason: 'not empty: nothing seeded');
        expect(c.prefs.value.enabled, isFalse);
        expect(c.prefs.value.position, QuickCommandsPosition.above);
        expect(c.prefs.value.mode, QuickCommandsBarMode.multi);
      },
    );

    test(
      'scope: global commands show on every host, host ones only there',
      () async {
        final c = fakeController();
        addTearDown(c.dispose);
        await c.load();
        expect(await c.add(q('g', 'ls')), isTrue);
        expect(
          await c.add(q('w', 'systemctl restart nginx', hostId: 'web')),
          isTrue,
        );
        expect(c.commandsFor('web').map((e) => e.id), containsAll(['g', 'w']));
        expect(c.commandsFor('api').map((e) => e.id), contains('g'));
        expect(c.commandsFor('api').map((e) => e.id), isNot(contains('w')));
        expect(c.commandsFor(null).map((e) => e.id), isNot(contains('w')));
        // One scope exactly: the global one, or that host's own.
        expect(c.commandsInScope('web').map((e) => e.id), ['w']);
        expect(c.commandsInScope(null).map((e) => e.id), [
          for (final p in quickCommandPresets) p.id,
          'g',
        ]);
      },
    );

    test(
      'add, update, move, remove, merge and reset all go through the vault',
      () async {
        final store = FakeQuickCommandsStore(hosts: savedHosts);
        final gateway = MemoryQuickCommandsGateway();
        final c = QuickCommandsController(store: store, gateway: gateway);
        addTearDown(c.dispose);
        await c.load();
        final seeded = store.upserts.length;
        await c.resetToPresets();
        // Reset: everything that is not a preset deleted, the presets
        // written in their order.
        expect(store.upserts.length, seeded + quickCommandPresets.length);
        expect(
          store.upserts.skip(seeded).map((r) => r.sortOrder),
          List.generate(quickCommandPresets.length, (i) => i),
        );
        await c.remove('preset-clear');
        expect(c.commands.any((e) => e.id == 'preset-clear'), isFalse);
        expect(store.deletes, ['preset-clear']);
        expect(store.records.any((r) => r.id == 'preset-clear'), isFalse);
        expect(await c.add(q('x', 'echo one', group: '自定义')), isTrue);
        final index = c.commands.length - 1;
        // A new entry takes the position after its scope's last one.
        expect(store.upserts.last.sortOrder, 9);
        expect(store.upserts.last.name, 'echo one');
        await c.move('x', -1);
        expect(c.commands[index - 1].id, 'x');
        // The reorder carries the global scope's list, in its new order.
        expect(store.reorders.single, c.commands.map((e) => e.id).toList());
        expect([
          for (final r in store.records) '${r.id}:${r.sortOrder}',
        ], containsAll(['x:8', 'preset-cd:9']));
        expect(await c.update(q('x', 'echo two', group: '自定义')), isTrue);
        expect(await c.update(q('missing', 'nope')), isFalse);
        expect(c.commands[index - 1].command, 'echo two');
        // An edit keeps the entry's position within its scope.
        expect(store.upserts.last.sortOrder, 8);
        // Moving to another scope lands at that scope's end.
        expect(
          await c.update(
            q('x', 'echo two', group: '自定义', hostId: 'web', sendEnter: false),
          ),
          isTrue,
        );
        expect(store.upserts.last.sortOrder, 0);
        expect(store.upserts.last.hostId, 'web');
        expect(c.commandsInScope('web').single.id, 'x');
        expect(c.commandsInScope(null).map((e) => e.id), isNot(contains('x')));
        expect(
          await c.merge([q('x', 'duplicate id'), q('y', 'echo three')]),
          1,
        );
        expect(c.commands.map((e) => e.id), containsAll(['x', 'y']));
        expect(c.commands.where((e) => e.id == 'x').length, 1);
        // y came in global: the host scope still holds x alone.
        expect(c.commandsInScope('web').map((e) => e.id), ['x']);
        expect(c.commandsInScope(null).last.id, 'y');
        expect(await c.remove('x'), isTrue);
        expect(await c.remove('x'), isFalse);
        expect(store.ids, c.commands.map((e) => e.id));
        expect(c.commandsInScope('web'), isEmpty);
        // The display preferences never touch the vault.
        final writes =
            store.upserts.length + store.deletes.length + store.reorders.length;
        await c.setEnabled(false);
        await c.setPosition(QuickCommandsPosition.above);
        await c.setMode(QuickCommandsBarMode.collapsed);
        expect(
          store.upserts.length + store.deletes.length + store.reorders.length,
          writes,
        );
        expect(gateway.stored!.prefs.enabled, isFalse);
        expect(gateway.stored!.prefs.position, QuickCommandsPosition.above);
        expect(gateway.stored!.prefs.mode, QuickCommandsBarMode.collapsed);
        expect(gateway.stored!.commands, isEmpty);
      },
    );

    test('a refused write changes nothing, says why, and clears on the next success', () async {
      final store = FakeQuickCommandsStore();
      final c = fakeController(store: store);
      addTearDown(c.dispose);
      var notified = 0;
      c.addListener(() => notified++);
      await c.load();
      expect(c.error, isNull);
      store
        ..failUpsert = AnyhowException('快捷命令超过安全容量；未修改原数据')
        ..failDelete = AnyhowException('快捷命令已不存在，请刷新列表');
      final before = c.commands.length;
      expect(await c.add(q('x', 'uptime')), isFalse);
      expect(c.commands.length, before);
      expect(store.records.any((r) => r.id == 'x'), isFalse);
      expect(c.error, '保存快捷命令失败；未写入。（快捷命令超过安全容量；未修改原数据）');
      expect(notified, greaterThanOrEqualTo(1));
      expect(await c.remove('preset-ls'), isFalse);
      expect(c.error, '删除快捷命令失败。（快捷命令已不存在，请刷新列表）');
      expect(c.commands.length, before);
      store
        ..failUpsert = null
        ..failDelete = null;
      expect(await c.add(q('x', 'uptime')), isTrue);
      expect(c.error, isNull);
      // A Dart-side failure (no vault sentence) reads as the operation.
      store.failReorder = StateError('down');
      await c.move('preset-ls', 1);
      expect(c.error, '排序未保存；重启后恢复原顺序。');
      expect(c.commands.first.id, 'preset-ls');
    });

    test('a host-scoped entry for a host that is not formally saved is refused with the way out', () async {
      final store = FakeQuickCommandsStore(hosts: {'web'});
      final c = fakeController(store: store);
      addTearDown(c.dispose);
      await c.load();
      const draft = 'host-ffffffffffffffffffffffffffffffff';
      expect(await c.add(q('d', 'pm2 list', hostId: draft)), isFalse);
      expect(c.commands.any((e) => e.id == 'd'), isFalse);
      expect(c.error, '未保存：$unsavedHostScopeMessage');
      expect(await c.add(q('w', 'pm2 list', hostId: 'web')), isTrue);
      expect(c.error, isNull);
      expect(c.commandsInScope('web').single.id, 'w');
    });

    test('a failed read keeps the presets and says why; the next change reads again', () async {
      final store = FakeQuickCommandsStore()
        ..failList = AnyhowException('快捷命令格式无效或版本不受支持；未覆盖原数据');
      final c = fakeController(store: store);
      addTearDown(c.dispose);
      await c.load();
      expect(c.commands, quickCommandPresets);
      expect(c.loaded, isFalse);
      expect(c.error, '读取快捷命令失败；暂按预置命令显示。（快捷命令格式无效或版本不受支持；未覆盖原数据）');
      // Nothing is written while the list is unknown.
      expect(await c.add(q('x', 'uptime')), isFalse);
      expect(store.upserts, isEmpty);
      // The vault is readable again: the next change reads it first
      // (and the one-time start-up rules run then).
      store.failList = null;
      expect(await c.add(q('x', 'uptime')), isTrue);
      expect(c.loaded, isTrue);
      expect(c.error, isNull);
      expect(c.commands.map((e) => e.id), [
        for (final p in quickCommandPresets) p.id,
        'x',
      ]);
    });

    test('reorder carries one scope\'s list only; mixed or unknown ids write nothing', () async {
      final store = FakeQuickCommandsStore(hosts: savedHosts)
        ..seed([
          q('g1', 'a'),
          q('g2', 'b'),
          q('g3', 'c'),
          q('w1', 'd', hostId: 'web'),
          q('w2', 'e', hostId: 'web'),
        ]);
      final c = fakeController(store: store);
      addTearDown(c.dispose);
      await c.load();
      await c.move('g1', 1);
      expect(store.reorders.single, [
        'g2',
        'g1',
        'g3',
      ], reason: 'the global scope alone');
      await c.move('w2', -1);
      expect(store.reorders.last, ['w2', 'w1']);
      // Moving within a scope cannot cross into the next one.
      await c.move('g3', 1);
      expect(store.reorders.length, 2);
      expect(c.commands.map((e) => e.id), ['g2', 'g1', 'g3', 'w2', 'w1']);
      expect([
        for (final r in store.records) '${r.id}:${r.sortOrder}',
      ], containsAll(['g2:0', 'g1:1', 'g3:2', 'w2:0', 'w1:1']));
      // Mixed scopes, an unknown id or a repeat: refused here, nothing
      // written.
      expect(await c.reorder(['g2', 'w1']), isFalse);
      expect(await c.reorder(['g2', 'nope']), isFalse);
      expect(await c.reorder(['g2', 'g2']), isFalse);
      expect(store.reorders.length, 2);
      expect(c.error, isNull);
      expect(await c.reorder([]), isTrue);
      expect(store.reorders.length, 2);
    });

    test('a failed preference save is reported and keeps the value; a vault failure is not hidden by a later success', () async {
      final store = FakeQuickCommandsStore();
      final gateway = MemoryQuickCommandsGateway();
      final c = QuickCommandsController(store: store, gateway: gateway);
      addTearDown(c.dispose);
      await c.load();
      expect(c.error, isNull);
      gateway.failSave = true;
      await c.setEnabled(false);
      expect(c.prefs.value.enabled, isFalse);
      expect(c.error, '保存快捷命令显示设置失败；本次运行仍生效，重启后恢复原设置。');
      gateway.failSave = false;
      await c.setPosition(QuickCommandsPosition.above);
      expect(c.error, isNull);
      expect(gateway.stored!.prefs.enabled, isFalse);
      // With the vault unreadable, a successful preference write clears
      // nothing of it.
      store.failList = AnyhowException('快捷命令格式无效或版本不受支持；未覆盖原数据');
      final again = QuickCommandsController(store: store, gateway: gateway);
      addTearDown(again.dispose);
      await again.load();
      final readFailure = again.error;
      expect(readFailure, startsWith('读取快捷命令失败'));
      await again.setMode(QuickCommandsBarMode.collapsed);
      expect(again.error, readFailure);
      // An unreadable local file says so too, and gives the defaults.
      gateway.failLoad = true;
      final third = QuickCommandsController(store: store, gateway: gateway);
      addTearDown(third.dispose);
      await third.load();
      expect(third.prefs.value, const QuickCommandsPrefs());
      expect(
        third.error,
        startsWith('读取快捷命令失败'),
        reason: 'the vault outranks the local file',
      );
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

    test('file gateway: preferences round-trip; damaged or foreign documents read as absent', () async {
      final dir = await Directory.systemTemp.createTemp(
        'hspterm-quick-commands',
      );
      addTearDown(() => dir.delete(recursive: true));
      final gateway = FileQuickCommandsGateway(directory: () async => dir);
      expect(await gateway.load(), isNull, reason: 'nothing stored yet');
      await gateway.save(
        const QuickCommandsPrefs(
          mode: QuickCommandsBarMode.multi,
          collapsedGroups: {'查看', ''},
        ),
      );
      final loaded = await gateway.load();
      expect(loaded!.commands, isEmpty);
      expect(
        loaded.prefs,
        const QuickCommandsPrefs(collapsedGroups: {'查看', ''}),
      );
      expect(loaded.prefs.mode, QuickCommandsBarMode.multi);
      final written = jsonDecode(
        await File(
          '${dir.path}${Platform.pathSeparator}${FileQuickCommandsGateway.fileName}',
        ).readAsString(),
      ) as Map<String, dynamic>;
      expect(written.keys.toSet(), {
        'version',
        'prefs',
      }, reason: 'never commands');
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
      // An odd preference block keeps the document; what it cannot read
      // is skipped.
      final odd = parseQuickCommands(
        jsonEncode({
          'version': 1,
          'prefs': {'collapsedGroups': '查看'},
        }),
      )!;
      expect(odd.commands, isEmpty);
      expect(odd.prefs.collapsedGroups, isEmpty);
      expect(odd.prefs, const QuickCommandsPrefs());
    });

    test('export carries the commands only; import rejects other text', () {
      final text = encodeQuickCommandExport([
        q('a', 'ls -lah'),
        q('b', 'cd ..', hostId: 'web'),
      ]);
      final parsed = parseQuickCommandExport(text);
      expect(parsed.map((e) => e.id), ['a', 'b']);
      expect(parsed[1].hostId, 'web');
      expect(text, isNot(contains('prefs')));
      expect(parseQuickCommandExport('{"version":1,"commands":[]}'), isEmpty);
      expect(() => parseQuickCommandExport('ls -lah'), throwsFormatException);
    });
  });

  group('migration', () {
    late Directory dir;
    late File file;
    setUp(() async {
      dir = await Directory.systemTemp.createTemp('hspterm-quick-commands');
      file = File(
        '${dir.path}${Platform.pathSeparator}${FileQuickCommandsGateway.fileName}',
      );
    });
    tearDown(() => dir.delete(recursive: true));

    FileQuickCommandsGateway gateway() =>
        FileQuickCommandsGateway(directory: () async => dir);

    test('a pre-vault file with commands and an empty library: every entry imported with its id, group, scope and order; the file retired; the preferences kept', () async {
      const prefs = QuickCommandsPrefs(
        enabled: false,
        position: QuickCommandsPosition.above,
        mode: QuickCommandsBarMode.multi,
        collapsedGroups: {'查看'},
      );
      await file.writeAsString(
        legacyDocument([
          q('a', 'ls -lah', group: '查看'),
          q('w1', 'pm2 list', hostId: 'web'),
          q('c', 'uptime'),
          q('x1', 'df -h', hostId: 'api', sendEnter: false),
        ], prefs: prefs),
      );
      final original = await file.readAsString();
      final store = FakeQuickCommandsStore(hosts: {'web', 'api'});
      final c = QuickCommandsController(store: store, gateway: gateway());
      addTearDown(c.dispose);
      await c.load();
      expect(c.loaded, isTrue);
      expect(c.error, isNull);
      expect(c.migrated, 4);
      expect(c.legacyRetired, isTrue);
      // Each entry keeps what it had and takes the next position of
      // its scope, in the stored order: the global ones first, then
      // the hosts by id.
      expect(c.commands.map((e) => e.id), ['a', 'c', 'x1', 'w1']);
      expect(c.commands.first, q('a', 'ls -lah', group: '查看'));
      expect(c.commands[2].hostId, 'api');
      expect(c.commands[2].sendEnter, isFalse);
      expect(c.commands[3].hostId, 'web');
      expect(
        [for (final r in store.upserts) '${r.id}@${r.sortOrder}'],
        ['a@0', 'w1@0', 'c@1', 'x1@0'],
      );
      // The preferences came along; nothing was seeded.
      expect(c.prefs.value.enabled, isFalse);
      expect(c.prefs.value.position, QuickCommandsPosition.above);
      expect(c.isGroupCollapsed('查看'), isTrue);
      expect(store.upserts.length, 4);
      // The file is retired under the fallback name with its original
      // content; a fresh one carries the preferences alone.
      final retired = File('${file.path}.migrated');
      expect(await retired.readAsString(), original);
      expect(
        FileQuickCommandsGateway.migratedFileName,
        'quick-commands.json.migrated',
      );
      expect(file.existsSync(), isTrue);
      final fresh = parseQuickCommands(await file.readAsString())!;
      expect(fresh.commands, isEmpty);
      expect(fresh.prefs, prefs);
    });

    test('the next start imports nothing: the library is not empty and the file is retired', () async {
      await file.writeAsString(legacyDocument([q('a', 'uptime')]));
      final store = FakeQuickCommandsStore();
      final first = QuickCommandsController(store: store, gateway: gateway());
      await first.load();
      expect(store.upserts.length, 1);
      first.dispose();
      final second = QuickCommandsController(store: store, gateway: gateway());
      addTearDown(second.dispose);
      await second.load();
      expect(second.migrated, 0);
      expect(store.upserts.length, 1);
      expect(store.lists, 2);
      expect(second.commands.map((e) => e.id), ['a']);
      expect(second.error, isNull);
      expect(File('${file.path}.migrated').existsSync(), isTrue);
    });

    test('a library that already has commands is left alone: nothing imported, the file untouched, its preferences still read', () async {
      await file.writeAsString(
        legacyDocument([
          q('a', 'uptime'),
        ], prefs: const QuickCommandsPrefs(enabled: false)),
      );
      final before = await file.readAsString();
      final store = FakeQuickCommandsStore()..seed([q('mine', 'df -h')]);
      final c = QuickCommandsController(store: store, gateway: gateway());
      addTearDown(c.dispose);
      await c.load();
      expect(c.commands.map((e) => e.id), ['mine']);
      expect(store.upserts, isEmpty);
      expect(c.migrated, 0);
      expect(c.legacyRetired, isFalse);
      expect(c.error, isNull);
      expect(await file.readAsString(), before);
      expect(File('${file.path}.migrated').existsSync(), isFalse);
      expect(c.prefs.value.enabled, isFalse);
      // A preference change rewrites the file but keeps the commands
      // it held: the fallback copy survives it.
      await c.setEnabled(true);
      final rewritten = parseQuickCommands(await file.readAsString())!;
      expect(rewritten.prefs.enabled, isTrue);
      expect(rewritten.commands.map((e) => e.id), ['a']);
    });

    test('a refused entry is reported and the file stays as it was; the others are in, and nothing is imported twice', () async {
      await file.writeAsString(
        legacyDocument([
          q('a', 'uptime'),
          q(
            'gone',
            'pm2 list',
            hostId: 'host-ffffffffffffffffffffffffffffffff',
          ),
          q('c', 'df -h'),
        ]),
      );
      final before = await file.readAsString();
      // No saved hosts: the scoped entry is refused the way the vault
      // refuses it.
      final store = FakeQuickCommandsStore();
      final c = QuickCommandsController(store: store, gateway: gateway());
      addTearDown(c.dispose);
      await c.load();
      expect(c.loaded, isTrue);
      expect(c.commands.map((e) => e.id), ['a', 'c']);
      expect(c.migrated, 0);
      expect(c.legacyRetired, isFalse);
      expect(
        c.error,
        '导入本地快捷命令失败 1 条（共 3 条）；已导入 2 条，'
        '原文件保留：quick-commands.json。',
      );
      expect(await file.readAsString(), before);
      expect(File('${file.path}.migrated').existsSync(), isFalse);
      // The next start does not import again (the library is not
      // empty) and does not fail either.
      final again = QuickCommandsController(store: store, gateway: gateway());
      addTearDown(again.dispose);
      await again.load();
      expect(store.upserts.length, 3);
      expect(again.error, isNull);
      expect(again.commands.map((e) => e.id), ['a', 'c']);
    });

    test('when the file cannot be retired after the import, the commands are in and the file stays for a later start', () async {
      final store = FakeQuickCommandsStore();
      final gateway = MemoryQuickCommandsGateway()
        ..stored = QuickCommandsData(commands: [q('a', 'uptime')])
        ..failRetire = true;
      final c = QuickCommandsController(store: store, gateway: gateway);
      addTearDown(c.dispose);
      await c.load();
      expect(c.commands.map((e) => e.id), ['a']);
      expect(c.migrated, 1);
      expect(c.legacyRetired, isFalse);
      expect(c.error, isNull, reason: 'logged, not shown: nothing is lost');
      expect(gateway.retired, isFalse);
      expect(gateway.stored!.commands.map((e) => e.id), [
        'a',
      ], reason: 'still the fallback copy');
      // The next start: the library is not empty, so the file is left
      // alone and nothing is imported twice.
      final again = QuickCommandsController(store: store, gateway: gateway);
      addTearDown(again.dispose);
      await again.load();
      expect(store.upserts.length, 1);
      expect(again.migrated, 0);
      expect(again.commands.map((e) => e.id), ['a']);
    });

    test('a device whose pre-vault file holds no commands does not seed, and its preferences still apply', () async {
      await file.writeAsString(
        legacyDocument([], prefs: const QuickCommandsPrefs(enabled: false)),
      );
      final store = FakeQuickCommandsStore();
      final c = QuickCommandsController(store: store, gateway: gateway());
      addTearDown(c.dispose);
      await c.load();
      expect(c.commands, isEmpty);
      expect(store.upserts, isEmpty);
      expect(c.prefs.value.enabled, isFalse);
      expect(c.error, isNull);
    });
  });

  group('bridge', () {
    late _Bridge bridge;
    setUp(() {
      bridge = _Bridge();
      RustLib.initMock(api: bridge);
    });
    tearDown(() => RustLib.dispose());

    test('the production store maps list, upsert, delete and reorder onto the bridge', () async {
      const store = RustQuickCommandsStore();
      bridge.stored.add(q('a', ' uptime ').toRecord(sortOrder: 0));
      expect(await store.list(), bridge.stored);
      expect(bridge.lists, 1);
      final record = q('b', ' df -h ', group: '查看').toRecord(sortOrder: 1);
      final stored = await store.upsert(record);
      expect(bridge.upserts, [record]);
      expect(stored.name, 'df -h', reason: 'the vault trims the name');
      expect(stored.updatedAt, 1);
      await store.delete('a');
      expect(bridge.deletes, ['a']);
      await store.reorder(['b']);
      expect(bridge.reorders, [
        ['b'],
      ]);
      expect(bridge.stored.single.id, 'b');
    });

    test(
      'a controller over the bridge reads the vault and writes through it',
      () async {
        bridge.stored.add(q('a', 'uptime').toRecord(sortOrder: 0));
        final c = QuickCommandsController(
          store: const RustQuickCommandsStore(),
          gateway: MemoryQuickCommandsGateway(),
        );
        addTearDown(c.dispose);
        await c.load();
        expect(c.commands.map((e) => e.id), ['a']);
        expect(await c.add(q('b', 'df -h')), isTrue);
        expect(bridge.upserts.single.sortOrder, 1);
        expect(c.commands.map((e) => e.id), ['a', 'b']);
        await c.move('b', -1);
        expect(bridge.reorders.single, ['b', 'a']);
        expect(c.commands.map((e) => e.id), ['b', 'a']);
        expect(await c.remove('a'), isTrue);
        expect(bridge.deletes, ['a']);
        expect(c.commands.map((e) => e.id), ['b']);
        expect(c.error, isNull);
      },
    );
  });

  group('area', () {
    late QuickCommandsController c;
    setUp(() async {
      c = fakeController();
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
    late FakeQuickCommandsStore store;
    const hosts = [('web', '生产 · Web'), ('api', '生产 · API')];

    setUp(() async {
      store = FakeQuickCommandsStore(hosts: savedHosts);
      c = QuickCommandsController(
        store: store,
        gateway: MemoryQuickCommandsGateway(),
      );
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
      'add: label, command, group, scope and Enter flag reach the list and the vault',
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
        final added = c.commandsInScope('web').single;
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
        expect(store.upserts.last.id, added.id);
        expect(store.upserts.last.sortOrder, 0, reason: 'end of its scope');
        expect(store.upserts.last.updatedAt, 0);
      },
    );

    testWidgets(
      'a scope that is not a formally saved host: said under the scope, refused on 保存, nothing written',
      (tester) async {
        // An entry scoped to a host deleted since (the vault keeps it
        // readable): editing it cannot be saved as scoped.
        const gone = 'host-eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee';
        // A library that already holds the orphaned entry (the host was
        // deleted after it was saved): read before the area shows.
        final orphanStore = FakeQuickCommandsStore(hosts: savedHosts)
          ..seed([q('orphan', 'pm2 list', hostId: gone)]);
        c.dispose();
        c = fakeController(store: orphanStore);
        await c.load();
        await mount(tester);
        await _scrollRowIntoView(tester, _key('quick-command-edit-orphan'));
        await tester.tap(_key('quick-command-edit-orphan'));
        await tester.pumpAndSettle();
        expect(find.text(unsavedHostScopeMessage), findsOneWidget);
        await tester.enterText(_key('quick-command-field-command'), 'pm2 ls');
        // The hint under the scope made the form taller than its pane:
        // bring 保存 into view.
        await tester.ensureVisible(_key('quick-command-save'));
        await tester.pumpAndSettle();
        await tester.tap(_key('quick-command-save'));
        await tester.pumpAndSettle();
        expect(find.text(unsavedHostScopeMessage), findsNWidgets(2));
        expect(_key('quick-command-error'), findsOneWidget);
        expect(orphanStore.upserts.where((r) => r.id == 'orphan'), isEmpty);
        expect(c.commandsInScope(gone).single.command, 'pm2 list');
        // The way out: global.
        await tester.tap(find.byType(DropdownButtonFormField<String?>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('全局 · 所有主机').last);
        await tester.pumpAndSettle();
        await tester.ensureVisible(_key('quick-command-save'));
        await tester.pumpAndSettle();
        await tester.tap(_key('quick-command-save'));
        await tester.pumpAndSettle();
        expect(c.commandsInScope(null).map((e) => e.id), contains('orphan'));
        expect(c.commandsInScope(gone), isEmpty);
        // The library held the orphan alone (nothing seeded into a library
        // that has entries), so the global scope was empty.
        expect(
          orphanStore.upserts.last.sortOrder,
          0,
          reason: 'a changed scope lands at its end',
        );
        expect(find.textContaining('已保存：'), findsOneWidget);
      },
    );

    testWidgets(
      'a refused save is the controller\'s line under the list; the draft stays',
      (tester) async {
        await mount(tester);
        await tester.tap(_key('quick-command-add-new'));
        await tester.pumpAndSettle();
        await tester.enterText(_key('quick-command-field-command'), 'uptime');
        store.failUpsert = AnyhowException('快捷命令超过安全容量；未修改原数据');
        await tester.tap(_key('quick-command-save'));
        await tester.pumpAndSettle();
        expect(find.text('保存快捷命令失败；未写入。（快捷命令超过安全容量；未修改原数据）'), findsOneWidget);
        expect(find.textContaining('已保存：'), findsNothing);
        // The draft is still open with its text.
        expect(
          tester
              .widget<TextField>(_key('quick-command-field-command'))
              .controller!
              .text,
          'uptime',
        );
        expect(c.commands.length, quickCommandPresets.length);
        store.failUpsert = null;
        await tester.tap(_key('quick-command-save'));
        await tester.pumpAndSettle();
        expect(find.textContaining('已保存：uptime'), findsOneWidget);
        expect(c.commands.length, quickCommandPresets.length + 1);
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
      expect(store.records.last.groupName, '服务');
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
      expect(store.records.any((r) => r.id == 'preset-df'), isFalse);
      expect(store.deletes, ['preset-df']);
      expect(find.textContaining('已删除：'), findsOneWidget);
    });

    testWidgets(
      'reorder moves an entry within its scope and the vault stores that scope\'s order',
      (tester) async {
        await c.add(q('w1', 'pm2 list', hostId: 'web'));
        await c.add(q('w2', 'pm2 restart all', hostId: 'web'));
        await mount(tester);
        final before = c.commands.map((e) => e.id).toList();
        await tester.tap(_key('quick-command-down-preset-ls'));
        await tester.pumpAndSettle();
        final after = c.commands.map((e) => e.id).toList();
        expect(after[1], 'preset-ls');
        expect(after[0], before[1]);
        // Only the global scope's list went to the vault, in its new
        // order; the host scope kept its positions.
        expect(store.reorders.single, [
          for (final e in c.commandsInScope(null)) e.id,
        ]);
        expect(store.reorders.single, isNot(contains('w1')));
        expect([
          for (final r in store.records) '${r.id}:${r.sortOrder}',
        ], containsAll(['preset-df:0', 'preset-ls:1', 'w1:0', 'w2:1']));
        // The first entry cannot move up, and the last global one cannot
        // move down past the host scope that follows it in the list.
        expect(
          tester.widget<Tool>(_key('quick-command-up-${after.first}')).action,
          isNull,
        );
        await _scrollRowIntoView(
          tester,
          _key('quick-command-down-preset-clear'),
        );
        expect(
          tester.widget<Tool>(_key('quick-command-down-preset-clear')).action,
          isNull,
        );
        expect(store.reorders.length, 1);
        expect(c.commands.map((e) => e.id).toList(), after);
        // Filtered to a host: the arrows reorder that host's list alone.
        await tester.tap(find.byType(DropdownButtonFormField<String>));
        await tester.pumpAndSettle();
        await tester.tap(find.text('生产 · Web').last);
        await tester.pumpAndSettle();
        await tester.tap(_key('quick-command-down-w1'));
        await tester.pumpAndSettle();
        expect(store.reorders.last, ['w2', 'w1']);
        expect(c.commandsInScope('web').map((e) => e.id), ['w2', 'w1']);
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
        expect(c.commandsInScope('web').single.command, 'nginx -t');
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
        expect(store.ids, quickCommandPresets.map((e) => e.id));
        expect(store.deletes, ['mine']);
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
        expect(store.upserts.last.id, 'imported');
        expect(store.upserts.last.sortOrder, quickCommandPresets.length);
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
      final gateway = MemoryQuickCommandsGateway();
      final c = QuickCommandsController(
        store: FakeQuickCommandsStore(),
        gateway: gateway,
      );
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
          store: FakeQuickCommandsStore(),
          gateway: MemoryQuickCommandsGateway()..failSave = true,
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
        expect(find.textContaining('保存快捷命令显示设置失败'), findsOneWidget);
      },
    );

    testWidgets(
      'a refused import of the pre-vault file is shown under the switch',
      (tester) async {
        final store = FakeQuickCommandsStore();
        final c = QuickCommandsController(
          store: store,
          gateway: MemoryQuickCommandsGateway()
            ..stored = QuickCommandsData(
              commands: [
                q('a', 'uptime'),
                q(
                  'gone',
                  'ls',
                  hostId: 'host-eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee',
                ),
              ],
            ),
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
        expect(find.textContaining('导入本地快捷命令失败 1 条'), findsOneWidget);
        expect(
          find.textContaining('原文件保留：quick-commands.json'),
          findsOneWidget,
        );
        expect(c.commands.map((e) => e.id), ['a']);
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
      'a click sends text then Enter to the focused terminal; never a local shell; '
      'a pre-vault file is imported on the start that reads the vault',
      (tester) async {
        final backend = FakeBackend();
        final model = _QuickCommandsModel(backend);
        const mine = 'host-00000000000000000000000000000001';
        // The device's pre-vault file, and an empty library: the start
        // imports it (scoped entries included) before the area shows.
        final gateway = MemoryQuickCommandsGateway()
          ..stored = QuickCommandsData(
            commands: [
              q('lines', 'echo a\necho b'),
              q('noenter', 'tail -f ', sendEnter: false),
              q('scoped', 'pm2 list', hostId: mine),
              q('other', 'uptime', hostId: 'someone-else'),
            ],
          );
        final store = FakeQuickCommandsStore(hosts: {mine, 'someone-else'});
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
          WorkbenchApp(
            model: model,
            quickCommandsGateway: gateway,
            quickCommandsStore: store,
          ),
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
          expect(gateway.retired, isTrue, reason: 'the file was imported');
          expect(gateway.stored!.commands, isEmpty);
          expect(store.ids, ['lines', 'noenter', 'scoped', 'other']);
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
