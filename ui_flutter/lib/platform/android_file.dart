import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';

/// Android storage hooks of the Kotlin side (MainActivity, channel
/// `hspterm/android_file`).
///
/// App-private directories need no permission, and a file the user keeps
/// elsewhere is created through the Storage Access Framework. Android 11+
/// additionally has one general grant the user turns on in the system
/// settings — "所有文件访问权限" ([androidAllFilesAccess]) — which the
/// "本地文件" panel uses to browse the shared-storage root by path;
/// without it (and on Android 10 and below) that panel browses SAF trees.
/// `file_selector`'s save and directory dialogs are unsupported on Android,
/// so exports go through these calls instead.
const androidFileChannel = MethodChannel('hspterm/android_file');

/// Test hook: forces the Android storage-access path on a non-Android host.
@visibleForTesting
bool? androidSafOverride;

/// True on Android, where exports create documents through the system picker.
bool get androidSafSupported =>
    androidSafOverride ?? (!kIsWeb && Platform.isAndroid);

/// `ACTION_CREATE_DOCUMENT`: asks the user where to keep [suggestedName].
/// Returns the chosen `content://` URI, or null when cancelled. The URI is
/// only good for this write (a transient grant); it is never a file path.
Future<String?> createAndroidDocument({
  required String suggestedName,
  String mimeType = 'application/octet-stream',
}) => androidFileChannel.invokeMethod<String>('createDocument', {
  'name': suggestedName,
  'mime': mimeType,
});

/// Replaces the content of a picked document with [bytes].
Future<void> writeAndroidDocument(String uri, Uint8List bytes) =>
    androidFileChannel.invokeMethod<void>('writeDocument', {
      'uri': uri,
      'bytes': bytes,
    });

/// Streams an app-private file ([sourcePath]) into a picked document without
/// loading it into memory. Returns the number of bytes written.
Future<int> copyAndroidDocument(String uri, String sourcePath) async =>
    await androidFileChannel.invokeMethod<int>('copyDocument', {
      'uri': uri,
      'path': sourcePath,
    }) ??
    0;

/// Opens a local [path] in another app: `ACTION_VIEW` over a FileProvider
/// `content://` URI (a `file://` URI would be rejected since API 24). With
/// several handlers the system shows its "打开方式" chooser.
/// [mimeType] is one MIME pattern (guessed from the file name when null);
/// [mimes] ("打开为") are candidates in order of preference — the first
/// with a handler wins.
Future<void> viewAndroidFile(
  String path, {
  String? mimeType,
  List<String>? mimes,
}) => androidFileChannel.invokeMethod<void>('viewFile', {
  'path': path,
  'mime': mimeType,
  'mimes': ?mimes,
});

/// Opens a directory in the system file manager (DocumentsUI opens a
/// shared-storage folder at its `vnd.android.document/directory` document).
/// False when nothing could open it — an app-private folder is invisible to
/// every file manager — so the caller can show it in "本地文件" instead.
Future<bool> viewAndroidDirectory(String path) async =>
    await androidFileChannel.invokeMethod<bool>('viewDirectory', {
      'path': path,
    }) ??
    false;

/// Opens a Storage Access Framework document (tree-scoped `content://` URI)
/// in another app; the read grant travels with the intent.
Future<void> viewAndroidDocument(
  String uri, {
  required String name,
  List<String>? mimes,
  String? mime,
}) => androidFileChannel.invokeMethod<void>('viewDocument', {
  'uri': uri,
  'name': name,
  'mime': mime,
  'mimes': ?mimes,
});

/// A directory the user authorized through `ACTION_OPEN_DOCUMENT_TREE`.
class AndroidTreeRoot {
  const AndroidTreeRoot({required this.uri, required this.name, this.path});
  factory AndroidTreeRoot.fromMap(Map<Object?, Object?> map) => AndroidTreeRoot(
    uri: map['uri']! as String,
    name: (map['name'] as String?) ?? '已授权目录',
    path: map['path'] as String?,
  );
  final String uri, name;

  /// Filesystem path when the tree is on a storage volume exposed by path
  /// (`/storage/emulated/0/Download`); null for other providers.
  final String? path;
}

/// One entry of an authorized directory.
class AndroidDocumentEntry {
  const AndroidDocumentEntry({
    required this.uri,
    required this.name,
    required this.directory,
    this.size,
    this.modifiedMillis,
    this.mime,
    this.path,
  });
  factory AndroidDocumentEntry.fromMap(Map<Object?, Object?> map) =>
      AndroidDocumentEntry(
        uri: map['uri']! as String,
        name: (map['name'] as String?) ?? '',
        directory: map['directory'] == true,
        size: (map['size'] as num?)?.toInt(),
        modifiedMillis: (map['modified'] as num?)?.toInt(),
        mime: map['mime'] as String?,
        path: map['path'] as String?,
      );
  final String uri, name;
  final bool directory;
  final int? size, modifiedMillis;
  final String? mime, path;
}

/// Every persisted directory grant.
Future<List<AndroidTreeRoot>> listAndroidTreeRoots() async =>
    ((await androidFileChannel.invokeListMethod<Object?>('listRoots')) ??
            const [])
        .map((e) => AndroidTreeRoot.fromMap(e! as Map<Object?, Object?>))
        .toList();

/// The system directory picker; the grant is persisted. Null when cancelled.
Future<AndroidTreeRoot?> pickAndroidTree() async {
  final map = await androidFileChannel.invokeMapMethod<Object?, Object?>(
    'pickTree',
  );
  return map == null ? null : AndroidTreeRoot.fromMap(map);
}

Future<void> releaseAndroidTree(String uri) =>
    androidFileChannel.invokeMethod<void>('releaseTree', {'tree': uri});

/// A removable storage volume mounted now: a USB / OTG drive or a portable
/// SD card. [path] is its mount point (`/storage/XXXX-XXXX`), [name] the
/// description the system shows for it ("U 盘", the drive's label); only
/// mounted volumes are reported, so an unplugged drive is gone from the
/// list at once.
class AndroidVolume {
  const AndroidVolume({
    required this.path,
    required this.name,
    required this.state,
    required this.removable,
  });
  factory AndroidVolume.fromMap(Map<Object?, Object?> map) {
    final path = map['path']! as String;
    final name = (map['name'] as String?)?.trim() ?? '';
    return AndroidVolume(
      path: path,
      // A volume the system gives no description keeps its mount point.
      name: name.isEmpty ? path : name,
      state: (map['state'] as String?) ?? '',
      removable: map['removable'] == true,
    );
  }
  final String path, name, state;
  final bool removable;
}

/// Every removable volume mounted now (see [AndroidVolume]). Detection
/// needs no permission; reading the files by path is the "所有文件访问权限"
/// of [androidAllFilesAccess]. A report without a mount point is dropped.
Future<List<AndroidVolume>> listAndroidVolumes() async {
  final reports =
      await androidFileChannel.invokeListMethod<Object?>('listVolumes') ??
      const [];
  return [
    for (final report in reports)
      if (report is Map<Object?, Object?> &&
          report['path'] is String &&
          (report['path'] as String).startsWith('/'))
        AndroidVolume.fromMap(report),
  ];
}

/// Android 11+ "所有文件访问权限" (`MANAGE_EXTERNAL_STORAGE`): the setting
/// the "本地文件" panel sends the user to, which unlocks the shared-storage
/// root and its first-level folders for direct file access — exactly the
/// directories the `ACTION_OPEN_DOCUMENT_TREE` picker refuses to grant.
class AndroidAllFilesAccess {
  const AndroidAllFilesAccess({
    required this.supported,
    required this.granted,
    this.root,
  });
  factory AndroidAllFilesAccess.fromMap(Map<Object?, Object?> map) =>
      AndroidAllFilesAccess(
        supported: map['supported'] == true,
        granted: map['granted'] == true,
        root: map['root'] as String?,
      );

  /// False on Android 10 and below: the setting does not exist there and
  /// the panel keeps the Storage Access Framework.
  final bool supported;

  /// `Environment.isExternalStorageManager()`.
  final bool granted;

  /// The shared-storage root the grant unlocks (`/storage/emulated/0`).
  final String? root;
}

Future<AndroidAllFilesAccess> androidAllFilesAccess() async =>
    AndroidAllFilesAccess.fromMap(
      await androidFileChannel.invokeMapMethod<Object?, Object?>(
            'allFilesAccess',
          ) ??
          const <Object?, Object?>{},
    );

/// Opens the system settings page for the permission
/// (`ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION`). The page is a
/// separate activity: the caller re-checks [androidAllFilesAccess] when the
/// app resumes. False when the device has no such page.
Future<bool> requestAndroidAllFilesAccess() async =>
    await androidFileChannel.invokeMethod<bool>('requestAllFilesAccess') ??
    false;

/// Lists an authorized directory: its root, or [parent] (a document URI).
Future<List<AndroidDocumentEntry>> listAndroidTree(
  String uri, {
  String? parent,
}) async =>
    ((await androidFileChannel.invokeListMethod<Object?>('listTree', {
              'tree': uri,
              'parent': parent,
            })) ??
            const [])
        .map((e) => AndroidDocumentEntry.fromMap(e! as Map<Object?, Object?>))
        .toList();

/// Copies a document into a private cache file for the transfer queue
/// (the Rust core reads filesystem paths). Returns (path, display name).
Future<({String path, String name})> copyAndroidDocumentToCache(
  String uri,
) async {
  final map = await androidFileChannel.invokeMapMethod<String, Object?>(
    'copyDocumentToCache',
    {'uri': uri},
  );
  return (path: map!['path']! as String, name: (map['name'] as String?) ?? '');
}

Future<String?> createAndroidTreeDirectory(
  String tree, {
  String? parent,
  required String name,
}) => androidFileChannel.invokeMethod<String>('createTreeDirectory', {
  'tree': tree,
  'parent': parent,
  'name': name,
});

Future<String?> renameAndroidTreeDocument(
  String tree, {
  required String uri,
  required String name,
}) => androidFileChannel.invokeMethod<String>('renameTreeDocument', {
  'tree': tree,
  'uri': uri,
  'name': name,
});

Future<void> deleteAndroidTreeDocument(String tree, String uri) =>
    androidFileChannel.invokeMethod<void>('deleteTreeDocument', {
      'tree': tree,
      'uri': uri,
    });

/// Streams [sourcePath] into a new document of an authorized directory.
/// Returns the display name the provider assigned.
Future<String> writeAndroidTreeDocument(
  String tree, {
  String? parent,
  required String sourcePath,
  required String name,
  String? mime,
}) async =>
    await androidFileChannel.invokeMethod<String>('writeTreeDocument', {
      'tree': tree,
      'parent': parent,
      'path': sourcePath,
      'name': name,
      'mime': mime,
    }) ??
    name;

/// Human-readable reason for a failed document write/open.
String androidFileError(PlatformException error) => switch (error.code) {
  'no_handler' => '没有可打开此类型文件的应用',
  'unsupported' => '此设备没有可用的文件保存位置选择器',
  'outside_paths' => '文件不在可共享的目录内',
  'missing' => '临时文件已不可用',
  'busy' => '文件保存位置选择器已打开',
  'refused' => '目标目录不允许此操作',
  'read_failed' => '无法读取所选文档',
  'list_failed' => '无法读取所选目录',
  _ => error.message ?? '系统文件操作失败',
};
