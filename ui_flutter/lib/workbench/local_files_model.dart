import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../platform/android_file.dart' show androidSafSupported;
import '../platform/local_storage.dart';
import '../prototype/model.dart';
import '../run_log.dart';
import 'local_location_memory.dart';

/// Identity of a transfer task once it stopped running, for the upload cache
/// cleanup: [finished] tasks never read their local source again.
typedef TransferEnded = ({String id, bool finished});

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

/// Browsing state of the "本地文件" panel: roots (the app's own storage, the
/// shared storage under Android 11+ "所有文件访问权限", and the SAF directory
/// grants), the current directory and its listing, the navigation history,
/// and the cache copies uploads of URI-only documents go through. The panel
/// renders it with the SFTP list's own row model.
///
/// Nothing here connects anything or touches a remote; the panel feeds the
/// resolved local paths to the workbench's transfer queue.
class LocalFilesController extends ChangeNotifier {
  LocalFilesController({
    required this.backend,
    this.prepare = true,
    this.locationMemory,
  });
  final LocalStorageBackend backend;

  /// Where the last location is kept across runs (null: this controller
  /// remembers nothing — the download-location picker browses on its
  /// own). [start] opens the remembered place when it still exists and
  /// falls back to the app root with [fallbackNotice] when it does not.
  final LocalLocationMemory? locationMemory;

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
    if (openPath != null && await revealPath(openPath)) return;
    if (directory != null) return;
    if (!await _restoreLocation() && directory?.root.id != backend.appRoot.id) {
      await navigate(LocalDirectory(backend.appRoot, ''));
    }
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
      fallbackNotice = '上次的位置「${target.name}」已不可用，已回到应用内部存储';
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
        fallbackNotice = '上次的位置「${target.name}」已不可用，已回到应用内部存储';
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
      fallbackNotice = '上次的位置「${target.name}」已不可用，已回到应用内部存储';
      return false;
    }
    if (target.relative.isNotEmpty &&
        await navigate(LocalDirectory(root, ''))) {
      fallbackNotice = '上次的目录已不存在，已回到「${root.name}」';
      return true;
    }
    error = null;
    fallbackNotice = '上次的位置「${target.name}」已不可用，已回到应用内部存储';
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
    return backend.appRoot.path ?? '/应用内部存储';
  }

  /// Shows a filesystem path (a file's own folder counts) in whatever root
  /// contains it — the app root or a shared-storage tree. False when no
  /// root contains the path (the caller keeps whatever is shown).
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
      final base = root.path;
      if (base == null) continue;
      final inside = folder == base
          ? ''
          : folder.startsWith('$base/')
          ? folder.substring(base.length + 1)
          : null;
      if (inside != null &&
          (best == null || (best.path?.length ?? 0) < base.length)) {
        best = root;
      }
    }
    if (best == null) return false;
    final base = best.path!;
    final inside = folder == base ? '' : folder.substring(base.length + 1);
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

  /// Copies (or cuts with [cut]) [entries]: a cut consumes its entries at
  /// the first successful paste, a copy may be pasted again and again.
  void copyEntries(Iterable<LocalEntry> entries, {required bool cut}) {
    final taken = List<LocalEntry>.unmodifiable(entries);
    if (taken.isEmpty) return;
    clipboard = taken;
    clipboardIsCut = cut;
    clipboardRevision++;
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
