import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;
import 'package:hspterm/src/rust/api.dart' show QuickCommandRecord;
import 'package:hspterm/workbench/quick_commands.dart';

/// The vault's four calls, in memory, with the Rust repository's rules:
/// display order, positions within a scope, replace-by-id, and a
/// host-scoped entry needing a formally saved host ([hosts]).
class FakeQuickCommandsStore implements QuickCommandsStore {
  FakeQuickCommandsStore({this.hosts = const {}});

  /// The formally saved host ids. A scoped entry for any other host is
  /// refused with the vault's own sentence.
  final Set<String> hosts;

  /// The stored entries in document order (what [list] sorts).
  final records = <QuickCommandRecord>[];

  int lists = 0;
  final upserts = <QuickCommandRecord>[];
  final deletes = <String>[];
  final reorders = <List<String>>[];

  /// Thrown by the matching call while set.
  Object? failList, failUpsert, failDelete, failReorder;

  /// Entries whose upsert is refused, whatever their scope.
  final refusedIds = <String>{};

  var _clock = 0;

  /// Puts entries into the vault as if saved before this run: no
  /// validation, each at the end of its scope.
  void seed(List<QuickCommand> commands) {
    for (final command in commands) {
      var last = -1;
      for (final record in records) {
        if (record.hostId == command.hostId && record.sortOrder > last) {
          last = record.sortOrder;
        }
      }
      records.add(command.toRecord(sortOrder: last + 1));
    }
  }

  /// The stored ids in display order.
  List<String> get ids => [
    for (final record in [
      ...records,
    ]..sort(QuickCommandsController.displayOrder))
      record.id,
  ];

  @override
  Future<List<QuickCommandRecord>> list() async {
    lists++;
    if (failList != null) throw failList!;
    return [...records]..sort(QuickCommandsController.displayOrder);
  }

  @override
  Future<QuickCommandRecord> upsert(QuickCommandRecord record) async {
    upserts.add(record);
    if (failUpsert != null) throw failUpsert!;
    final unsavedHost = record.hostId != null && !hosts.contains(record.hostId);
    if (unsavedHost || refusedIds.contains(record.id)) {
      throw AnyhowException('快捷命令无效或所属主机不存在；未保存');
    }
    // The vault trims the name and sets `updatedAt`.
    final stored = QuickCommandRecord(
      id: record.id,
      name: record.name.trim(),
      command: record.command,
      groupName: record.groupName,
      hostId: record.hostId,
      sendEnter: record.sendEnter,
      sortOrder: record.sortOrder,
      updatedAt: ++_clock,
    );
    final index = records.indexWhere((r) => r.id == record.id);
    index < 0 ? records.add(stored) : records[index] = stored;
    return stored;
  }

  @override
  Future<void> delete(String id) async {
    deletes.add(id);
    if (failDelete != null) throw failDelete!;
    final index = records.indexWhere((r) => r.id == id);
    if (index < 0) throw AnyhowException('快捷命令已不存在，请刷新列表');
    records.removeAt(index);
  }

  @override
  Future<void> reorder(List<String> ids) async {
    reorders.add(List.of(ids));
    if (failReorder != null) throw failReorder!;
    for (var i = 0; i < ids.length; i++) {
      final index = records.indexWhere((r) => r.id == ids[i]);
      if (index < 0) throw AnyhowException('快捷命令已不存在，请刷新列表');
      final record = records[index];
      records[index] = QuickCommandRecord(
        id: record.id,
        name: record.name,
        command: record.command,
        groupName: record.groupName,
        hostId: record.hostId,
        sendEnter: record.sendEnter,
        sortOrder: i,
        updatedAt: ++_clock,
      );
    }
  }
}

/// The device-local file, in memory: the preferences, plus the commands
/// of a pre-vault file until it is retired. [stored] null means the
/// device has no file yet.
class MemoryQuickCommandsGateway implements QuickCommandsGateway {
  MemoryQuickCommandsGateway({this.stored});

  QuickCommandsData? stored;
  final saves = <QuickCommandsPrefs>[];
  int loads = 0;
  bool failLoad = false, failSave = false, failRetire = false;
  bool _retired = false;
  List<QuickCommand> _legacy = const [];

  /// The file was renamed to `.migrated` by [markMigrated].
  bool get retired => _retired;

  @override
  Future<QuickCommandsData?> load() async {
    loads++;
    if (failLoad) throw StateError('locked');
    _legacy = stored?.commands ?? const [];
    return stored;
  }

  @override
  Future<void> save(QuickCommandsPrefs prefs) async {
    saves.add(prefs);
    if (failSave) throw StateError('disk full');
    // A pre-vault file keeps its commands until retired.
    stored = QuickCommandsData(commands: _legacy, prefs: prefs);
  }

  @override
  Future<void> markMigrated() async {
    if (failRetire) throw StateError('locked');
    if (stored == null) throw StateError('no file');
    _retired = true;
    _legacy = const [];
    stored = null;
  }
}

/// A stored entry as the tests write them.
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

/// Hosts the fake vault knows as formally saved.
const savedHosts = {'web', 'api', 'host-00000000000000000000000000000001'};

/// A controller over fresh fakes (an empty library, no local file) whose
/// vault knows [savedHosts].
QuickCommandsController fakeController({
  FakeQuickCommandsStore? store,
  MemoryQuickCommandsGateway? gateway,
}) => QuickCommandsController(
  store: store ?? FakeQuickCommandsStore(hosts: savedHosts),
  gateway: gateway ?? MemoryQuickCommandsGateway(),
);
