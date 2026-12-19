import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

/// One entry of the desktop quick-command area: a button that sends
/// [command] to the focused remote terminal. Nothing runs locally — the
/// text travels the same input path as typed text (and Enter) and nothing
/// else. [hostId] null means the command shows for every host; otherwise it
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
    );
    final mode = _enumByName(QuickCommandsBarMode.values, value['mode']);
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

  static T? _enumByName<T extends Enum>(List<T> values, Object? name) {
    if (name == null) return values.first;
    if (name is! String) return null;
    for (final value in values) {
      if (value.name == name) return value;
    }
    return null;
  }
}

/// The stored document: the commands in display order and the preferences.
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

abstract interface class QuickCommandsGateway {
  /// Null when nothing was stored yet (or the file is unreadable), which
  /// keeps the presets.
  Future<QuickCommandsData?> load();

  Future<void> save(QuickCommandsData value);
}

/// Stores the commands and preferences in a small JSON file beside the
/// vault. Plain on purpose: command text only, never credentials, and
/// nothing here is synced or backed up. A damaged file yields the presets;
/// the file is replaced atomically.
class FileQuickCommandsGateway implements QuickCommandsGateway {
  const FileQuickCommandsGateway({this.directory});

  /// The directory holding the file; defaults to the app's support
  /// directory (where the vault lives too).
  final Future<Directory> Function()? directory;

  static const fileName = 'quick-commands.json';

  Future<File> _file() async {
    final dir = await (directory ?? getApplicationSupportDirectory)();
    return File('${dir.path}${Platform.pathSeparator}$fileName');
  }

  @override
  Future<QuickCommandsData?> load() async {
    try {
      return parseQuickCommands(await (await _file()).readAsString());
    } on FileSystemException {
      return null;
    }
  }

  @override
  Future<void> save(QuickCommandsData value) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final text = jsonEncode({
      'version': 1,
      'prefs': value.prefs.toJson(),
      'commands': [for (final c in value.commands) c.toJson()],
    });
    // Replace atomically: a half-written file would read as corrupt (and
    // silently fall back to the presets) after a crash.
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(text, flush: true);
    await temp.rename(file.path);
  }
}

/// Parses the stored document; null for anything this build does not
/// understand (a future version, a damaged file), which keeps the presets.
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

/// Reads an export; throws [const FormatException] for anything that is not
/// such a document (an empty list is a valid, if useless, export).
List<QuickCommand> parseQuickCommandExport(String raw) {
  final document = parseQuickCommands(raw);
  if (document == null) throw const FormatException('不是快捷命令导出文件');
  return document.commands;
}

/// The quick commands as the workbench reads them: the presets until the
/// stored answer arrives, then the stored list. Every change saves at
/// once; a failed save keeps the change in effect for this run and is
/// reported for the settings page.
class QuickCommandsController extends ChangeNotifier {
  QuickCommandsController({QuickCommandsGateway? gateway})
    : _gateway = gateway ?? const FileQuickCommandsGateway();

  final QuickCommandsGateway _gateway;
  List<QuickCommand> _commands = quickCommandPresets;
  final _prefs = ValueNotifier(const QuickCommandsPrefs());
  bool _loaded = false, _disposed = false;
  String? _error;
  Future<void>? _loading;

  /// The commands in display order (every scope).
  List<QuickCommand> get commands => List.unmodifiable(_commands);

  /// The preferences as the terminal column and the settings page read
  /// them.
  ValueListenable<QuickCommandsPrefs> get prefs => _prefs;
  bool get loaded => _loaded;

  /// The last failure to read or write the store; null when all is well.
  String? get error => _error;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Reads the store once; later calls share the same answer.
  Future<void> load() => _loading ??= () async {
    try {
      final stored = await _gateway.load();
      if (_disposed) return;
      if (stored != null) {
        _commands = List.unmodifiable(stored.commands);
        _prefs.value = stored.prefs.normalized;
      }
      _loaded = true;
      _error = null;
    } catch (error) {
      if (_disposed) return;
      // The presets and defaults stay in effect; the settings page shows why.
      _error = '读取快捷命令失败；暂按预置命令显示。';
    }
    _notify();
  }();

  Future<void> _save() async {
    try {
      await _gateway.save(
        QuickCommandsData(commands: _commands, prefs: _prefs.value),
      );
      if (!_disposed) _error = null;
    } catch (error) {
      if (_disposed) return;
      _error = '保存快捷命令失败；本次运行仍生效，重启后恢复原列表。';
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

  /// Adds [command] at the end of the list.
  Future<void> add(QuickCommand command) async {
    if (_disposed) return;
    _commands = List.unmodifiable([..._commands, command]);
    _notify();
    await _save();
  }

  /// Replaces the entry of the same id; true when it existed.
  Future<bool> update(QuickCommand command) async {
    if (_disposed) return false;
    final index = _commands.indexWhere((c) => c.id == command.id);
    if (index < 0) return false;
    _commands = List.unmodifiable([
      ..._commands.sublist(0, index),
      command,
      ..._commands.sublist(index + 1),
    ]);
    _notify();
    await _save();
    return true;
  }

  /// Removes the entry; true when it existed.
  Future<bool> remove(String id) async {
    if (_disposed) return false;
    final index = _commands.indexWhere((c) => c.id == id);
    if (index < 0) return false;
    _commands = List.unmodifiable([
      ..._commands.sublist(0, index),
      ..._commands.sublist(index + 1),
    ]);
    _notify();
    await _save();
    return true;
  }

  /// Moves the entry [delta] places (negative = up) within the list.
  Future<void> move(String id, int delta) async {
    if (_disposed || delta == 0) return;
    final index = _commands.indexWhere((c) => c.id == id);
    final target = index + delta;
    if (index < 0 || target < 0 || target >= _commands.length) return;
    final next = [..._commands];
    final item = next.removeAt(index);
    next.insert(target, item);
    _commands = List.unmodifiable(next);
    _notify();
    await _save();
  }

  /// Appends every entry of [commands] whose id is new (an import merges
  /// into the existing list). Returns the number of added entries.
  Future<int> merge(List<QuickCommand> commands) async {
    if (_disposed) return 0;
    final known = {for (final c in _commands) c.id};
    final added = [
      for (final c in commands)
        if (!known.contains(c.id)) c,
    ];
    if (added.isEmpty) return 0;
    _commands = List.unmodifiable([..._commands, ...added]);
    _notify();
    await _save();
    return added.length;
  }

  /// Replaces the list with the presets (the preferences stay).
  Future<void> resetToPresets() async {
    if (_disposed) return;
    _commands = quickCommandPresets;
    _notify();
    await _save();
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
    await _save();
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
