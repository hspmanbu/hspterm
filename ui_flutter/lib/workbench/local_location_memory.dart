import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show MissingPluginException;
import 'package:path_provider/path_provider.dart';

/// Where the 本地文件 panel last stood on this device: the root (应用内部
/// 存储, 手机内部存储, a U 盘 / SD card, or an authorized folder) and the
/// path inside it. Device-local convenience only — never synced, never
/// backed up. The name is for the notice when the place is gone; the root
/// is matched by [rootId] (a volume's path, a tree's document URI).
class RememberedLocalLocation {
  const RememberedLocalLocation({
    required this.rootId,
    required this.name,
    this.relative = '',
  });
  final String rootId, name, relative;

  @override
  bool operator ==(Object other) =>
      other is RememberedLocalLocation &&
      other.rootId == rootId &&
      other.relative == relative;
  @override
  int get hashCode => Object.hash(rootId, relative);
  @override
  String toString() => relative.isEmpty ? name : '$name/$relative';
}

/// Parses the stored document; null for anything this build does not
/// understand (a future version, a damaged file, a path that is not a
/// plain relative path), which keeps the app root as the start.
RememberedLocalLocation? parseRememberedLocalLocation(String raw) {
  try {
    final document = jsonDecode(raw);
    if (document is! Map<String, dynamic> || document['version'] != 1) {
      return null;
    }
    return rememberedLocalLocationFromJson(document['location']);
  } on FormatException {
    return null;
  }
}

/// The `location` object of the document; null when invalid.
RememberedLocalLocation? rememberedLocalLocationFromJson(Object? value) {
  if (value is! Map<String, dynamic>) return null;
  final root = value['root'],
      name = value['name'],
      relative = value['relative'];
  if (root is! String || !locationRootIdValid(root)) return null;
  // The name is informative only; an absent or odd one never blocks a restore.
  final shown = name is String && name.isNotEmpty && name.length <= 1024
      ? name
      : root;
  final inside = relative ?? '';
  if (inside is! String || !locationRelativeValid(inside)) return null;
  return RememberedLocalLocation(rootId: root, name: shown, relative: inside);
}

/// Tree document URIs (`content://…/tree/…`) and volume paths are long;
/// control characters never appear in a root this build produced.
bool locationRootIdValid(String id) =>
    id.isNotEmpty &&
    id.length <= 2048 &&
    id.runes.every((r) => r >= 0x20 && r != 0x7f);

/// A plain relative path: no leading slash, no `.`/`..` segments, no NUL.
bool locationRelativeValid(String relative) {
  if (relative.isEmpty) return true;
  if (relative.length > 4096 ||
      relative.startsWith('/') ||
      relative.contains('\u0000') ||
      relative.contains('\\')) {
    return false;
  }
  return relative
      .split('/')
      .every((part) => part.isNotEmpty && part != '.' && part != '..');
}

abstract interface class LocalLocationMemory {
  Future<RememberedLocalLocation?> load();
  Future<void> save(RememberedLocalLocation? value);
}

/// Memory-less process storage of the location, for the prototype and for
/// tests that need two controllers over one "device".
class MemoryLocalLocationMemory implements LocalLocationMemory {
  RememberedLocalLocation? value;
  @override
  Future<RememberedLocalLocation?> load() async => value;
  @override
  Future<void> save(RememberedLocalLocation? location) async {
    value = location;
  }
}

/// Keeps the location in a small JSON file beside the vault, like the
/// interface scale and the panel width. Nothing in it is secret — names
/// of storage places and folders — and it has to be readable on its own;
/// it never travels with a sync or a backup. A missing or damaged file
/// yields no memory; the file is replaced atomically; a failed write is
/// a lost convenience, never an error for the user.
class FileLocalLocationMemory implements LocalLocationMemory {
  FileLocalLocationMemory({this.directory});

  /// The directory holding the file; defaults to the app's support
  /// directory (where the vault lives too).
  final Future<Directory> Function()? directory;

  static const fileName = 'local-files-location.json';

  /// Writes run one after another: the controller saves every directory
  /// shown without waiting, and two writers on the same temp file would
  /// splice their bytes into the record.
  Future<void> _tail = Future<void>.value();

  Future<File> _file() async {
    final dir = await (directory ?? getApplicationSupportDirectory)();
    return File('${dir.path}${Platform.pathSeparator}$fileName');
  }

  @override
  Future<RememberedLocalLocation?> load() async {
    try {
      return parseRememberedLocalLocation(await (await _file()).readAsString());
    } on FileSystemException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<void> save(RememberedLocalLocation? value) {
    final next = _tail.then((_) => _write(value)).catchError((Object _) {});
    _tail = next;
    return next;
  }

  Future<void> _write(RememberedLocalLocation? value) async {
    try {
      final file = await _file();
      await file.parent.create(recursive: true);
      final text = jsonEncode({'version': 1, 'location': value?.toJson()});
      // Replace atomically: a half-written file would read as corrupt
      // (and silently fall back to the app root) after a crash.
      final temp = File('${file.path}.tmp');
      await temp.writeAsString(text, flush: true);
      await temp.rename(file.path);
    } on FileSystemException {
      // Convenience only.
    } on MissingPluginException {
      // Host tests without the plugin.
    }
  }
}

extension on RememberedLocalLocation {
  Map<String, String> toJson() => {
    'root': rootId,
    'name': name,
    'relative': relative,
  };
}
