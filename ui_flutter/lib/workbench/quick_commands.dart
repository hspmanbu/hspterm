import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;
import 'package:path_provider/path_provider.dart';

import '../app_notice.dart' show appMessage;
import '../run_log.dart';
import '../src/rust/api.dart' as rust;

/// One entry of the quick-command area: a button that sends [command] to
/// the focused remote terminal. Nothing runs locally — the text travels
/// the same input path as typed text (and Enter) and nothing else.
/// [hostId] null means the command shows for every host; otherwise it
/// shows only while that host's terminal is focused.
class QuickCommand {
  const QuickCommand({
    required this.id,
    required this.label,
    required this.command,
    this.group = '',
    this.hostId,
    this.sendEnter = true,
  });

  final String id;

  /// Button text; the full command is in the tooltip.
  final String label;

  /// The text to send; `{host}` (address), `{name}` (saved label), `{user}`,
  /// `{port}`, `{address}` and `{path}` are replaced before sending (see
  /// [expandQuickCommand]).
  final String command;

  /// Free-form tag; commands of one tag sit together under its name.
  final String group;
  final String? hostId;

  /// Whether Enter follows the text (a command that needs an argument is
  /// stored without it, so the user types the rest).
  final bool sendEnter;

  QuickCommand copyWith({
    String? label,
    String? command,
    String? group,
    String? hostId,
    bool clearHost = false,
    bool? sendEnter,
  }) => QuickCommand(
    id: id,
    label: label ?? this.label,
    command: command ?? this.command,
    group: group ?? this.group,
    hostId: clearHost ? null : (hostId ?? this.hostId),
    sendEnter: sendEnter ?? this.sendEnter,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'label': label,
    'command': command,
    'group': group,
    'hostId': hostId,
    'sendEnter': sendEnter,
  };

  /// This entry as the vault keeps it. [sortOrder] is the display position
  /// within the entry's scope (the global one, or its host's); the vault
  /// sets `updatedAt` itself.
  rust.QuickCommandRecord toRecord({required int sortOrder}) =>
      rust.QuickCommandRecord(
        id: id,
        name: label,
        command: command,
        groupName: group,
        hostId: hostId,
        sendEnter: sendEnter,
        sortOrder: sortOrder,
        updatedAt: 0,
      );

  /// The entry as the UI reads a stored record (the vault trims the name).
  static QuickCommand fromRecord(rust.QuickCommandRecord record) =>
      QuickCommand(
        id: record.id,
        label: record.name,
        command: record.command,
        group: record.groupName,
        hostId: record.hostId,
        sendEnter: record.sendEnter,
      );

  static QuickCommand? fromJson(Object? value) {
    if (value is! Map<String, dynamic>) return null;
    final id = value['id'], label = value['label'], command = value['command'];
    if (id is! String ||
        label is! String ||
        command is! String ||
        label.trim().isEmpty ||
        command.trim().isEmpty) {
      return null;
    }
    final group = value['group'], hostId = value['hostId'];
    final sendEnter = value['sendEnter'];
    if (group != null && group is! String) return null;
    if (hostId != null && hostId is! String) return null;
    if (sendEnter != null && sendEnter is! bool) return null;
    return QuickCommand(
      id: id,
      label: label,
      command: command,
      group: group ?? '',
      hostId: hostId,
      sendEnter: sendEnter ?? true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is QuickCommand &&
      other.id == id &&
      other.label == label &&
      other.command == command &&
      other.group == group &&
      other.hostId == hostId &&
      other.sendEnter == sendEnter;

  @override
  int get hashCode => Object.hash(id, label, command, group, hostId, sendEnter);
}

/// Where the area sits in the terminal column.
enum QuickCommandsPosition {
  /// Under the terminal (the documented default).
  below,

  /// Between the tab strip and the terminal.
  above,
}

/// How much of the area is on screen.
enum QuickCommandsBarMode {
  /// Only the title row; the buttons stay hidden until expanded.
  collapsed,

  /// Earlier builds: one scrollable row of buttons. No longer offered;
  /// a stored document that names it reads as [multi] (see
  /// [QuickCommandsPrefs.normalized]).
  single,

  /// The buttons by group, each group a segment that wraps over as many
  /// rows as needed (bounded; scrolls beyond the cap). The default.
  multi,
}

/// Device-local preferences of the area; never synced, never in backups.
class QuickCommandsPrefs {
  const QuickCommandsPrefs({
    this.enabled = true,
    this.position = QuickCommandsPosition.below,
    this.mode = QuickCommandsBarMode.multi,
    this.collapsedGroups = const {},
  });

  final bool enabled;
  final QuickCommandsPosition position;
  final QuickCommandsBarMode mode;

  /// The groups folded down to their name row in the command area, by
  /// stored group name (the commands without a group: the empty string).
  final Set<String> collapsedGroups;

  /// The preferences as this build shows them: a device that still has
  /// the one-row layout gets the wrapped one.
  QuickCommandsPrefs get normalized => mode == QuickCommandsBarMode.single
      ? copyWith(mode: QuickCommandsBarMode.multi)
      : this;

  QuickCommandsPrefs copyWith({
    bool? enabled,
    QuickCommandsPosition? position,
    QuickCommandsBarMode? mode,
    Set<String>? collapsedGroups,
  }) => QuickCommandsPrefs(
    enabled: enabled ?? this.enabled,
    position: position ?? this.position,
    mode: mode ?? this.mode,
    collapsedGroups: collapsedGroups ?? this.collapsedGroups,
  );

  @override
  bool operator ==(Object other) =>
      other is QuickCommandsPrefs &&
      other.enabled == enabled &&
      other.position == position &&
      other.mode == mode &&
      other.collapsedGroups.length == collapsedGroups.length &&
      other.collapsedGroups.containsAll(collapsedGroups);

  @override
  int get hashCode =>
      Object.hash(enabled, position, mode, collapsedGroups.length);

  Map<String, Object?> toJson() => {
    'enabled': enabled,
    'position': position.name,
    'mode': mode.name,
    'collapsedGroups': (collapsedGroups.toList()..sort()),
  };

  static QuickCommandsPrefs? fromJson(Object? value) {
    if (value is! Map<String, dynamic>) return null;
    final enabled = value['enabled'];
    if (enabled != null && enabled is! bool) return null;
    final position = _enumByName(
      QuickCommandsPosition.values,
      value['position'],
      QuickCommandsPosition.below,
    );
    final mode = _enumByName(
      QuickCommandsBarMode.values,
      value['mode'],
      QuickCommandsBarMode.multi,
    );
    if (position == null || mode == null) return null;
    // Entries that are not strings are skipped (a stale group name is
    // harmless: nothing matches it, nothing shows folded).
    final stored = value['collapsedGroups'];
    final collapsedGroups = <String>{
      if (stored is List)
        for (final name in stored)
          if (name is String) name,
    };
    return QuickCommandsPrefs(
      enabled: enabled ?? true,
      position: position,
      mode: mode,
      collapsedGroups: collapsedGroups,
    ).normalized;
  }

  /// The value named [name]; [fallback] when the key is absent (the
  /// documented default, which is not the enum's first value for the
  /// layout), null for anything else.
  static T? _enumByName<T extends Enum>(
    List<T> values,
    Object? name,
    T fallback,
  ) {
    if (name == null) return fallback;
    if (name is! String) return null;
    for (final value in values) {
      if (value.name == name) return value;
    }
    return null;
  }
}

/// A stored document: the preferences, plus the commands of a document
/// that still carries them — a pre-vault device file (waiting to be
/// imported) or an export (which carries no preferences).
class QuickCommandsData {
  const QuickCommandsData({
    this.commands = const [],
    this.prefs = const QuickCommandsPrefs(),
  });
  final List<QuickCommand> commands;
  final QuickCommandsPrefs prefs;
}

/// The commands a fresh installation starts with: common inspection,
/// service and navigation one-liners. Entries that need an argument
/// (`tail -f`, `systemctl status`) send no Enter, so the user completes
/// the line.
const quickCommandPresets = <QuickCommand>[
  QuickCommand(
    id: 'preset-ls',
    label: 'ls -lah',
    command: 'ls -lah',
    group: '查看',
  ),
  QuickCommand(id: 'preset-df', label: 'df -h', command: 'df -h', group: '查看'),
  QuickCommand(
    id: 'preset-free',
    label: 'free -h',
    command: 'free -h',
    group: '查看',
  ),
  QuickCommand(
    id: 'preset-ps',
    label: 'ps aux',
    command: 'ps aux',
    group: '查看',
  ),
  QuickCommand(
    id: 'preset-tail',
    label: 'tail -f …',
    command: 'tail -f ',
    group: '查看',
    sendEnter: false,
  ),
  QuickCommand(
    id: 'preset-systemctl',
    label: 'systemctl status …',
    command: 'systemctl status ',
    group: '服务',
    sendEnter: false,
  ),
  QuickCommand(
    id: 'preset-docker-ps',
    label: 'docker ps',
    command: 'docker ps',
    group: '服务',
  ),
  QuickCommand(
    id: 'preset-docker-logs',
    label: 'docker logs -f …',
    command: 'docker logs -f ',
    group: '服务',
    sendEnter: false,
  ),
  QuickCommand(id: 'preset-cd', label: 'cd ..', command: 'cd ..', group: '导航'),
  QuickCommand(
    id: 'preset-clear',
    label: 'clear',
    command: 'clear',
    group: '导航',
  ),
];

/// Replaces every `{name}` placeholder that [variables] knows. Unknown
/// placeholders stay as typed, so a literal brace in a command survives.
String expandQuickCommand(String command, Map<String, String> variables) {
  var result = command;
  for (final entry in variables.entries) {
    result = result.replaceAll('{${entry.key}}', entry.value);
  }
  return result;
}

/// Why a command scoped to a host that is not formally saved is refused,
/// and the way out: shown before anything is written, and again when the
/// vault says so.
const unsavedHostScopeMessage = '主机作用域的命令要求该主机已正式保存。请先保存该连接，或改用「全局 · 所有主机」。';

/// What the user reads when the vault refuses a quick-command read or
/// write. [fallback] names the operation; the vault's own wording (a
/// fixed public sentence, never a payload) is appended so the cause is
/// visible. An entry scoped to a host that is not formally saved gets
/// [unsavedHostScopeMessage] instead.
String describeQuickCommandFailure(Object error, String fallback) {
  final reason = error is AnyhowException ? appMessage(error) : '';
  if (reason.contains('所属主机不存在')) return '未保存：$unsavedHostScopeMessage';
  return reason.isEmpty ? fallback : '$fallback（$reason）';
}

/// What the user reads when a quick command cannot be sent because no
/// connected terminal is focused (both shells).
const noConnectedTerminalMessage = '当前没有已连接的终端，快捷命令未发送。';

/// The outcome of checking a new or edited entry before anything is written
/// — the rule the desktop management dialog and the touch shell's form
/// share. Either the sentence that refuses the draft, or the entry to
/// store: the command with its line endings normalized, and a blank name
/// replaced by the command's first line (cut to 28 characters).
class QuickCommandDraft {
  const QuickCommandDraft.refused(this.error) : command = null;
  const QuickCommandDraft.accepted(this.command) : error = null;

  /// Why the draft is refused; null when it may be written.
  final String? error;

  /// The entry to store (under the draft's id); null when refused.
  final QuickCommand? command;
}

/// Checks a draft and derives the entry to store. [savedHostIds] are the
/// formally saved hosts, the only ones a command may be scoped to.
QuickCommandDraft checkQuickCommandDraft({
  required String id,
  required String name,
  required String command,
  required String group,
  required String? hostId,
  required bool sendEnter,
  required Iterable<String> savedHostIds,
}) {
  final text = command.replaceAll('\r\n', '\n');
  if (text.trim().isEmpty) {
    return const QuickCommandDraft.refused('命令不能为空。');
  }
  // A scope is a formally saved host (the vault checks it too): an unsaved
  // new connection, or a host deleted since, is refused here with the way
  // out, before anything is written.
  if (hostId != null && !savedHostIds.contains(hostId)) {
    return const QuickCommandDraft.refused(unsavedHostScopeMessage);
  }
  // A blank label shows the command's first line instead.
  final firstLine = text.split('\n').first.trim();
  final label = name.trim().isEmpty
      ? (firstLine.length > 28 ? '${firstLine.substring(0, 28)}…' : firstLine)
      : name.trim();
  return QuickCommandDraft.accepted(
    QuickCommand(
      id: id,
      label: label,
      command: text,
      group: group,
      hostId: hostId,
      sendEnter: sendEnter,
    ),
  );
}

/// The commands as the vault keeps them: every change is a vault write,
/// nothing is cached on the device. The production implementation is the
/// Rust bridge ([RustQuickCommandsStore]); tests substitute an in-memory
/// one.
abstract interface class QuickCommandsStore {
  /// Every entry in display order: global ones first by `sortOrder`, then
  /// by host, each host's by `sortOrder`.
  Future<List<rust.QuickCommandRecord>> list();

  /// Inserts a new entry or replaces the one with the same id. A
  /// host-scoped entry needs a formally saved host, otherwise the vault
  /// refuses. Returns the stored entry, with `updatedAt` set.
  Future<rust.QuickCommandRecord> upsert(rust.QuickCommandRecord record);

  /// Removes the entry; the vault refuses when it no longer exists.
  Future<void> delete(String id);

  /// Stores a new display order within one scope: the Nth id gets
  /// `sortOrder = N`. Every id must name an existing entry exactly once;
  /// entries not listed keep their position, so one scope's visible list
  /// may be passed alone.
  Future<void> reorder(List<String> ids);
}

/// The vault through the Rust bridge.
class RustQuickCommandsStore implements QuickCommandsStore {
  const RustQuickCommandsStore();

  @override
  Future<List<rust.QuickCommandRecord>> list() => rust.listQuickCommands();

  @override
  Future<rust.QuickCommandRecord> upsert(rust.QuickCommandRecord record) =>
      rust.upsertQuickCommand(record: record);

  @override
  Future<void> delete(String id) => rust.deleteQuickCommand(id: id);

  @override
  Future<void> reorder(List<String> ids) => rust.reorderQuickCommands(ids: ids);
}

/// The device-local file beside the vault: the display preferences, and
/// — until the one-time import — the commands a build before the vault
/// kept there. Plain on purpose: command text only, never credentials,
/// nothing synced or backed up.
abstract interface class QuickCommandsGateway {
  /// Null when the device has no file yet. A document with commands is a
  /// pre-vault file that has not been imported.
  Future<QuickCommandsData?> load();

  /// Writes the preferences. Never commands: they live in the vault. A
  /// pre-vault file keeps the commands it held until [markMigrated], so
  /// the fallback copy survives a preference change.
  Future<void> save(QuickCommandsPrefs prefs);

  /// The pre-vault commands are in the vault: the file becomes
  /// `quick-commands.json.migrated` (kept, never deleted). The next
  /// [save] starts a fresh file with the preferences only.
  Future<void> markMigrated();
}

/// The preferences in a small JSON file beside the vault, replaced
/// atomically. A damaged file reads as absent (default preferences); a
/// file from a build that stored the commands there keeps them until
/// they are imported, then is renamed as the fallback copy.
class FileQuickCommandsGateway implements QuickCommandsGateway {
  FileQuickCommandsGateway({this.directory});

  /// The directory holding the file; defaults to the app's support
  /// directory (where the vault lives too).
  final Future<Directory> Function()? directory;

  static const fileName = 'quick-commands.json';

  /// The pre-vault file once its commands are in the vault.
  static const migratedFileName = '$fileName.migrated';

  /// The commands of the loaded pre-vault file; written back with the
  /// preferences until the file is retired.
  List<QuickCommand> _legacy = const [];

  Future<File> _file() async {
    final dir = await (directory ?? getApplicationSupportDirectory)();
    return File('${dir.path}${Platform.pathSeparator}$fileName');
  }

  @override
  Future<QuickCommandsData?> load() async {
    try {
      final document = parseQuickCommands(await (await _file()).readAsString());
      _legacy = document?.commands ?? const [];
      return document;
    } on FileSystemException {
      _legacy = const [];
      return null;
    }
  }

  @override
  Future<void> save(QuickCommandsPrefs prefs) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final text = jsonEncode({
      'version': 1,
      'prefs': prefs.toJson(),
      // A pre-vault file keeps holding its commands until they are
      // imported: it is the fallback copy, and a preference change must
      // not take them away.
      if (_legacy.isNotEmpty) 'commands': [for (final c in _legacy) c.toJson()],
    });
    // Replace atomically: a half-written file would read as corrupt (and
    // silently fall back to the defaults) after a crash.
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(text, flush: true);
    await temp.rename(file.path);
  }

  @override
  Future<void> markMigrated() async {
    final file = await _file();
    await file.rename('${file.path}.migrated');
    _legacy = const [];
  }
}

/// Parses a stored document; null for anything this build does not
/// understand (a future version, a damaged file), which reads as no
/// file (default preferences, and the presets for an empty library).
QuickCommandsData? parseQuickCommands(String raw) {
  try {
    final document = jsonDecode(raw);
    if (document is! Map<String, dynamic> || document['version'] != 1) {
      return null;
    }
    final entries = document['commands'];
    if (entries != null && entries is! List) return null;
    final commands = <QuickCommand>[];
    for (final entry in entries ?? const []) {
      final command = QuickCommand.fromJson(entry);
      if (command != null && !commands.any((c) => c.id == command.id)) {
        commands.add(command);
      }
    }
    // A present but unreadable preference block rejects the document; an
    // export carries commands only and reads back with default prefs.
    final prefs = document.containsKey('prefs')
        ? QuickCommandsPrefs.fromJson(document['prefs'])
        : const QuickCommandsPrefs();
    if (prefs == null) return null;
    return QuickCommandsData(commands: commands, prefs: prefs);
  } on FormatException {
    return null;
  }
}

/// The commands of the export/import document: the same entries without
/// the device's preferences, so a colleague's list merges cleanly.
String encodeQuickCommandExport(List<QuickCommand> commands) => jsonEncode({
  'version': 1,
  'commands': [for (final c in commands) c.toJson()],
});

/// Reads an export; throws [const FormatException] for anything that is
/// not such a document (an empty list is a valid, if useless, export).
List<QuickCommand> parseQuickCommandExport(String raw) {
  final document = parseQuickCommands(raw);
  if (document == null) throw const FormatException('不是快捷命令导出文件');
  return document.commands;
}

/// The quick commands as the workbench reads them: the presets until the
/// vault answers, then the stored list. Every change is a vault write
/// first; a refused one changes nothing, is reported through [error] and
/// written to the run log. The display preferences stay in the
/// device-local file and keep their old rule: in effect for this run,
/// reported when the write fails.
class QuickCommandsController extends ChangeNotifier {
  QuickCommandsController({
    QuickCommandsGateway? gateway,
    QuickCommandsStore? store,
  }) : _gateway = gateway ?? FileQuickCommandsGateway(),
       _store = store ?? const RustQuickCommandsStore();

  final QuickCommandsGateway _gateway;
  final QuickCommandsStore _store;

  /// The stored entries in display order (see [displayOrder]); the
  /// presets as records until the vault answers.
  List<rust.QuickCommandRecord> _records = [
    for (var i = 0; i < quickCommandPresets.length; i++)
      quickCommandPresets[i].toRecord(sortOrder: i),
  ];
  List<QuickCommand> _commands = quickCommandPresets;
  final _prefs = ValueNotifier(const QuickCommandsPrefs());
  bool _loaded = false, _disposed = false;

  /// The last failure of each store, kept apart: a success clears only
  /// its own store's message, so a preference change neither hides a
  /// vault that is still unreadable nor is hidden by it.
  String? _vaultError, _prefsError, _localError;

  /// The last failure to read or write the vault or the local file; the
  /// vault's first, as the one that keeps the commands from working.
  String? get error => _vaultError ?? _localError ?? _prefsError;

  Future<void>? _loading;

  /// The pre-vault commands imported by this start's [load]; 0 when
  /// there were none, the library already had entries, or some were
  /// refused (those are in [error]).
  int _migrated = 0;

  /// Whether the pre-vault file was renamed to `.migrated` (it stays in
  /// place when the rename fails, to be retired on a later start).
  bool _legacyRetired = false;

  /// The commands in display order (every scope).
  List<QuickCommand> get commands => _commands;

  /// The preferences as the terminal column and the settings page read
  /// them.
  ValueListenable<QuickCommandsPrefs> get prefs => _prefs;
  bool get loaded => _loaded;
  int get migrated => _migrated;
  bool get legacyRetired => _legacyRetired;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  static const _vaultSource = 'vault',
      _prefsSource = 'prefs',
      _localSource = 'local';

  void _fail(String source, String message) {
    switch (source) {
      case _vaultSource:
        _vaultError = message;
      case _prefsSource:
        _prefsError = message;
      case _localSource:
        _localError = message;
    }
  }

  void _succeed(String source) {
    switch (source) {
      case _vaultSource:
        _vaultError = null;
      case _prefsSource:
        _prefsError = null;
      case _localSource:
        _localError = null;
    }
  }

  /// A refused operation reaches the run log as a failure class and the
  /// operation's name — never an id, a host or command text.
  void _log(Object error, StackTrace stack, String reason) {
    AppRunLog.instance.event(
      AppLogEvent.operationFailed,
      error: error,
      stack: stack,
      fields: {'kind': 'quick_commands', 'reason': reason},
    );
  }

  /// The vault's display order: global entries first, then by host, each
  /// scope by `sortOrder`; the id breaks ties. The same rule the Rust
  /// repository sorts by, so the list read once keeps its order through
  /// the in-memory updates that follow a write.
  static int displayOrder(
    rust.QuickCommandRecord a,
    rust.QuickCommandRecord b,
  ) {
    if (a.hostId == null && b.hostId != null) return -1;
    if (a.hostId != null && b.hostId == null) return 1;
    final host = (a.hostId ?? '').compareTo(b.hostId ?? '');
    if (host != 0) return host;
    final order = a.sortOrder.compareTo(b.sortOrder);
    return order != 0 ? order : a.id.compareTo(b.id);
  }

  static rust.QuickCommandRecord _withSortOrder(
    rust.QuickCommandRecord record,
    int sortOrder,
  ) => rust.QuickCommandRecord(
    id: record.id,
    name: record.name,
    command: record.command,
    groupName: record.groupName,
    hostId: record.hostId,
    sendEnter: record.sendEnter,
    sortOrder: sortOrder,
    updatedAt: record.updatedAt,
  );

  void _setRecords(List<rust.QuickCommandRecord> records) {
    final sorted = [...records]..sort(displayOrder);
    _records = sorted;
    _commands = List.unmodifiable([
      for (final record in sorted) QuickCommand.fromRecord(record),
    ]);
  }

  /// Reads the vault once; later calls share the same answer. A failed
  /// read is retried by the next call (and by the next change).
  Future<void> load() => _loading ??= _initialize();

  Future<void> _initialize() async {
    // 1. The device-local file: the preferences, and the commands of a
    //    build that stored them there.
    QuickCommandsData? local;
    try {
      local = await _gateway.load();
    } catch (error, stack) {
      if (_disposed) return;
      _log(error, stack, 'local');
      _fail('local', '读取快捷命令显示设置失败；暂按默认显示。');
    }
    if (_disposed) return;
    if (local != null) _prefs.value = local.prefs.normalized;

    // 2. The vault.
    var records = const <rust.QuickCommandRecord>[];
    try {
      records = List.of(await _store.list());
    } catch (error, stack) {
      if (_disposed) return;
      // The presets stay on screen; the settings page says why, and the
      // next read (or change) tries again.
      _log(error, stack, 'list');
      _fail('vault', describeQuickCommandFailure(error, '读取快捷命令失败；暂按预置命令显示。'));
      _loaded = false;
      _loading = null;
      _notify();
      return;
    }
    if (_disposed) return;
    _succeed('vault');

    // 3. Once per device: a pre-vault file's commands go into an empty
    //    library; a device without a file starts with the presets. A
    //    refusal here is reported (and logged); it is not cleared by the
    //    successful read above.
    final legacy = local?.commands ?? const <QuickCommand>[];
    if (records.isEmpty && legacy.isNotEmpty) {
      records = await _migrate(legacy);
    } else if (records.isEmpty && local == null) {
      records = await _seed();
    }
    if (_disposed) return;
    _setRecords(records);
    _loaded = true;
    _notify();
  }

  /// The display position after the last entry of [hostId]'s scope (null:
  /// the global scope), going by [records] (the import counts what it
  /// has written so far).
  static int _endOfScope(
    List<rust.QuickCommandRecord> records,
    String? hostId,
  ) {
    var last = -1;
    for (final record in records) {
      if (record.hostId == hostId && record.sortOrder > last) {
        last = record.sortOrder;
      }
    }
    return last + 1;
  }

  int _nextSortOrder(String? hostId) => _endOfScope(_records, hostId);

  /// One-time import of the pre-vault file's commands into the empty
  /// library, in their stored order: each lands at the end of its scope,
  /// keeping its id, group, scope and Enter flag. When every entry is in,
  /// the file is retired (renamed, kept as the fallback copy) and the
  /// preferences start a fresh one. When some are refused, the file stays
  /// where it is and the failure is reported; nothing is imported twice
  /// (the library is no longer empty on the next start).
  Future<List<rust.QuickCommandRecord>> _migrate(
    List<QuickCommand> legacy,
  ) async {
    final imported = <rust.QuickCommandRecord>[];
    var refused = 0;
    for (final command in legacy) {
      try {
        imported.add(
          await _store.upsert(
            command.toRecord(sortOrder: _endOfScope(imported, command.hostId)),
          ),
        );
      } catch (error, stack) {
        refused++;
        _log(error, stack, 'migrate');
      }
      if (_disposed) return imported;
    }
    if (refused > 0) {
      _fail(
        'vault',
        '导入本地快捷命令失败 $refused 条（共 ${legacy.length} 条）；'
            '已导入 ${imported.length} 条，原文件保留：'
            '${FileQuickCommandsGateway.fileName}。',
      );
      return imported;
    }
    try {
      await _gateway.markMigrated();
      _legacyRetired = true;
    } catch (error, stack) {
      // The import itself is done. The file stays for now and is retired
      // on a later start; the library is not empty then, so nothing is
      // imported twice.
      _log(error, stack, 'retire');
    }
    await _savePrefs();
    _migrated = imported.length;
    return imported;
  }

  /// A device without a file starts with the presets, written once: the
  /// file written afterwards is what marks the device as seeded, so a
  /// list the user emptied stays empty.
  Future<List<rust.QuickCommandRecord>> _seed() async {
    final seeded = <rust.QuickCommandRecord>[];
    var refused = 0;
    for (var i = 0; i < quickCommandPresets.length; i++) {
      try {
        seeded.add(
          await _store.upsert(quickCommandPresets[i].toRecord(sortOrder: i)),
        );
      } catch (error, stack) {
        refused++;
        _log(error, stack, 'seed');
      }
      if (_disposed) return seeded;
    }
    if (refused > 0) {
      _fail('vault', '预置快捷命令写入失败 $refused 条。');
      return seeded;
    }
    await _savePrefs();
    return seeded;
  }

  /// Runs one vault write. The list changes only once the vault has
  /// accepted it; a refusal is logged, reported through [error] and
  /// answers [fallback].
  Future<T> _write<T>(
    String reason,
    String failure,
    Future<T> Function() action,
    T fallback,
  ) async {
    try {
      final result = await action();
      if (!_disposed) {
        _succeed('vault');
        _notify();
      }
      return result;
    } catch (error, stack) {
      if (_disposed) return fallback;
      _log(error, stack, reason);
      _fail('vault', describeQuickCommandFailure(error, failure));
      _notify();
      return fallback;
    }
  }

  /// Reads the vault first when the first read failed: a change is
  /// refused while the list is unknown, and says so. An already-read
  /// list answers without an await, so a change made from a widget
  /// callback stays on one microtask chain.
  Future<bool> _ensureLoaded() async {
    if (_loaded) return true;
    await load();
    return _loaded;
  }

  Future<void> _savePrefs() async {
    try {
      await _gateway.save(_prefs.value);
      if (!_disposed) _succeed('prefs');
    } catch (error, stack) {
      if (_disposed) return;
      _log(error, stack, 'prefs');
      _fail('prefs', '保存快捷命令显示设置失败；本次运行仍生效，重启后恢复原设置。');
    }
    _notify();
  }

  /// Whether [hostId]'s terminal shows [command]: global commands show
  /// everywhere, host-scoped ones only on their host.
  static bool appliesTo(QuickCommand command, String? hostId) =>
      command.hostId == null || command.hostId == hostId;

  /// The commands the area shows for [hostId], in display order.
  List<QuickCommand> commandsFor(String? hostId) =>
      List.unmodifiable(_commands.where((c) => appliesTo(c, hostId)));

  /// The entries of one scope exactly (null: the global ones), in
  /// display order — the list a reorder within that scope is about.
  List<QuickCommand> commandsInScope(String? hostId) =>
      List.unmodifiable(_commands.where((c) => c.hostId == hostId));

  /// Adds [command] at the end of its scope. False when the vault
  /// refused it (the reason is in [error]) or the list could not be
  /// read; nothing changes then.
  Future<bool> add(QuickCommand command) async {
    if (_disposed || !await _ensureLoaded()) return false;
    return _write('upsert', '保存快捷命令失败；未写入。', () async {
      final record = await _store.upsert(
        command.toRecord(sortOrder: _nextSortOrder(command.hostId)),
      );
      if (!_disposed) _setRecords([..._records, record]);
      return true;
    }, false);
  }

  /// Replaces the entry of the same id; true when it existed and the
  /// vault took it. The entry keeps its position within its scope; one
  /// moved to another scope lands at that scope's end.
  Future<bool> update(QuickCommand command) async {
    if (_disposed || !await _ensureLoaded()) return false;
    final index = _records.indexWhere((r) => r.id == command.id);
    if (index < 0) return false;
    final existing = _records[index];
    final sortOrder = existing.hostId == command.hostId
        ? existing.sortOrder
        : _nextSortOrder(command.hostId);
    return _write('upsert', '保存快捷命令失败；未写入。', () async {
      final record = await _store.upsert(
        command.toRecord(sortOrder: sortOrder),
      );
      if (!_disposed) {
        _setRecords([
          ..._records.sublist(0, index),
          record,
          ..._records.sublist(index + 1),
        ]);
      }
      return true;
    }, false);
  }

  /// Removes the entry; true when it existed and the vault took it.
  Future<bool> remove(String id) async {
    if (_disposed || !await _ensureLoaded()) return false;
    if (!_records.any((r) => r.id == id)) return false;
    return _write('delete', '删除快捷命令失败。', () async {
      await _store.delete(id);
      if (!_disposed) {
        _setRecords([
          for (final r in _records)
            if (r.id != id) r,
        ]);
      }
      return true;
    }, false);
  }

  /// Stores a new order for one scope: the Nth id gets position N, so
  /// [ids] must be that scope's entries and only those (the list a host
  /// or global filter shows); other scopes keep their positions. False
  /// when the ids mix scopes, repeat or name nothing (then nothing is
  /// written), or when the vault refused.
  Future<bool> reorder(List<String> ids) async {
    if (_disposed || !await _ensureLoaded()) return false;
    if (ids.isEmpty) return true;
    if (ids.toSet().length != ids.length) return false;
    final known = {for (final r in _records) r.id: r};
    final first = known[ids.first];
    if (first == null) return false;
    for (final id in ids) {
      final record = known[id];
      if (record == null || record.hostId != first.hostId) return false;
    }
    return _write('reorder', '排序未保存；重启后恢复原顺序。', () async {
      await _store.reorder(ids);
      if (!_disposed) {
        final positions = {for (var i = 0; i < ids.length; i++) ids[i]: i};
        _setRecords([
          for (final r in _records)
            positions.containsKey(r.id)
                ? _withSortOrder(r, positions[r.id]!)
                : r,
        ]);
      }
      return true;
    }, false);
  }

  /// Moves the entry [delta] places within its own scope (negative =
  /// up): a global entry among the global ones, a host's among that
  /// host's. Other scopes are not touched.
  Future<void> move(String id, int delta) async {
    if (_disposed || delta == 0 || !await _ensureLoaded()) return;
    final index = _records.indexWhere((r) => r.id == id);
    if (index < 0) return;
    final scope = [
      for (final r in _records)
        if (r.hostId == _records[index].hostId) r.id,
    ];
    final from = scope.indexOf(id), to = from + delta;
    if (from < 0 || to < 0 || to >= scope.length) return;
    scope
      ..removeAt(from)
      ..insert(to, id);
    await reorder(scope);
  }

  /// Appends every entry of [commands] whose id is new, each at the end
  /// of its scope (an import merges into the existing list). Returns
  /// the number added; refused entries are counted in [error].
  Future<int> merge(List<QuickCommand> commands) async {
    if (_disposed || !await _ensureLoaded()) return 0;
    final known = {for (final r in _records) r.id};
    final added = <QuickCommand>[];
    for (final command in commands) {
      if (known.add(command.id)) added.add(command);
    }
    var count = 0, refused = 0;
    for (final command in added) {
      await add(command) ? count++ : refused++;
    }
    if (refused > 0 && !_disposed) {
      _fail('vault', '导入快捷命令失败 $refused 条；已导入 $count 条。');
      _notify();
    }
    return count;
  }

  /// Replaces the list with the presets in their order (the preferences
  /// stay). Everything else is deleted, the presets written; a refused
  /// write leaves the rest done and is reported.
  Future<void> resetToPresets() async {
    if (_disposed || !await _ensureLoaded()) return;
    final presets = {for (final p in quickCommandPresets) p.id};
    var refused = 0;
    for (final record in _records) {
      if (presets.contains(record.id)) continue;
      if (!await remove(record.id)) refused++;
    }
    for (var i = 0; i < quickCommandPresets.length; i++) {
      final preset = quickCommandPresets[i];
      final saved = await _write('upsert', '保存快捷命令失败；未写入。', () async {
        final stored = await _store.upsert(preset.toRecord(sortOrder: i));
        if (!_disposed) {
          _setRecords([
            for (final r in _records)
              if (r.id != preset.id) r,
            stored,
          ]);
        }
        return true;
      }, false);
      if (!saved) refused++;
    }
    if (refused > 0 && !_disposed) {
      _fail('vault', '恢复预置失败 $refused 项；列表可能不完整。');
      _notify();
    }
  }

  Future<void> setEnabled(bool value) =>
      _setPrefs(_prefs.value.copyWith(enabled: value));
  Future<void> setPosition(QuickCommandsPosition value) =>
      _setPrefs(_prefs.value.copyWith(position: value));
  Future<void> setMode(QuickCommandsBarMode value) =>
      _setPrefs(_prefs.value.copyWith(mode: value));

  /// Whether the command area shows [group] folded down to its name.
  bool isGroupCollapsed(String group) =>
      _prefs.value.collapsedGroups.contains(group);

  /// Folds or unfolds [group] in the command area; remembered per
  /// device with the other preferences, so it survives a restart.
  Future<void> setGroupCollapsed(String group, bool collapsed) {
    final next = {..._prefs.value.collapsedGroups};
    if (collapsed) {
      next.add(group);
    } else {
      next.remove(group);
    }
    return _setPrefs(_prefs.value.copyWith(collapsedGroups: next));
  }

  Future<void> toggleGroupCollapsed(String group) =>
      setGroupCollapsed(group, !isGroupCollapsed(group));

  Future<void> _setPrefs(QuickCommandsPrefs next) async {
    if (_disposed || next == _prefs.value) return;
    _prefs.value = next;
    _notify();
    await _savePrefs();
  }

  @override
  void dispose() {
    _disposed = true;
    _prefs.dispose();
    super.dispose();
  }
}

/// A fresh id for a new entry; unique within a device.
String newQuickCommandId() =>
    'qc-${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}';
