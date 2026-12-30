import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart' show MissingPluginException;
import 'package:path_provider/path_provider.dart';

import 'local_location_memory.dart';

/// The directories the 本地文件 panel opened lately on this device (a
/// desktop convenience): newest first, at most [LocalRecentMemory.limit]
/// entries, by root and relative path like the location memory. Device-local
/// only — never synced, never backed up. Nothing here opens anything: the
/// controller resolves an entry against the roots it has now.
abstract interface class LocalRecentMemory {
  static const limit = 8;

  Future<List<RememberedLocalLocation>> load();
  Future<void> save(List<RememberedLocalLocation> entries);
}

/// Parses the stored document; null for anything this build does not
/// understand, which leaves the list empty.
List<RememberedLocalLocation>? parseRecentLocations(String raw) {
  try {
    final document = jsonDecode(raw);
    if (document is! Map<String, dynamic> || document['version'] != 1) {
      return null;
    }
    final entries = document['recent'];
    if (entries is! List) return null;
    final result = <RememberedLocalLocation>[];
    for (final entry in entries) {
      final parsed = rememberedLocalLocationFromJson(entry);
      if (parsed == null) return null;
      result.add(parsed);
    }
    return result;
  } on FormatException {
    return null;
  }
}

class MemoryLocalRecentMemory implements LocalRecentMemory {
  MemoryLocalRecentMemory([this.value = const []]);
  List<RememberedLocalLocation> value;
  @override
  Future<List<RememberedLocalLocation>> load() async => value;
  @override
  Future<void> save(List<RememberedLocalLocation> entries) async {
    value = List.of(entries);
  }
}

/// Keeps the list in a small JSON file beside the vault, like the location
/// memory: nothing in it is secret, it never travels with a sync or a
/// backup, a missing or damaged file yields no list, and a failed write is a
/// lost convenience. Writes run one after another.
class FileLocalRecentMemory implements LocalRecentMemory {
  FileLocalRecentMemory({this.directory});

  /// The directory holding the file; defaults to the app's support
  /// directory (where the vault lives too).
  final Future<Directory> Function()? directory;

  static const fileName = 'local-files-recent.json';
  Future<void> _tail = Future<void>.value();

  Future<File> _file() async {
    final dir = await (directory ?? getApplicationSupportDirectory)();
    return File('${dir.path}${Platform.pathSeparator}$fileName');
  }

  @override
  Future<List<RememberedLocalLocation>> load() async {
    try {
      return parseRecentLocations(await (await _file()).readAsString()) ??
          const [];
    } on FileSystemException {
      return const [];
    } on MissingPluginException {
      return const [];
    }
  }

  @override
  Future<void> save(List<RememberedLocalLocation> entries) {
    final frozen = List<RememberedLocalLocation>.unmodifiable(entries);
    final next = _tail.then((_) => _write(frozen)).catchError((Object _) {});
    _tail = next;
    return next;
  }

  Future<void> _write(List<RememberedLocalLocation> entries) async {
    try {
      final file = await _file();
      await file.parent.create(recursive: true);
      final text = jsonEncode({
        'version': 1,
        'recent': [
          for (final entry in entries)
            {
              'root': entry.rootId,
              'name': entry.name,
              'relative': entry.relative,
            },
        ],
      });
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

/// Where "发送到 SFTP…" last uploaded to, per host: the remote directory
/// the picker opens at next time. Device-local only.
abstract interface class LocalSendTargetMemory {
  Future<String?> load(String hostId);
  Future<void> save(String hostId, String directory);
}

class MemoryLocalSendTargetMemory implements LocalSendTargetMemory {
  final values = <String, String>{};
  @override
  Future<String?> load(String hostId) async => values[hostId];
  @override
  Future<void> save(String hostId, String directory) async {
    values[hostId] = directory;
  }
}

/// The remembered send-to directories in a small JSON file beside the vault
/// (`{hostId: directory}`); nothing secret, never synced. A damaged file
/// yields no memory.
class FileLocalSendTargetMemory implements LocalSendTargetMemory {
  FileLocalSendTargetMemory({this.directory});
  final Future<Directory> Function()? directory;
  static const fileName = 'local-files-send-target.json';
  Map<String, String>? _cached;
  Future<void> _tail = Future<void>.value();

  Future<File> _file() async {
    final dir = await (directory ?? getApplicationSupportDirectory)();
    return File('${dir.path}${Platform.pathSeparator}$fileName');
  }

  Future<Map<String, String>> _read() async {
    final cached = _cached;
    if (cached != null) return cached;
    final result = <String, String>{};
    try {
      final document = jsonDecode(await (await _file()).readAsString());
      if (document is Map<String, dynamic> && document['version'] == 1) {
        final targets = document['targets'];
        if (targets is Map<String, dynamic>) {
          for (final entry in targets.entries) {
            final path = entry.value;
            if (path is String && path.startsWith('/') && path.length <= 4096) {
              result[entry.key] = path;
            }
          }
        }
      }
    } on FileSystemException {
      // No memory.
    } on FormatException {
      // No memory.
    } on MissingPluginException {
      // Host tests without the plugin.
    }
    return _cached = result;
  }

  @override
  Future<String?> load(String hostId) async => (await _read())[hostId];

  @override
  Future<void> save(String hostId, String directory) {
    final next = _tail
        .then((_) async {
          final values = Map<String, String>.of(await _read())
            ..[hostId] = directory;
          _cached = values;
          try {
            final file = await _file();
            await file.parent.create(recursive: true);
            final temp = File('${file.path}.tmp');
            await temp.writeAsString(
              jsonEncode({'version': 1, 'targets': values}),
              flush: true,
            );
            await temp.rename(file.path);
          } on FileSystemException {
            // Convenience only.
          } on MissingPluginException {
            // Host tests without the plugin.
          }
        })
        .catchError((Object _) {});
    _tail = next;
    return next;
  }
}
