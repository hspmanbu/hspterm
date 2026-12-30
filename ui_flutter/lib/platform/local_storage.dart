import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../prototype/model.dart' show DemoFile;
import '../workbench/file_kinds.dart';
import '../workbench/file_size.dart';
import '../workbench/local_file_actions.dart';
import 'android_file.dart';
import 'desktop_places.dart';

/// Where the "本地文件" panel may browse: on Android the app's own storage,
/// the whole shared storage (Android 11+ "所有文件访问权限", read by path),
/// a removable volume (a USB / OTG drive or an SD card, `/storage/XXXX-XXXX`,
/// read by path under the same grant), and the directories the user
/// authorized through the Storage Access Framework
/// (`ACTION_OPEN_DOCUMENT_TREE`, persisted grants) — the fallback when that
/// permission is not granted, and the only way on Android 10 and below. On
/// a desktop the shell's well-known folders — [home] (主目录), [downloads],
/// [desktop], [documents] — and every mounted drive letter ([drive]; a U 盘
/// among them), beside the app's own data directory ([app]).
enum LocalRootKind {
  app,
  storage,
  tree,
  volume,
  home,
  downloads,
  desktop,
  documents,
  drive,
}

class LocalRoot {
  const LocalRoot({
    required this.id,
    required this.name,
    required this.kind,
    this.uri,
    this.path,
    this.removable = false,
  });
  final String id, name;
  final LocalRootKind kind;

  /// The tree grant (`content://…/tree/…`) for [LocalRootKind.tree].
  final String? uri;

  /// Filesystem path: always for the app root, the shared-storage root and a
  /// removable volume; for a tree only when the provider exposes its volume
  /// by path (internal/shared storage). A drive root spells its letter
  /// (`C:`); [LocalDirectory.path] completes it.
  final String? path;

  /// A [LocalRootKind.drive] on removable media (a USB stick, an SD card).
  final bool removable;
}

/// Android 11+ "所有文件访问权限" as far as the panel is concerned.
class AllFilesAccess {
  const AllFilesAccess({
    required this.supported,
    required this.granted,
    this.root,
  });

  /// Nothing to offer: other platforms, and Android 10 and below where the
  /// setting does not exist (the panel keeps its SAF trees there).
  static const none = AllFilesAccess(supported: false, granted: false);

  /// Whether the system settings page for the permission exists.
  final bool supported;

  /// Whether the user turned it on; [LocalStorageBackend.roots] then
  /// includes the shared-storage root.
  final bool granted;

  /// The shared-storage root the grant unlocks (`/storage/emulated/0`).
  final String? root;
}

/// One entry of a local directory. [path] is the filesystem path when the
/// entry maps to one; [uri] the tree-scoped document URI of a SAF entry.
class LocalEntry {
  const LocalEntry({
    required this.name,
    required this.directory,
    this.path,
    this.uri,
    this.size,
    this.modifiedMillis,
    this.mime,
  });
  final String name;
  final bool directory;
  final String? path, uri, mime;
  final int? size, modifiedMillis;

  /// Row model of the shared file list (the SFTP panel's `DemoFile`), so
  /// the local panel reuses its columns, icons and sort semantics.
  DemoFile toDemoFile() {
    final modified = modifiedMillis == null
        ? '—'
        : DateTime.fromMillisecondsSinceEpoch(modifiedMillis!)
              .toLocal()
              .toString()
              .substring(0, 16);
    return DemoFile(
      path ?? uri ?? name,
      name,
      folder: directory,
      size: directory ? '—' : remoteFileSize(size),
      kind: sftpFileKind(name, folder: directory, symlink: false),
      modified: modified,
      byteSize: size,
      modifiedEpoch: modifiedMillis == null ? null : modifiedMillis! ~/ 1000,
    );
  }
}

/// The directory the panel shows: a root plus the relative path inside it.
class LocalDirectory {
  const LocalDirectory(this.root, this.relative, {this.parentUri});
  final LocalRoot root;
  final String relative;

  /// Document URI of this directory inside the tree (null at the tree root).
  final String? parentUri;

  /// Breadcrumb path: `/<root name>/<relative>`; a drive reads the way the
  /// system spells it (`C:/Users`).
  String get displayPath {
    if (root.kind == LocalRootKind.drive) {
      return relative.isEmpty ? '${root.name}/' : '${root.name}/$relative';
    }
    return relative.isEmpty ? '/${root.name}' : '/${root.name}/$relative';
  }

  /// Filesystem path, when the whole chain maps to one. A drive root is a
  /// letter (`C:`), which on its own would name the drive's current
  /// directory rather than its root: the root is `C:/`.
  String? get path {
    final base = root.path;
    if (base == null) return null;
    if (relative.isNotEmpty) return '$base/$relative';
    return base.endsWith(':') ? '$base/' : base;
  }
}

/// What the panel needs from the device. The platform implementation reads
/// the app directory and — on Android 11+ with "所有文件访问权限" — the
/// shared storage with `dart:io`, and authorized trees through the
/// `hspterm/android_file` channel; the prototype uses an in-memory one.
abstract class LocalStorageBackend {
  /// The app-private root; valid after [prepare].
  LocalRoot get appRoot;
  Future<void> prepare();

  /// Android 11+ "所有文件访问权限": [AllFilesAccess.none] where it does not
  /// exist. Re-queried when the app resumes (the user may have toggled it
  /// in the system settings).
  Future<AllFilesAccess> allFilesAccess();

  /// Opens the system settings page for that permission; false when the
  /// device has none (Android 10 and below).
  Future<bool> requestAllFilesAccess();
  Future<List<LocalRoot>> roots();

  /// The removable storage volumes mounted now — a USB / OTG drive, a
  /// portable SD card (`/storage/XXXX-XXXX`) — each a root of its own kind
  /// [LocalRootKind.volume], detected whatever the permission state (best
  /// effort where the system keeps the details private); empty where none
  /// is mounted. [roots] includes them once they can be read by path (the
  /// Android 11+ grant); before that the location menu offers them as the
  /// way to the authorization.
  Future<List<LocalRoot>> volumes();

  Future<LocalRoot?> pickRoot();
  Future<void> releaseRoot(LocalRoot root);

  /// Lists [directory]; its [LocalDirectory.parentUri] names the directory
  /// document inside a tree (null at the tree root).
  Future<List<LocalEntry>> list(LocalDirectory directory);
  Future<LocalEntry?> createDirectory(LocalDirectory parent, String name);
  Future<LocalEntry?> createFile(LocalDirectory parent, String name);
  Future<LocalEntry?> rename(
    LocalDirectory parent,
    LocalEntry entry,
    String name,
  );
  Future<void> delete(LocalEntry entry);

  /// Copies [entry] into [destination] (a directory the panel shows), or
  /// moves it there with [move]. Name conflicts are the caller's check;
  /// a target that cannot take the entry throws a StateError saying why.
  Future<void> transferEntry(
    LocalEntry entry,
    LocalDirectory destination, {
    required bool move,
  });

  /// Filesystem path the Rust core reads for an upload: the entry's own
  /// when readable, else null (the caller copies it to the cache first).
  String? directPath(LocalEntry entry);

  /// Copies a URI-only document into a private cache file (uploads read
  /// filesystem paths) and returns that path.
  Future<String> copyToCache(LocalEntry entry);

  /// Opens a file with the system; a directory in the system file manager.
  /// False when the folder could not be shown anywhere.
  Future<bool> open(LocalEntry entry, {List<String>? mimes});

  /// 打开所在位置: shows the entry where it lives — a file selected in the
  /// system file manager where the platform can (Windows Explorer), else
  /// its folder; a folder in the file manager. False when the entry has no
  /// filesystem path or nothing opened.
  Future<bool> reveal(LocalEntry entry);

  /// Streams a local file into a new document through the system picker
  /// ("保存到…"). False when cancelled.
  Future<bool> saveAs(LocalEntry entry);
}

/// In-memory prototype storage: no filesystem, no channel.
class MemoryLocalStorage implements LocalStorageBackend {
  MemoryLocalStorage() {
    for (final root in [
      LocalRoot(id: 'app', name: '应用内部存储', kind: LocalRootKind.app),
      LocalRoot(id: 'demo', name: '手机内部存储/Download', kind: LocalRootKind.tree),
    ]) {
      _roots.add(root);
      _entries['${root.id}/'] = [
        LocalEntry(name: 'Documents', directory: true),
        LocalEntry(
          name: 'backup-2026-12-11.tar',
          directory: false,
          size: 734003200,
          modifiedMillis: 1765400000000,
        ),
        LocalEntry(
          name: 'notes.txt',
          directory: false,
          size: 1821,
          modifiedMillis: 1765300000000,
          mime: 'text/plain',
        ),
        LocalEntry(
          name: 'photo.jpg',
          directory: false,
          size: 204800,
          modifiedMillis: 1765200000000,
          mime: 'image/jpeg',
        ),
      ];
    }
  }
  final _roots = <LocalRoot>[];
  final _entries = <String, List<LocalEntry>>{};

  /// The removable volumes the prototype reports as mounted; a test plugs a
  /// drive in by adding one and pulls it out by clearing the list.
  List<LocalRoot> mountedVolumes = const [];
  @override
  LocalRoot get appRoot => _roots.first;
  @override
  Future<void> prepare() async {}
  @override
  Future<AllFilesAccess> allFilesAccess() async => AllFilesAccess.none;
  @override
  Future<bool> requestAllFilesAccess() async => false;
  @override
  Future<List<LocalRoot>> roots() async => List.unmodifiable(_roots);
  @override
  Future<List<LocalRoot>> volumes() async => List.unmodifiable(mountedVolumes);
  @override
  Future<LocalRoot?> pickRoot() async => null;
  @override
  Future<void> releaseRoot(LocalRoot root) async =>
      _roots.removeWhere((r) => r.id == root.id);
  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async =>
      List.unmodifiable(
        _entries['${directory.root.id}/${directory.relative}'] ?? const [],
      );
  @override
  Future<LocalEntry?> createDirectory(
    LocalDirectory parent,
    String name,
  ) async {
    final entry = LocalEntry(name: name, directory: true);
    (_entries['${parent.root.id}/${parent.relative}'] ??= []).add(entry);
    _entries['${parent.root.id}/${parent.relative}/$name'] = [];
    return entry;
  }

  @override
  Future<LocalEntry?> rename(
    LocalDirectory parent,
    LocalEntry entry,
    String name,
  ) async {
    final list = _entries['${parent.root.id}/${parent.relative}'];
    if (list == null) return null;
    final index = list.indexWhere((e) => e.name == entry.name);
    if (index < 0) return null;
    final renamed = LocalEntry(
      name: name,
      directory: entry.directory,
      size: entry.size,
      mime: entry.mime,
    );
    list[index] = renamed;
    final moved = _entries.remove(
      '${parent.root.id}/${parent.relative}/${entry.name}',
    );
    if (moved != null) {
      _entries['${parent.root.id}/${parent.relative}/$name'] = moved;
    }
    return renamed;
  }

  @override
  Future<LocalEntry?> createFile(LocalDirectory parent, String name) async {
    final list = _entries.putIfAbsent(
      '${parent.root.id}/${parent.relative}',
      () => [],
    );
    if (list.any((e) => e.name == name)) throw StateError('“$name”已存在');
    final entry = LocalEntry(
      name: name,
      directory: false,
      size: 0,
      modifiedMillis: DateTime.now().millisecondsSinceEpoch,
    );
    list.add(entry);
    return entry;
  }

  @override
  Future<void> transferEntry(
    LocalEntry entry,
    LocalDirectory destination, {
    required bool move,
  }) async {
    if ((_entries['${destination.root.id}/${destination.relative}'] ?? const [])
        .any((e) => e.name == entry.name)) {
      throw StateError('目标已存在“${entry.name}”');
    }
    _copyInto(entry, destination);
    if (move) _detach(entry);
  }

  /// Removes exactly [entry] — the one in its original list, found by
  /// identity — and a folder's children, leaving a copy of the same name
  /// elsewhere alone (unlike the demo [delete], which goes by name).
  void _detach(LocalEntry entry) {
    for (final item in _entries.entries) {
      if (item.value.remove(entry)) {
        _entries.remove('${item.key}/${entry.name}');
        return;
      }
    }
  }

  /// Copies [entry] (a folder with its contents) under [destination].
  void _copyInto(LocalEntry entry, LocalDirectory destination) {
    _entries
        .putIfAbsent('${destination.root.id}/${destination.relative}', () => [])
        .add(
          LocalEntry(
            name: entry.name,
            directory: entry.directory,
            size: entry.size,
            modifiedMillis: entry.modifiedMillis,
            mime: entry.mime,
            path: entry.path,
            uri: entry.uri,
          ),
        );
    if (!entry.directory) return;
    final inside = LocalDirectory(
      destination.root,
      [destination.relative, entry.name].where((s) => s.isNotEmpty).join('/'),
    );
    for (final child in _childrenOf(entry)) {
      _copyInto(child, inside);
    }
  }

  /// The entries listed inside the folder [entry] (by identity).
  List<LocalEntry> _childrenOf(LocalEntry entry) {
    for (final item in _entries.entries) {
      if (item.value.contains(entry)) {
        return List.of(_entries['${item.key}/${entry.name}'] ?? const []);
      }
    }
    return const [];
  }

  @override
  Future<void> delete(LocalEntry entry) async {
    for (final list in _entries.values) {
      list.removeWhere((e) => identical(e, entry) || e.name == entry.name);
    }
    _entries.removeWhere((key, _) => key.endsWith('/${entry.name}'));
  }

  /// A pseudo path: the prototype never uploads, it only queues a task.
  @override
  String? directPath(LocalEntry entry) => entry.path ?? '/模拟/${entry.name}';
  @override
  Future<String> copyToCache(LocalEntry entry) async =>
      throw UnsupportedError('原型没有本机文件');
  @override
  Future<bool> open(LocalEntry entry, {List<String>? mimes}) async => true;
  @override
  Future<bool> reveal(LocalEntry entry) async => true;
  @override
  Future<bool> saveAs(LocalEntry entry) async => false;
}

/// The device: the app's own directory through `dart:io`, the shared
/// storage through `dart:io` as well on Android 11+ with "所有文件访问权限"
/// (the root and its first-level folders, which the SAF picker refuses to
/// grant), and authorized trees through the Storage Access Framework.
class PlatformLocalStorage implements LocalStorageBackend {
  PlatformLocalStorage({this.places = const PlatformDesktopPlaces()});
  LocalRoot? _appRoot;
  @override
  LocalRoot get appRoot => _appRoot ?? (throw StateError('本地存储尚未初始化'));

  /// The desktop's well-known folders and drive letters (see
  /// [DesktopPlaces]); never asked on Android.
  final DesktopPlaces places;

  /// `<app support>/HSPTerm`: where "下载到本地文件" lands and what the
  /// app root shows. Created by [prepare].
  static const appDirectoryName = 'HSPTerm';

  /// Root id and name of the shared storage under "所有文件访问权限".
  /// "手机内部存储" tells it apart from the app's own storage at a glance.
  static const storageRootId = 'storage';
  static const storageRootName = '手机内部存储';

  /// Root id prefix of a removable volume (`volume:/storage/XXXX-XXXX`): the
  /// id is its path, which is also what the Kotlin side reports.
  static const volumeRootIdPrefix = 'volume:';

  /// Name of the cache subdirectory uploads of URI-only documents copy
  /// through (`<cache>/local-upload`); cleared at every start.
  static const uploadCacheName = 'local-upload';

  /// path_provider's application support directory; without the plugin
  /// (host tests) the system temp directory stands in.
  static Future<Directory> _supportDirectory() async {
    try {
      return await getApplicationSupportDirectory();
    } on MissingPluginException {
      return Directory.systemTemp;
    }
  }

  /// The upload cache of the running device (the Kotlin side copies into
  /// `<cacheDir>/local-upload` as well).
  static Future<Directory?> uploadCacheDirectory() async {
    try {
      return Directory(
        '${(await getTemporaryDirectory()).path}/$uploadCacheName',
      );
    } on MissingPluginException {
      return null;
    }
  }

  @override
  Future<void> prepare() async {
    final support = await _supportDirectory();
    final directory = Directory('${support.path}/$appDirectoryName')
      ..createSync(recursive: true);
    _appRoot = LocalRoot(
      id: 'app',
      // Android calls the app's own storage 应用内部存储 (beside 手机内部
      // 存储 and the U 盘); a desktop has nothing else to tell it apart
      // from, and it is the app's data directory there.
      name: androidSafSupported ? '应用内部存储' : '应用数据目录',
      kind: LocalRootKind.app,
      path: directory.path,
    );
    // Cache copies of last run's uploads: their tasks are gone or ended.
    final cache = await uploadCacheDirectory();
    if (cache != null && cache.existsSync()) {
      for (final stale in cache.listSync()) {
        try {
          stale.deleteSync(recursive: true);
        } on FileSystemException {
          // The system may already have reclaimed it.
        }
      }
    }
  }

  @override
  Future<AllFilesAccess> allFilesAccess() async {
    if (!androidSafSupported) return AllFilesAccess.none;
    final state = await androidAllFilesAccess();
    return AllFilesAccess(
      supported: state.supported,
      granted: state.granted,
      root: state.root,
    );
  }

  @override
  Future<bool> requestAllFilesAccess() async {
    if (!androidSafSupported) return false;
    return requestAndroidAllFilesAccess();
  }

  /// The shared-storage root "所有文件访问权限" unlocks, read by path.
  LocalRoot _storageRoot(String? path) => LocalRoot(
    id: storageRootId,
    name: storageRootName,
    kind: LocalRootKind.storage,
    path: path ?? '/storage/emulated/0',
  );

  /// With the permission granted, the shared-storage root covers every
  /// shared-storage tree the user may have authorized before, so the SAF
  /// trees step aside (their grants stay on record and return once the
  /// permission is turned off). Without it, they are the way in. The
  /// removable volumes ([volumes]) are roots of their own and are added by
  /// the controller when they can be read by path (the grant).
  @override
  Future<List<LocalRoot>> roots() async {
    if (_appRoot == null) await prepare();
    if (!androidSafSupported) return _desktopRoots();
    final access = await allFilesAccess();
    final result = <LocalRoot>[appRoot];
    if (access.granted) {
      result.add(_storageRoot(access.root));
      return result;
    }
    for (final tree in await listAndroidTreeRoots()) {
      result.add(
        LocalRoot(
          id: tree.uri,
          name: tree.name,
          kind: LocalRootKind.tree,
          uri: tree.uri,
          path: tree.path,
        ),
      );
    }
    return result;
  }

  /// Desktop: the shell's well-known folders (主目录, 下载, 桌面, 文档) and
  /// every mounted drive letter — a U 盘 among them, marked [LocalRoot.removable]
  /// — then the app's own data directory last. Enumerated afresh on every
  /// call: a drive plugged in or pulled out shows up at the next refresh. A
  /// failed enumeration leaves the app root alone.
  Future<List<LocalRoot>> _desktopRoots() async {
    final result = <LocalRoot>[];
    try {
      for (final place in await places.places()) {
        result.add(
          LocalRoot(
            id: place.id,
            name: place.name,
            kind: switch (place.id) {
              'home' => LocalRootKind.home,
              'downloads' => LocalRootKind.downloads,
              'desktop' => LocalRootKind.desktop,
              _ => LocalRootKind.documents,
            },
            path: place.path,
          ),
        );
      }
      for (final drive in await places.drives()) {
        result.add(
          LocalRoot(
            id: '$driveRootIdPrefix${drive.path}',
            name: drive.path,
            kind: LocalRootKind.drive,
            path: drive.path,
            removable: drive.removable,
          ),
        );
      }
    } on Object {
      // The shell's enumeration is a convenience; the app root remains.
    }
    result.add(appRoot);
    return result;
  }

  /// Root id prefix of a desktop drive letter (`drive:C:`).
  static const driveRootIdPrefix = 'drive:';

  @override
  Future<LocalRoot?> pickRoot() async {
    if (!androidSafSupported) return null;
    final tree = await pickAndroidTree();
    if (tree == null) return null;
    return LocalRoot(
      id: tree.uri,
      name: tree.name,
      kind: LocalRootKind.tree,
      uri: tree.uri,
      path: tree.path,
    );
  }

  /// The removable volumes the Kotlin side finds mounted now (`/storage/
  /// XXXX-XXXX` with the name the system gives it), whatever the grant: the
  /// controller decides whether they can be browsed by path (see
  /// [LocalStorageBackend.volumes]). Other platforms have none.
  @override
  Future<List<LocalRoot>> volumes() async {
    if (!androidSafSupported) return const [];
    final volumes = await listAndroidVolumes();
    return [
      for (final volume in volumes)
        LocalRoot(
          id: '$volumeRootIdPrefix${volume.path}',
          name: volume.name,
          kind: LocalRootKind.volume,
          path: volume.path,
        ),
    ];
  }

  @override
  Future<void> releaseRoot(LocalRoot root) async {
    final uri = root.uri;
    if (uri != null && androidSafSupported) await releaseAndroidTree(uri);
  }

  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async {
    final tree = directory.root.uri;
    if (tree != null && androidSafSupported) {
      final entries = await listAndroidTree(tree, parent: directory.parentUri);
      return [
        for (final e in entries)
          LocalEntry(
            name: e.name,
            directory: e.directory,
            uri: e.uri,
            path: e.path,
            size: e.size,
            modifiedMillis: e.modifiedMillis,
            mime: e.mime,
          ),
      ];
    }
    final path = directory.path;
    if (path == null) throw StateError('此目录只能通过已授权的目录浏览');
    if (!Directory(path).existsSync()) throw StateError('目录已不存在');
    final result = <LocalEntry>[];
    for (final entity in Directory(path).listSync(followLinks: false)) {
      final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      try {
        if (entity is Directory) {
          result.add(
            LocalEntry(name: name, directory: true, path: entity.path),
          );
        } else if (entity is File) {
          final stat = entity.statSync();
          result.add(
            LocalEntry(
              name: name,
              directory: false,
              path: entity.path,
              size: stat.size,
              modifiedMillis: stat.modified.millisecondsSinceEpoch,
            ),
          );
        }
      } on FileSystemException {
        // Vanished between listing and stat: not shown this round.
      }
    }
    return result;
  }

  @override
  Future<LocalEntry?> createDirectory(
    LocalDirectory parent,
    String name,
  ) async {
    final tree = parent.root.uri;
    if (tree != null && androidSafSupported) {
      final uri = await createAndroidTreeDirectory(
        tree,
        parent: parent.parentUri,
        name: name,
      );
      return uri == null
          ? null
          : LocalEntry(name: name, directory: true, uri: uri);
    }
    final path = parent.path;
    if (path == null) return null;
    final directory = Directory('$path/$name')..createSync();
    return LocalEntry(name: name, directory: true, path: directory.path);
  }

  @override
  Future<LocalEntry?> createFile(LocalDirectory parent, String name) async {
    final tree = parent.root.uri;
    if (tree != null && androidSafSupported) {
      // A SAF directory takes new documents only as a stream: an empty
      // cache file is the source.
      final empty = File(
        '${Directory.systemTemp.createTempSync('hspterm-new-').path}/$name',
      )..writeAsStringSync('');
      try {
        await writeAndroidTreeDocument(
          tree,
          parent: parent.parentUri,
          sourcePath: empty.path,
          name: name,
          mime: 'text/plain',
        );
        // The provider's display name comes back, not a document URI; the
        // listing that follows shows the new document.
        return LocalEntry(name: name, directory: false, uri: null);
      } on PlatformException catch (error) {
        throw StateError(androidFileError(error));
      } finally {
        try {
          empty.parent.deleteSync(recursive: true);
        } on FileSystemException {
          // The system cleans the cache.
        }
      }
    }
    final path = parent.path;
    if (path == null) return null;
    final file = File('$path/$name');
    try {
      file.createSync(exclusive: true);
    } on FileSystemException catch (error) {
      throw StateError(
        error.osError?.errorCode == 17 ? '“$name”已存在' : '无法新建文件：$error',
      );
    }
    return LocalEntry(
      name: name,
      directory: false,
      path: file.path,
      size: 0,
      modifiedMillis: DateTime.now().millisecondsSinceEpoch,
    );
  }

  @override
  Future<void> transferEntry(
    LocalEntry entry,
    LocalDirectory destination, {
    required bool move,
  }) async {
    final tree = destination.root.uri;
    if (tree != null && androidSafSupported) {
      // Into an authorized directory: the provider streams a readable file
      // in; folders cannot be written whole through the tree API.
      if (entry.directory) {
        throw StateError('文件夹“${entry.name}”无法放入授权目录；请选择应用内部存储或手机内部存储');
      }
      final source = directPath(entry) ?? await copyToCache(entry);
      final temporary = directPath(entry) == null;
      try {
        await writeAndroidTreeDocument(
          tree,
          parent: destination.parentUri,
          sourcePath: source,
          name: entry.name,
          mime: entry.mime,
        );
      } on PlatformException catch (error) {
        throw StateError(androidFileError(error));
      } finally {
        if (temporary) _deleteQuietly(source);
      }
      if (move) await delete(entry);
      return;
    }
    final target = destination.path == null
        ? null
        : '${destination.path}/${entry.name}';
    if (target == null) {
      throw StateError('此目录只能通过系统授权访问，无法粘贴到这里');
    }
    if (FileSystemEntity.typeSync(target) != FileSystemEntityType.notFound) {
      throw StateError('目标已存在“${entry.name}”');
    }
    // A document the app cannot read by path (scoped storage) goes through
    // a cache copy of its URI.
    final readable = directPath(entry);
    if (readable == null) {
      if (entry.directory) {
        throw StateError('文件夹“${entry.name}”只能通过授权目录读取，无法整体复制；请进入后选择文件');
      }
      final cached = await copyToCache(entry);
      try {
        await File(cached).copy(target);
      } finally {
        _deleteQuietly(cached);
      }
      if (move) await delete(entry);
      return;
    }
    if (entry.directory) {
      await _copyTree(Directory(readable), Directory(target));
      if (move) Directory(readable).deleteSync(recursive: true);
      return;
    }
    if (move) {
      try {
        await File(readable).rename(target);
        return;
      } on FileSystemException {
        // Another volume: copy, then drop the source.
      }
    }
    await File(readable).copy(target);
    if (move) File(readable).deleteSync();
  }

  static Future<void> _copyTree(Directory source, Directory target) async {
    await target.create(recursive: true);
    await for (final entity in source.list(followLinks: false)) {
      final name = entity.uri.pathSegments.where((s) => s.isNotEmpty).last;
      if (entity is Directory) {
        await _copyTree(entity, Directory('${target.path}/$name'));
      } else if (entity is File) {
        await entity.copy('${target.path}/$name');
      }
    }
  }

  static void _deleteQuietly(String path) {
    try {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // The system cleans the cache.
    }
  }

  @override
  Future<LocalEntry?> rename(
    LocalDirectory parent,
    LocalEntry entry,
    String name,
  ) async {
    final tree = parent.root.uri, uri = entry.uri;
    if (tree != null && uri != null && androidSafSupported) {
      final renamed = await renameAndroidTreeDocument(
        tree,
        uri: uri,
        name: name,
      );
      return renamed == null
          ? null
          : LocalEntry(name: name, directory: entry.directory, uri: renamed);
    }
    final path = entry.path;
    if (path == null) return null;
    final target = '${File(path).parent.path}/$name';
    entry.directory
        ? Directory(path).renameSync(target)
        : File(path).renameSync(target);
    return LocalEntry(name: name, directory: entry.directory, path: target);
  }

  @override
  Future<void> delete(LocalEntry entry) async {
    final uri = entry.uri;
    if (uri != null && androidSafSupported) {
      await deleteAndroidTreeDocument(treeOf(uri), uri);
      return;
    }
    final path = entry.path;
    if (path == null) throw StateError('此项目无法删除');
    if (entry.directory) {
      Directory(path).deleteSync(recursive: true);
    } else {
      File(path).deleteSync();
    }
  }

  /// The tree grant a tree-scoped document URI belongs to
  /// (`content://…/tree/<id>/document/<id>` → `content://…/tree/<id>`).
  static String treeOf(String documentUri) {
    // Cut by text: re-encoding through Uri would spell `primary%3ADownload`
    // as `primary:Download`; the provider accepts both, the grant list
    // only ever shows the former.
    final tree = documentUri.indexOf('/tree/');
    final cut = documentUri.indexOf('/document/');
    return tree >= 0 && cut > tree
        ? documentUri.substring(0, cut)
        : documentUri;
  }

  @override
  String? directPath(LocalEntry entry) {
    final path = entry.path;
    if (path == null) return null;
    try {
      if (entry.directory) {
        Directory(path).listSync();
      } else {
        File(path).openSync().closeSync();
      }
      return path;
    } on FileSystemException {
      // Scoped storage: a grant on the tree does not always open the file
      // by path; the cache copy then reads the document URI instead.
      return null;
    }
  }

  @override
  Future<String> copyToCache(LocalEntry entry) async {
    final uri = entry.uri;
    if (uri == null) throw StateError('无法读取此文件');
    return (await copyAndroidDocumentToCache(uri)).path;
  }

  @override
  Future<bool> open(LocalEntry entry, {List<String>? mimes}) async {
    if (!androidSafSupported) return openWithSystemLauncher(entry);
    try {
      if (entry.directory) {
        final uri = entry.uri;
        if (uri != null) {
          await viewAndroidDocument(
            uri,
            name: entry.name,
            mime: 'vnd.android.document/directory',
          );
          return true;
        }
        final path = entry.path;
        return path != null && await viewAndroidDirectory(path);
      }
      final uri = entry.uri;
      if (uri != null) {
        await viewAndroidDocument(uri, name: entry.name, mimes: mimes);
      } else {
        await viewAndroidFile(entry.path!, mimes: mimes);
      }
      return true;
    } on PlatformException catch (error) {
      throw StateError(androidFileError(error));
    }
  }

  @override
  Future<bool> saveAs(LocalEntry entry) async {
    if (!androidSafSupported) return false;
    final path = entry.path ?? await copyToCache(entry);
    try {
      final uri = await createAndroidDocument(
        suggestedName: entry.name,
        mimeType: entry.mime ?? 'application/octet-stream',
      );
      if (uri == null) return false;
      await copyAndroidDocument(uri, path);
      return true;
    } on PlatformException catch (error) {
      throw StateError(androidFileError(error));
    }
  }

  @override
  Future<bool> reveal(LocalEntry entry) async {
    // A folder is shown the way 打开 shows it.
    if (entry.directory) return open(entry);
    final path = entry.path;
    if (path == null) return false;
    if (!androidSafSupported) return revealLocalFile(path);
    // Android: no file manager selects a file; its folder on the shared
    // storage is the nearest (an app-private one is invisible to every
    // file manager, and the panel reports that).
    try {
      return await viewAndroidDirectory(File(path).parent.path);
    } on PlatformException catch (error) {
      throw StateError(androidFileError(error));
    }
  }

  static Future<bool> openWithSystemLauncher(LocalEntry entry) async {
    final path = entry.path;
    if (path == null) return false;
    return openLocalUri(localFileUri(path, directory: entry.directory));
  }
}
