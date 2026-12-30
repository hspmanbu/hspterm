import 'dart:io';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

/// One of the desktop's well-known folders — 主目录, 下载, 桌面, 文档 — as
/// the 本地文件 panel's location menu offers it: a stable [id] (the root id
/// the location memory keeps), the [name] shown, and the folder [path].
class DesktopPlace {
  const DesktopPlace({
    required this.id,
    required this.name,
    required this.path,
  });
  final String id, name, path;
}

/// A drive letter the system mounts now (`C:`), with what kind of volume it
/// is: a removable one is the U 盘 / SD card of the menu, a remote one a
/// mapped network drive.
class DesktopDrive {
  const DesktopDrive({
    required this.path,
    this.removable = false,
    this.remote = false,
  });
  final String path;
  final bool removable, remote;
}

/// What the desktop offers as local roots beside the app's own directory.
/// Enumerated afresh every time the roots are read: a U 盘 plugged in or
/// pulled out shows up at the next refresh.
abstract class DesktopPlaces {
  Future<List<DesktopPlace>> places();
  Future<List<DesktopDrive>> drives();
}

/// The names of the four well-known folders in the location menu.
const desktopPlaceNames = {
  'home': '主目录',
  'downloads': '下载',
  'desktop': '桌面',
  'documents': '文档',
};

/// The desktop's places: on Windows the runner's `desktopPlaces` (the
/// shell's known folders through `SHGetKnownFolderPath`, so a Desktop or
/// Documents redirected to OneDrive is found where it really is, and the
/// mounted drive letters through `GetLogicalDriveStringsW`, typed by
/// `GetDriveTypeW` without touching the media — an empty card-reader slot
/// or a disconnected network drive costs nothing). Where the runner has no
/// such method (another desktop, a host test) the environment stands in:
/// the profile directory, the XDG download and documents folders, a
/// `Desktop` / `桌面` folder next to them, and — on Windows only — the
/// drive letters probed one by one. Every folder is offered only while it
/// exists.
class PlatformDesktopPlaces implements DesktopPlaces {
  const PlatformDesktopPlaces();

  static const channel = MethodChannel('hspterm/prototype_window');

  /// The runner's answer, or null where it has no `desktopPlaces` (the
  /// Linux runner, host tests) or the shell query failed.
  @visibleForTesting
  Future<Map<Object?, Object?>?> native() async {
    try {
      return await channel.invokeMethod<Map<Object?, Object?>>('desktopPlaces');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<List<DesktopPlace>> places() async {
    final reply = await native();
    final result = <DesktopPlace>[];
    if (reply != null) {
      final folders = reply['folders'];
      if (folders is Map) {
        for (final entry in desktopPlaceNames.entries) {
          final path = folders[entry.key];
          if (path is String && path.isNotEmpty) {
            result.add(
              DesktopPlace(id: entry.key, name: entry.value, path: path),
            );
          }
        }
      }
    } else {
      result.addAll(await _fromEnvironment());
    }
    return [
      for (final place in result)
        if (_isDirectory(place.path))
          DesktopPlace(id: place.id, name: place.name, path: place.path),
    ];
  }

  @override
  Future<List<DesktopDrive>> drives() async {
    final reply = await native();
    if (reply != null) {
      final drives = reply['drives'];
      return [
        if (drives is List)
          for (final entry in drives)
            if (entry is Map)
              if (entry['path'] case final String path
                  when path.length >= 2 && path[1] == ':')
                DesktopDrive(
                  path: path.substring(0, 2),
                  removable: entry['kind'] == 'removable',
                  remote: entry['kind'] == 'remote',
                ),
      ];
    }
    // No runner enumeration: Windows still has its letters, found by
    // asking the filesystem about each (a letter with no volume behind it
    // answers "not found"). Other desktops have no letters to offer.
    if (!Platform.isWindows) return const [];
    return [
      for (var letter = 67; letter <= 90; letter++)
        if (_isDirectory('${String.fromCharCode(letter)}:/'))
          DesktopDrive(path: '${String.fromCharCode(letter)}:'),
    ];
  }

  /// The environment's answer: the profile directory, the XDG 下载 and
  /// 文档 (path_provider), and a `Desktop` / `桌面` inside the profile.
  Future<List<DesktopPlace>> _fromEnvironment() async {
    final environment = Platform.environment;
    final home = environment['USERPROFILE'] ?? environment['HOME'] ?? '';
    final result = <DesktopPlace>[];
    if (home.isNotEmpty && _isDirectory(home)) {
      result.add(DesktopPlace(id: 'home', name: '主目录', path: home));
    }
    // The downloads folder is not a thing everywhere (path_provider throws
    // where the platform has none); the documents folder is.
    final downloads = await _orNull(getDownloadsDirectory);
    if (downloads != null) {
      result.add(DesktopPlace(id: 'downloads', name: '下载', path: downloads));
    }
    final documents = await _orNull(getApplicationDocumentsDirectory);
    if (documents != null) {
      result.add(DesktopPlace(id: 'documents', name: '文档', path: documents));
    }
    if (home.isNotEmpty) {
      for (final name in ['Desktop', '桌面']) {
        final path = '$home${Platform.pathSeparator}$name';
        if (_isDirectory(path)) {
          result.add(DesktopPlace(id: 'desktop', name: '桌面', path: path));
          break;
        }
      }
    }
    return result;
  }

  static Future<String?> _orNull(Future<Directory?> Function() resolve) async {
    try {
      return (await resolve())?.path;
    } on MissingPluginException {
      return null;
    } on UnsupportedError {
      return null;
    }
  }

  static bool _isDirectory(String path) {
    try {
      return FileSystemEntity.isDirectorySync(path);
    } on FileSystemException {
      return false;
    }
  }
}
