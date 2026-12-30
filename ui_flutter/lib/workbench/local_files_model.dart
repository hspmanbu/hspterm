import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show SnackBarAction;

import '../app_notice.dart';
import '../platform/android_file.dart' show androidSafSupported;
import 'local_file_actions.dart';
import '../platform/local_storage.dart';
import '../platform/touch_shell.dart' show touchShell;
import '../prototype/model.dart';
import '../run_log.dart';
import '../src/rust/transfers.dart' as jobs;
import 'local_directory_memory.dart';
import 'local_location_memory.dart';

/// Identity of a transfer task once it stopped running, for the upload cache
/// cleanup: [finished] tasks never read their local source again.
typedef TransferEnded = ({String id, bool finished});

/// Opens a local directory with the system (the injectable of a download
/// watch; the product passes [openLocalUri]).
typedef LocalDirectoryOpener = Future<bool> Function(
  Uri uri, {
  bool? directory,
});

/// Outcome of a local paste: how many entries landed, which names the
/// directory already had (skipped, never overwritten) and which failed.
typedef LocalPasteResult = ({
  int pasted,
  List<String> skipped,
  List<String> failed,
});

/// A paste that moved or copied some entries and failed on others; the
/// panel reports [result] alongside the first [message].
class LocalPasteFailure implements Exception {
  const LocalPasteFailure(this.result, this.message);
  final LocalPasteResult result;
  final String message;

  @override
  String toString() => message;
}

/// What the SFTP list copied (or cut), for the 本地文件 panel's 粘贴: the
/// remote files by the row model, frozen with the session and generation
/// they were read under. Pasting downloads them into the local directory
/// shown — a cut downloads a copy like a paste does; nothing on the server
/// is removed. The most recent copy wins: [LocalFilesController.copyEntries]
/// drops it, [LocalFilesController.setRemoteClipboard] drops the local one.
class RemotePanelClipboard {
  RemotePanelClipboard({
    required this.sessionId,
    required this.sourcePath,
    required this.generation,
    required List<DemoFile> files,
  }) : files = List.unmodifiable(files);
  final String sessionId, sourcePath;
  final int generation;
  final List<DemoFile> files;
}

/// Browsing state of the "本地文件" panel: on a desktop the shell's
/// well-known folders and drive letters plus the app's own directory, on
/// Android the app's own storage, the shared storage under Android 11+
/// "所有文件访问权限" and the SAF directory grants; the current directory
/// and its listing, the navigation history, the directories opened lately,
/// and the cache copies uploads of URI-only documents go through. The panel
/// renders it with the SFTP list's own row model.
///
/// Nothing here connects anything or touches a remote; the panel feeds the
/// resolved local paths to the workbench's transfer queue, and watches the
/// download tasks the SFTP list queued into a local directory for their
/// completion notice (see [watchDownloads]).
class LocalFilesController extends ChangeNotifier {
  LocalFilesController({
    required this.backend,
    this.prepare = true,
    this.locationMemory,
    this.recentMemory,
    this.sendTargetMemory,
  });
  final LocalStorageBackend backend;

  /// Where the last location is kept across runs (null: this controller
  /// remembers nothing — the download-location picker browses on its
  /// own). [start] opens the remembered place when it still exists and
  /// falls back to the app root with [fallbackNotice] when it does not.
  final LocalLocationMemory? locationMemory;

  /// The directories opened lately (desktop), kept across runs; null keeps
  /// none — the download-location picker's second controller and the
  /// prototype.
  final LocalRecentMemory? recentMemory;

  /// Where "发送到 SFTP…" last sent to, per host; null remembers nothing.
  final LocalSendTargetMemory? sendTargetMemory;

  /// Whether [start] runs the backend's [LocalStorageBackend.prepare]. A
  /// second controller over the same backend (the download-location picker)
  /// leaves it to the first: preparing again would clear the upload cache
  /// copies in-flight tasks still read.
  final bool prepare;

  List<LocalRoot> roots = const [];

  /// The removable volumes mounted now (USB / OTG drives, SD cards), as last
  /// enumerated — whatever the permission state, so the location menu can
  /// show them as the way to the authorization before the grant. They are
  /// roots of their own (browsable by path) once [storageAvailable] holds;
  /// an unplugged drive leaves this list at the next enumeration.
  List<LocalRoot> volumes = const [];
  LocalDirectory? directory;
  List<LocalEntry> entries = const [];
  bool loading = false, ready = false;
  String? error;

  /// Set when the panel could not return to the place it last stood on
  /// (a drive pulled out, an authorization revoked, a folder deleted) and
  /// fell back; the panel shows it once and clears it.
  String? fallbackNotice;
  final back = <LocalDirectory>[];
  final forward = <LocalDirectory>[];

  /// Android 11+ "所有文件访问权限" as last queried; [AllFilesAccess.none]
  /// until [refreshRoots] ran and wherever the setting does not exist.
  AllFilesAccess access = AllFilesAccess.none;

  /// Document URI of every tree directory visited (by root and relative
  /// path): a SAF child query needs the parent's document, not its path.
  final _directoryUris = <String, String>{};

  /// Cache copies made for uploads, by local path until the queue accepts
  /// them, then by task id until the task finished.
  final _untrackedCopies = <String, String>{};
  final _uploadCopies = <String, String>{};
  Future<void>? _preparing;
  int _request = 0;

  /// Resolves the app root, clears last run's upload cache and loads the
  /// roots; [openPath] reveals a filesystem path (a download's folder) —
  /// a path no root contains leaves the panel where it would otherwise
  /// start. Within a run the panel reopens where it stood ([directory] is
  /// kept); after a restart it returns to the location remembered on this
  /// device when that place still exists, otherwise to the app root.
  Future<void> start({String? openPath}) async {
    await _ensurePrepared();
    await refreshRoots();
    await _loadRecents();
    if (openPath != null && await revealPath(openPath)) return;
    if (directory != null) return;
    if (!await _restoreLocation() && directory?.root.id != backend.appRoot.id) {
      await navigate(LocalDirectory(backend.appRoot, ''));
    }
  }

  /// The directories opened lately (desktop, see [recentMemory]): newest
  /// first, only those whose root the device has now — a U 盘 pulled out
  /// takes its directories out of the list until it is back.
  List<RememberedLocalLocation> get recentLocations => [
    for (final recent in recents)
      if (roots.any((root) => root.id == recent.rootId)) recent,
  ];

  List<RememberedLocalLocation> recents = const [];

  Future<void> _loadRecents() async {
    final memory = recentMemory;
    if (memory == null) return;
    try {
      recents = List.unmodifiable(await memory.load());
    } on Object {
      // Convenience only.
    }
  }

  /// Every directory shown this run on a desktop goes to the front of the
  /// list, once; a place that is already a root of the menu (the well-known
  /// folders, a drive) is not repeated there.
  void _recordRecent(LocalDirectory shown) {
    if (recentMemory == null || androidSafSupported || shown.relative.isEmpty) {
      return;
    }
    final next = <RememberedLocalLocation>[
      RememberedLocalLocation(
        rootId: shown.root.id,
        name: shown.root.name,
        relative: shown.relative,
      ),
      for (final recent in recents)
        if (recent.rootId != shown.root.id || recent.relative != shown.relative)
          recent,
    ];
    if (next.length > LocalRecentMemory.limit) {
      next.removeRange(LocalRecentMemory.limit, next.length);
    }
    if (_sameRecents(next, recents)) return;
    recents = List.unmodifiable(next);
    unawaited(recentMemory!.save(recents).catchError((Object _) {}));
    _notify();
  }

  static bool _sameRecents(
    List<RememberedLocalLocation> a,
    List<RememberedLocalLocation> b,
  ) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  /// Opens a directory from the 最近打开 list; false when its root is gone
  /// (the listing itself reports a deleted folder through the error banner).
  Future<bool> openRecent(RememberedLocalLocation recent) async {
    LocalRoot? root;
    for (final candidate in roots) {
      if (candidate.id == recent.rootId) root = candidate;
    }
    if (root == null) return false;
    return navigate(LocalDirectory(root, recent.relative));
  }

  /// Where "发送到 SFTP…" last sent to on [hostId], if remembered.
  Future<String?> rememberedSendTarget(String hostId) async {
    final memory = sendTargetMemory;
    if (memory == null) return null;
    try {
      return await memory.load(hostId);
    } on Object {
      return null;
    }
  }

  /// Remembers [directory] as the next picker's start for [hostId]; a
  /// failed write loses the convenience and nothing else.
  void rememberSendTarget(String hostId, String directory) {
    final memory = sendTargetMemory;
    if (memory == null) return;
    unawaited(memory.save(hostId, directory).catchError((Object _) {}));
  }

  /// Opens the location remembered on this device. False when nothing was
  /// remembered or the place is gone — a drive pulled out, an authorized
  /// folder revoked, the storage permission turned off, the folder deleted
  /// — in which case the panel stands on the nearest place that still
  /// exists (the root, else wherever the caller takes it) and
  /// [fallbackNotice] names what happened.
  Future<bool> _restoreLocation() async {
    final memory = locationMemory;
    if (memory == null) return false;
    RememberedLocalLocation? remembered;
    try {
      remembered = await memory.load();
    } on Object {
      // Convenience only; the app root is the start.
      return false;
    }
    final target = remembered;
    if (target == null) return false;
    LocalRoot? root;
    for (final candidate in roots) {
      if (candidate.id == target.rootId) root = candidate;
    }
    // A volume without the grant is listed by the device but not
    // browsable; restoring onto it would only hit the authorization.
    if (root == null || needsStorageAccess(root)) {
      fallbackNotice = '上次的位置「${target.name}」已不可用，已回到${backend.appRoot.name}';
      return false;
    }
    // Inside an authorized tree a sub-directory lists through its own
    // document; one that cannot be walked down to any more would list
    // the tree's root under the remembered path's name.
    if (root.uri != null && target.relative.isNotEmpty) {
      String? document;
      try {
        document = await _documentUriOf(LocalDirectory(root, target.relative));
      } on Object {
        document = null;
      }
      if (document == null) {
        if (await navigate(LocalDirectory(root, ''))) {
          fallbackNotice = '上次的目录已不存在，已回到「${root.name}」';
          return true;
        }
        error = null;
        fallbackNotice = '上次的位置「${target.name}」已不可用，已回到${backend.appRoot.name}';
        return false;
      }
    }
    if (await navigate(LocalDirectory(root, target.relative))) return true;
    // The listing failed: a folder deleted since, a tree whose document
    // walked away, or a drive that left (navigate already returned the
    // panel to the app root then). Not an error to banner — the notice says it.
    error = null;
    final shown = directory;
    if (shown != null &&
        (shown.root.id != target.rootId || shown.relative != target.relative) &&
        shown.root.id == backend.appRoot.id &&
        shown.relative.isEmpty) {
      fallbackNotice = '上次的位置「${target.name}」已不可用，已回到${backend.appRoot.name}';
      return false;
    }
    if (target.relative.isNotEmpty &&
        await navigate(LocalDirectory(root, ''))) {
      fallbackNotice = '上次的目录已不存在，已回到「${root.name}」';
      return true;
    }
    error = null;
    fallbackNotice = '上次的位置「${target.name}」已不可用，已回到${backend.appRoot.name}';
    return false;
  }

  Future<void> _ensurePrepared() {
    if (ready) return Future.value();
    final pending = _preparing;
    if (pending != null) return pending;
    final future = _prepare();
    _preparing = future;
    return future;
  }

  Future<void> _prepare() async {
    try {
      if (prepare) await backend.prepare();
      ready = true;
    } finally {
      _preparing = null;
    }
  }

  Future<void> refreshRoots() async {
    await _ensurePrepared();
    try {
      access = await backend.allFilesAccess();
      final roots = await backend.roots();
      // Removable volumes come and go (a drive plugged in or pulled out):
      // enumerated afresh every time. Under the grant they are browsable
      // roots of their own; without it the menu offers them as the way to
      // the authorization (see [locations]).
      volumes = List.unmodifiable(await backend.volumes());
      this.roots = List.unmodifiable([
        ...roots,
        for (final volume in volumes)
          if (storageAvailable && !roots.any((r) => r.id == volume.id)) volume,
      ]);
      _notify();
    } catch (error) {
      _fail('无法读取本地存储位置：${describe(error)}');
    }
  }

  /// The shared-storage root "所有文件访问权限" added to [roots], if any.
  LocalRoot? get storageRoot {
    for (final root in roots) {
      if (root.kind == LocalRootKind.storage) return root;
    }
    return null;
  }

  /// What the panel's location menu lists: the app's own storage and the
  /// phone's storage, always — the latter as the entry to its authorization
  /// where it is not granted yet — then every removable volume the device
  /// has mounted (the same way in before the grant), then every authorized
  /// directory. Desktop has only the first.
  List<LocalRoot> get locations {
    final result = <LocalRoot>[];
    for (final root in roots) {
      if (root.kind != LocalRootKind.storage &&
          root.kind != LocalRootKind.volume) {
        result.add(root);
      }
    }
    if (androidSafSupported) {
      final index = result.isEmpty ? 0 : 1;
      result.insert(
        index,
        storageRoot ??
            LocalRoot(
              id: PlatformLocalStorage.storageRootId,
              name: PlatformLocalStorage.storageRootName,
              kind: LocalRootKind.storage,
              path: access.root ?? '/storage/emulated/0',
            ),
      );
      result.insertAll(index + 1, volumes);
    }
    return result;
  }

  /// Whether the phone's storage and the removable volumes can be browsed
  /// now (Android 11+ with the grant); false means the panel sends the user
  /// to the authorization first.
  bool get storageAvailable => androidSafSupported && access.granted;

  /// Whether [root] is read by path under the grant and the grant is still
  /// missing: the entry leads to the authorization, not to a listing.
  bool needsStorageAccess(LocalRoot? root) =>
      root != null &&
      (root.kind == LocalRootKind.storage ||
          root.kind == LocalRootKind.volume) &&
      !storageAvailable;

  /// "去设置": opens the system page for Android 11+ "所有文件访问权限".
  /// The page is another activity, so the grant is picked up by [resumed]
  /// when the user comes back. False when the device has no such page.
  Future<bool> requestAllFilesAccess() async {
    await _ensurePrepared();
    try {
      final opened = await backend.requestAllFilesAccess();
      if (!opened) _fail('此设备没有"所有文件访问权限"的设置页');
      return opened;
    } catch (error) {
      _fail('打开设置失败：${describe(error)}');
      return false;
    }
  }

  /// The app returned to the foreground: the user may have turned
  /// "所有文件访问权限" on (or off) in the system settings since, and a
  /// drive may have been plugged in or pulled out. A new grant opens the
  /// shared-storage root at once; a revoked one leaves no trace of it in the
  /// roots and returns a panel inside it to the app root. A volume that is
  /// gone leaves the locations, and a panel standing on it returns to the
  /// app root. Nothing happens where the setting does not exist, beyond the
  /// volumes.
  Future<void> resumed() async {
    if (!ready) return;
    if (!androidSafSupported) {
      // Desktop: a U 盘 may have been plugged in or pulled out while the
      // app was in the background — the roots are read again, and a panel
      // standing on a drive that left returns to the app root.
      await _refreshDesktopRoots();
      return;
    }
    await syncVolumes();
    if (!access.supported) return;
    final current = await backend.allFilesAccess();
    if (current.granted == access.granted) return;
    await refreshRoots();
    if (current.granted) {
      final storage = storageRoot;
      if (storage != null) await navigate(LocalDirectory(storage, ''));
    } else if (needsStorageAccess(directory?.root)) {
      await navigate(LocalDirectory(backend.appRoot, ''), remember: false);
    }
  }

  /// Desktop: the roots afresh (the well-known folders never change, the
  /// drive letters do) and a panel standing on a drive that left back in the
  /// app root, told once.
  Future<void> _refreshDesktopRoots() async {
    await refreshRoots();
    final current = directory?.root;
    if (current != null &&
        current.kind == LocalRootKind.drive &&
        !roots.any((r) => r.id == current.id)) {
      fallbackNotice = '可移动磁盘「${current.name}」已拔出，已回到${backend.appRoot.name}';
      await navigate(LocalDirectory(backend.appRoot, ''), remember: false);
    }
  }

  /// Re-enumerates the removable volumes: a drive plugged in shows up in
  /// the locations, one pulled out leaves them — and a panel standing on
  /// the latter returns to the app root instead of failing on its next
  /// listing. True when the set of volumes changed.
  Future<bool> syncVolumes() async {
    if (!ready || !androidSafSupported) return false;
    List<LocalRoot> mounted;
    try {
      mounted = await backend.volumes();
    } catch (error) {
      _fail('无法读取可移动存储：${describe(error)}');
      return false;
    }
    if (_sameRoots(mounted, volumes)) return false;
    await refreshRoots();
    final current = directory?.root;
    if (current != null &&
        current.kind == LocalRootKind.volume &&
        !volumes.any((v) => v.id == current.id)) {
      await navigate(LocalDirectory(backend.appRoot, ''), remember: false);
    }
    return true;
  }

  static bool _sameRoots(List<LocalRoot> a, List<LocalRoot> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].id != b[i].id ||
          a[i].name != b[i].name ||
          a[i].path != b[i].path) {
        return false;
      }
    }
    return true;
  }

  /// Filesystem path "下载到本地文件" downloads into (the app root, which
  /// the panel shows first); the store is prepared on first use.
  Future<String> downloadDirectory() async {
    await _ensurePrepared();
    return backend.appRoot.path ?? '/${backend.appRoot.name}';
  }

  /// Shows a filesystem path (a file's own folder counts) in whatever root
  /// contains it — the app root, a well-known folder, a drive, a
  /// shared-storage tree. False when no root contains the path (the caller
  /// keeps whatever is shown). Both sides compare with one separator: the
  /// roots come spelled the way the system spells them.
  Future<bool> revealPath(String path) async {
    await _ensurePrepared();
    if (roots.isEmpty) await refreshRoots();
    var normalized = path.replaceAll('\\', '/');
    if (normalized.length > 1 && normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    final isDirectory =
        !File(normalized).existsSync() ||
        FileSystemEntity.isDirectorySync(normalized);
    final folder = isDirectory
        ? normalized
        : normalized.substring(0, normalized.lastIndexOf('/'));
    LocalRoot? best;
    for (final root in roots) {
      final raw = root.path;
      if (raw == null) continue;
      final base = raw.replaceAll('\\', '/');
      final drive = base.endsWith(':') ? '$base/' : base;
      final inside = folder == drive || folder == base
          ? ''
          : folder.startsWith('$drive/')
          ? folder.substring(drive.length + 1)
          : null;
      if (inside != null &&
          (best == null || (best.path?.length ?? 0) < raw.length)) {
        best = root;
      }
    }
    if (best == null) return false;
    final base = best.path!.replaceAll('\\', '/');
    final drive = base.endsWith(':') ? '$base/' : base;
    final inside = folder == base || folder == drive
        ? ''
        : folder.substring(drive.length + 1);
    await navigate(LocalDirectory(best, inside));
    return true;
  }

  /// Shows [target] and lists it; true when the listing arrived. Every
  /// directory shown this way becomes the location remembered on this
  /// device (see [locationMemory]); a failed listing leaves the memory
  /// on the last place that was shown.
  Future<bool> navigate(LocalDirectory target, {bool remember = true}) async {
    await _ensurePrepared();
    final request = ++_request;
    final origin = directory;
    // Inside a tree, a sub-directory lists through its own document.
    if (target.root.uri != null &&
        target.relative.isNotEmpty &&
        target.parentUri == null) {
      target = LocalDirectory(
        target.root,
        target.relative,
        parentUri: await _documentUriOf(target),
      );
      if (request != _request) return false;
    }
    if (origin != null && remember && !_sameDirectory(origin, target)) {
      back.add(origin);
      forward.clear();
    }
    directory = target;
    entries = const [];
    loading = true;
    error = null;
    _notify();
    try {
      final listed = await backend.list(target);
      if (request != _request) return false;
      entries = List.unmodifiable(listed);
    } catch (error) {
      if (request != _request) return false;
      // A removable volume pulled out from under the panel (the drive left
      // while the app was in front, so no resume saw it go): the listing
      // fails on a path that is gone. The volumes are re-enumerated; when
      // the volume really left, the panel is back in the app root and the
      // missing directory is not reported.
      if (target.root.kind == LocalRootKind.volume && await syncVolumes()) {
        if (request == _request &&
            directory?.root.kind != LocalRootKind.volume) {
          return false;
        }
      }
      if (request != _request) return false;
      _fail('无法读取目录：${describe(error)}');
      return false;
    } finally {
      if (request == _request) {
        loading = false;
        _notify();
      }
    }
    _rememberLocation(target);
    _recordRecent(target);
    return true;
  }

  /// The location of every directory shown, kept across runs on this
  /// device only; a write that fails loses the convenience and nothing else.
  void _rememberLocation(LocalDirectory shown) {
    final memory = locationMemory;
    if (memory == null) return;
    unawaited(
      memory
          .save(
            RememberedLocalLocation(
              rootId: shown.root.id,
              name: shown.root.name,
              relative: shown.relative,
            ),
          )
          .catchError((Object _) {}),
    );
  }

  /// The document URI of a tree directory, remembered from the visit that
  /// entered it or resolved by walking down from the tree root by name.
  Future<String?> _documentUriOf(LocalDirectory target) async {
    final cached = _directoryUris[_key(target)];
    if (cached != null) return cached;
    String? uri;
    var relative = '';
    for (final part in target.relative.split('/')) {
      final listing = await backend.list(
        LocalDirectory(target.root, relative, parentUri: uri),
      );
      LocalEntry? match;
      for (final entry in listing) {
        if (entry.directory && entry.name == part) {
          match = entry;
          break;
        }
      }
      final found = match?.uri;
      if (found == null) return null;
      uri = found;
      relative = relative.isEmpty ? part : '$relative/$part';
      _directoryUris[_key(LocalDirectory(target.root, relative))] = found;
    }
    return uri;
  }

  String _key(LocalDirectory value) => '${value.root.id}/${value.relative}';

  static bool _sameDirectory(LocalDirectory a, LocalDirectory b) =>
      a.root.id == b.root.id && a.relative == b.relative;

  /// Enters a folder (a tap in the list); opens a file with the system
  /// ([openFile] overrides the system launch, e.g. the built-in preview).
  Future<void> openEntry(
    LocalEntry entry, {
    List<String>? mimes,
    Future<void> Function(LocalEntry)? openFile,
  }) async {
    if (entry.directory) {
      final current = directory!;
      final relative = current.relative.isEmpty
          ? entry.name
          : '${current.relative}/${entry.name}';
      final uri = entry.uri;
      if (uri != null) {
        _directoryUris[_key(LocalDirectory(current.root, relative))] = uri;
      }
      await navigate(LocalDirectory(current.root, relative, parentUri: uri));
      return;
    }
    if (openFile != null) {
      await openFile(entry);
      return;
    }
    final shown = await backend.open(entry, mimes: mimes);
    if (!shown) throw StateError('系统文件管理器无法打开此文件夹');
  }

  /// 打开所在位置 (desktop context menu): the backend shows the entry where
  /// it lives — a file selected in the system file manager, a folder in it;
  /// false from it is reported, never silent.
  Future<void> revealEntry(LocalEntry entry) async {
    await _ensurePrepared();
    final shown = await backend.reveal(entry);
    if (!shown) throw StateError('系统文件管理器无法显示此位置');
  }

  Future<void> up() async {
    final current = directory;
    if (current == null || current.relative.isEmpty) return;
    final slash = current.relative.lastIndexOf('/');
    await navigate(
      LocalDirectory(
        current.root,
        slash <= 0 ? '' : current.relative.substring(0, slash),
      ),
    );
  }

  Future<void> goBack() async {
    if (back.isEmpty || directory == null) return;
    final target = back.removeLast();
    forward.add(directory!);
    await navigate(target, remember: false);
  }

  Future<void> goForward() async {
    if (forward.isEmpty || directory == null) return;
    final target = forward.removeLast();
    back.add(directory!);
    await navigate(target, remember: false);
  }

  Future<void> refresh() async {
    final current = directory;
    if (current == null) return;
    // A removable volume may have been plugged in or pulled out while the
    // app was in front: the listing below would only fail on a missing
    // path, and a new drive should be in the menu.
    if (await syncVolumes() && directory?.root.id != current.root.id) {
      return;
    }
    if (!androidSafSupported) {
      // Desktop: the same for a U 盘 — the roots are read again, and a
      // panel standing on a drive that left goes back to the app root.
      await _refreshDesktopRoots();
      if (directory?.root.id != current.root.id) return;
    }
    await navigate(current, remember: false);
  }

  /// "授权目录": the system directory picker (`ACTION_OPEN_DOCUMENT_TREE`),
  /// the fallback for a phone without "所有文件访问权限" (and the only way
  /// on Android 10 and below). The grant is persisted by the native side, so
  /// the root survives restarts — but the picker refuses the shared-storage
  /// root and its first-level folders.
  Future<bool> addRoot() async {
    await _ensurePrepared();
    try {
      final root = await backend.pickRoot();
      if (root == null) return false;
      await refreshRoots();
      await navigate(LocalDirectory(root, ''));
      return true;
    } catch (error) {
      _fail('目录授权失败：${describe(error)}');
      return false;
    }
  }

  /// Releases a SAF directory grant. The app root is the app's own; the
  /// shared-storage root follows the system permission (revoke it in the
  /// system settings, the panel notices on resume).
  Future<void> removeRoot(LocalRoot root) async {
    if (root.kind != LocalRootKind.tree) return;
    try {
      await backend.releaseRoot(root);
    } catch (error) {
      _fail('取消目录授权失败：${describe(error)}');
      return;
    }
    _directoryUris.removeWhere((key, _) => key.startsWith('${root.id}/'));
    await refreshRoots();
    if (directory?.root.id == root.id) {
      await navigate(LocalDirectory(backend.appRoot, ''), remember: false);
    }
  }

  Future<LocalEntry?> createFolder(String name) async {
    final parent = directory!;
    try {
      final created = await backend.createDirectory(parent, name);
      await refresh();
      return created;
    } catch (error) {
      _fail('新建文件夹失败：${describe(error)}');
      return null;
    }
  }

  Future<LocalEntry?> createFile(String name) async {
    final parent = directory!;
    try {
      final created = await backend.createFile(parent, name);
      await refresh();
      return created;
    } catch (error) {
      _fail('新建文件失败：${describe(error)}');
      return null;
    }
  }

  // --- copy / cut / paste ---------------------------------------------------

  /// The file clipboard of the panel: entries copied or cut from the
  /// directory shown then, pasted into whatever directory is shown later.
  List<LocalEntry> clipboard = const [];
  bool clipboardIsCut = false;
  int clipboardRevision = 0;
  bool get hasClipboard => clipboard.isNotEmpty;

  /// What the SFTP list copied last (see [RemotePanelClipboard]); pasted
  /// into the local directory as a download. One clipboard wins at a time.
  RemotePanelClipboard? remoteClipboard;
  bool get hasRemoteClipboard => remoteClipboard != null;

  /// Takes over the clipboard for the SFTP list's copy: the local entries
  /// (if any) step aside, so the next 粘贴 in either panel acts on what was
  /// copied last.
  void setRemoteClipboard(RemotePanelClipboard? clipboard) {
    remoteClipboard = clipboard;
    this.clipboard = const [];
    clipboardIsCut = false;
    clipboardRevision++;
    _notify();
  }

  /// Empties the local clipboard (a remote copy took over).
  void clearClipboard() {
    if (clipboard.isEmpty && !clipboardIsCut) return;
    clipboard = const [];
    clipboardIsCut = false;
    clipboardRevision++;
    _notify();
  }

  /// Copies (or cuts with [cut]) [entries]: a cut consumes its entries at
  /// the first successful paste, a copy may be pasted again and again. A
  /// remote copy on the clipboard is replaced.
  void copyEntries(Iterable<LocalEntry> entries, {required bool cut}) {
    final taken = List<LocalEntry>.unmodifiable(entries);
    if (taken.isEmpty) return;
    clipboard = taken;
    clipboardIsCut = cut;
    clipboardRevision++;
    remoteClipboard = null;
    _notify();
  }

  /// Pastes the clipboard into the directory shown: a cut moves, a copy
  /// copies. An entry whose name exists in the directory is skipped, never
  /// overwritten; a failed one is reported after the rest ran. A cut that
  /// was fully pasted leaves the clipboard; one with skipped or failed
  /// entries keeps exactly those for another try.
  Future<LocalPasteResult> paste() async {
    final target = directory;
    if (target == null || clipboard.isEmpty) {
      return (pasted: 0, skipped: const <String>[], failed: const <String>[]);
    }
    final entries = clipboard;
    final taken = <LocalEntry>[];
    final skipped = <String>[];
    final failed = <String>[];
    final errors = <Object>[];
    for (final entry in entries) {
      // Never overwrite: a name the directory already has is skipped.
      if (this.entries.any((e) => e.name == entry.name) ||
          taken.any((e) => e.name == entry.name)) {
        skipped.add(entry.name);
        continue;
      }
      try {
        await backend.transferEntry(entry, target, move: clipboardIsCut);
        taken.add(entry);
      } catch (error) {
        failed.add(entry.name);
        errors.add(error);
      }
    }
    if (clipboardIsCut) {
      final remaining = entries.where((e) => !taken.contains(e)).toList();
      clipboard = remaining;
      clipboardRevision++;
      if (remaining.isEmpty) clipboardIsCut = false;
    }
    await refresh();
    final result = (
      pasted: taken.length,
      skipped: List<String>.unmodifiable(skipped),
      failed: List<String>.unmodifiable(failed),
    );
    if (errors.isNotEmpty) {
      throw LocalPasteFailure(result, '部分项目未能粘贴：${describe(errors.first)}');
    }
    return result;
  }

  Future<LocalEntry?> rename(LocalEntry entry, String name) async {
    final parent = directory!;
    try {
      final renamed = await backend.rename(parent, entry, name);
      if (renamed != null) await refresh();
      return renamed;
    } catch (error) {
      _fail('重命名失败：${describe(error)}');
      return null;
    }
  }

  /// Deletes every entry; the first failure is reported after the rest ran.
  /// Every outcome (full, partial, refused) reaches the run log with counts
  /// only, so a silent-looking delete can be read back from the next log.
  Future<void> delete(Iterable<LocalEntry> items) async {
    Object? first;
    StackTrace? firstTrace;
    var requested = 0, failed = 0;
    for (final entry in items) {
      requested++;
      try {
        await backend.delete(entry);
      } catch (error, stack) {
        failed++;
        if (first == null) {
          first = error;
          firstTrace = stack;
        }
      }
    }
    await refresh();
    AppRunLog.instance.event(
      failed == 0 ? AppLogEvent.fileDelete : AppLogEvent.fileDeleteFailed,
      count: requested,
      error: first,
      stack: firstTrace,
      fields: {
        'kind': 'local',
        'succeeded': requested - failed,
        'failed': failed,
        'result': failed == 0 ? 'ok' : 'partial',
      },
    );
    if (first != null) throw StateError('部分项目未能删除：${describe(first)}');
  }

  /// Local sources for an upload of [items] into [remoteDirectory]: the
  /// readable path, or a cache copy for documents only reachable by URI.
  /// Cache copies are remembered per local path until [trackUploads] binds
  /// them to their task ids.
  Future<List<LocalTransferRequest>> uploadRequests(
    Iterable<LocalEntry> items,
    String remoteDirectory,
  ) async {
    final requests = <LocalTransferRequest>[];
    for (final entry in items) {
      var local = backend.directPath(entry);
      if (local == null) {
        local = await backend.copyToCache(entry);
        _untrackedCopies[local] = entry.name;
      }
      requests.add(
        LocalTransferRequest(
          local,
          remoteDirectory == '/'
              ? '/${entry.name}'
              : '$remoteDirectory/${entry.name}',
        ),
      );
    }
    return requests;
  }

  /// Binds accepted task ids (in request order) to their cache copies so a
  /// finished task can drop its copy. Copies of requests the queue did not
  /// take ([accepted] < requests) are dropped at once; copies of accepted
  /// tasks whose ids the failure path did not report stay for the task and
  /// are cleared at the next start.
  void trackUploads(
    List<String> ids,
    List<LocalTransferRequest> requests, {
    int? accepted,
  }) {
    final taken = accepted ?? ids.length;
    for (var i = 0; i < taken && i < requests.length; i++) {
      final copy = _untrackedCopies.remove(requests[i].local);
      if (copy != null && i < ids.length) {
        _uploadCopies[ids[i]] = requests[i].local;
      }
    }
    for (final path in _untrackedCopies.keys) {
      _deleteQuietly(path);
    }
    _untrackedCopies.clear();
  }

  /// Drops the cache copy of every finished upload; a failed or paused task
  /// keeps its source for a retry.
  void uploadsFinished(Iterable<TransferEnded> ended) {
    var dropped = false;
    for (final task in ended) {
      // Not finished (failed, paused): the entry stays for a retry.
      if (!task.finished) continue;
      final path = _uploadCopies.remove(task.id);
      if (path == null) continue;
      _deleteQuietly(path);
      dropped = true;
    }
    if (dropped) _notify();
  }

  static void _deleteQuietly(String path) {
    try {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // The system cleans the cache.
    }
  }

  // --- downloads into a local directory -------------------------------------

  /// Download batches queued into a local directory this run and not settled
  /// yet (see [watchDownloads]).
  final _downloadBatches = <_DownloadBatch>[];

  /// The model the pending batches are listened on, with the reader of its
  /// task list; both go once the last batch settled (or with this
  /// controller).
  ChangeNotifier? _downloadModel;
  List<jobs.TransferTaskView> Function()? _downloadTasks;
  bool _disposed = false;

  /// Batches still waiting for their tasks (tests).
  @visibleForTesting
  int get pendingDownloadBatches => _downloadBatches.length;

  /// Waits for the download tasks [ids], queued into [directory]: once every
  /// one of them settled (finished, failed or cancelled — a paused task
  /// waits for the user to resume it), a quiet notice names the outcome and
  /// offers 打开所在位置 for [directory], and a panel standing in that
  /// directory lists what arrived. The watch lives on this controller, so it
  /// outlives the SFTP panel that queued the tasks; it only listens —
  /// [model] notifies whenever its task list changed, nothing is polled —
  /// reading the list through [tasks]. [reveal] shows the directory in the
  /// 本地文件 panel where the system launcher ([open], the product's
  /// [openLocalUri]) did not open it.
  void watchDownloads(
    ChangeNotifier model, {
    required List<String> ids,
    required String directory,
    required String label,
    required List<jobs.TransferTaskView> Function() tasks,
    void Function(String directory)? reveal,
    LocalDirectoryOpener? open,
  }) {
    if (_disposed || ids.isEmpty) return;
    _downloadBatches.add(
      _DownloadBatch(
        List<String>.unmodifiable(ids),
        directory,
        label,
        reveal: reveal,
        open: open,
      ),
    );
    _downloadTasks = tasks;
    final owner = _downloadModel;
    if (owner == null) {
      _downloadModel = model..addListener(_downloadsChanged);
    } else if (!identical(owner, model)) {
      owner.removeListener(_downloadsChanged);
      _downloadModel = model..addListener(_downloadsChanged);
    }
    _downloadsChanged();
  }

  /// Every batch whose tasks all settled reports itself and leaves; the
  /// listener goes with the last one.
  void _downloadsChanged() {
    if (_disposed) return;
    final tasks = _downloadTasks?.call();
    if (tasks == null) return;
    final byId = {for (final task in tasks) task.id: task};
    for (final batch in List.of(_downloadBatches)) {
      if (!batch.settled(byId)) continue;
      _downloadBatches.remove(batch);
      _announce(batch);
    }
    if (_downloadBatches.isEmpty) _detachDownloads();
  }

  /// A settled batch: a notice with 打开所在位置 for what landed (cancelled
  /// tasks and tasks the queue never listed have nothing to report), and a
  /// refresh where the panel shows that very directory.
  void _announce(_DownloadBatch batch) {
    final tasks = batch.seen.values.toList();
    final completed = tasks.where(batch.succeeded).toList();
    final failed = tasks.where(batch.failed).toList();
    if (completed.isEmpty && failed.isEmpty) return;
    final all = completed.length == tasks.length;
    final what = all && completed.length == 1
        ? completed.single.name
        : '${completed.length} 项';
    final message = all
        ? '下载完成：$what → ${batch.label}'
        : '下载未全部完成：${failed.length} 项失败或部分完成'
              '${completed.isEmpty ? '' : '，已完成 $what'}（见传输队列）→ ${batch.label}';
    quietNoticeNotifier.value = QuietNotice(
      message,
      all ? AppNoticeLevel.success : AppNoticeLevel.warning,
      DateTime.now(),
      SnackBarAction(
        label: '打开所在位置',
        onPressed: () => unawaited(_openDownloadDirectory(batch)),
      ),
    );
    final shown = directory;
    if (!loading && shown != null && _samePath(shown.path, batch.directory)) {
      unawaited(refresh());
    }
  }

  /// 打开所在位置: the system file manager on the directory; the 本地文件
  /// panel on the touch shell, and wherever the launcher did not open it.
  Future<void> _openDownloadDirectory(_DownloadBatch batch) async {
    if (!touchShell) {
      var opened = false;
      try {
        opened = await (batch.open ?? openLocalUri)(
          localFileUri(batch.directory, directory: true),
          directory: true,
        );
      } on Object {
        // The panel shows it instead.
      }
      if (opened) return;
    }
    batch.reveal?.call(batch.directory);
  }

  void _detachDownloads() {
    _downloadModel?.removeListener(_downloadsChanged);
    _downloadModel = null;
    _downloadTasks = null;
  }

  /// Two filesystem paths naming one directory, whichever separator each
  /// uses (the panel's path keeps the root's spelling, a download target is
  /// normalized).
  static bool _samePath(String? a, String? b) =>
      a != null &&
      b != null &&
      a.replaceAll('\\', '/') == b.replaceAll('\\', '/');

  @override
  void dispose() {
    _disposed = true;
    _detachDownloads();
    super.dispose();
  }

  void _fail(String message) {
    error = message;
    loading = false;
    _notify();
  }

  void _notify() {
    if (hasListeners) notifyListeners();
  }

  static String describe(Object error) =>
      error is StateError ? error.message : '$error';
}

/// One "下载至本地面板当前目录" submission: the task ids the queue took,
/// where they land and how the completion notice names it. [seen] holds each
/// task's latest snapshot; an id the queue has not listed yet survives two
/// notifications before it is given up on (the queue refreshed right after
/// the submission, so a task still missing after that is no record).
class _DownloadBatch {
  _DownloadBatch(
    this.ids,
    this.directory,
    this.label, {
    this.reveal,
    this.open,
  });
  final List<String> ids;
  final String directory, label;
  final void Function(String directory)? reveal;
  final LocalDirectoryOpener? open;
  final seen = <String, jobs.TransferTaskView>{};
  final _unlisted = <String, int>{};

  /// The states that end a task for good; a paused one waits.
  static const _ended = {
    'Complete',
    'CompleteWithSkips',
    'Failed',
    'Partial',
    'Cancelled',
  };

  bool succeeded(jobs.TransferTaskView task) =>
      task.state == 'Complete' || task.state == 'CompleteWithSkips';

  bool failed(jobs.TransferTaskView task) =>
      task.state == 'Failed' || task.state == 'Partial';

  /// True once every task settled (or was given up on).
  bool settled(Map<String, jobs.TransferTaskView> byId) {
    var done = true;
    for (final id in ids) {
      final task = byId[id];
      if (task != null) {
        seen[id] = task;
        if (task.busy || !_ended.contains(task.state)) done = false;
        continue;
      }
      // Listed before, gone now: its record was removed; what it last was
      // is no business of the notice.
      if (seen.remove(id) != null) continue;
      final misses = (_unlisted[id] ?? 0) + 1;
      _unlisted[id] = misses;
      if (misses < 2) done = false;
    }
    return done;
  }
}
