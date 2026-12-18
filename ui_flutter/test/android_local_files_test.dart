import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/android_file.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/workbench/file_kinds.dart';
import 'package:hspterm/workbench/file_preview.dart';
import 'package:hspterm/workbench/local_file_actions.dart';
import 'package:hspterm/workbench/local_files_model.dart';

/// Android storage boundary of the local files: opening a downloaded file
/// or folder goes through the `hspterm/android_file` channel (FileProvider
/// `content://` for files, DocumentsUI for shared-storage folders) instead
/// of a `file://` launch, which Android rejects; SAF trees are listed and
/// mutated by their document URIs; "打开为" offers MIME candidates.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('hspterm/android_file');
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    androidSafOverride = null;
  });

  List<MethodCall> mock(Future<Object?> Function(MethodCall) reply) {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return reply(call);
    });
    return calls;
  }

  test('Android: a local file opens through the FileProvider channel, never file://', () async {
    androidSafOverride = true;
    final file = File(
      '${Directory.systemTemp.createTempSync('hspterm-open-').path}/a.txt',
    )..writeAsStringSync('x');
    addTearDown(() => file.parent.deleteSync(recursive: true));
    final calls = mock((call) async => true);
    expect(await openLocalUri(localFileUri(file.path)), isTrue);
    expect(calls.single.method, 'viewFile');
    expect(calls.single.arguments['path'], file.absolute.path);
    expect(calls.single.arguments['mime'], isNull);
    expect(calls.single.arguments['mimes'], isNull);
  });

  test('Android: "打开为" passes the MIME candidates; the first with a handler is the native side\'s pick', () async {
    androidSafOverride = true;
    final file = File(
      '${Directory.systemTemp.createTempSync('hspterm-open-as-').path}/clip.mp3',
    )..writeAsStringSync('x');
    addTearDown(() => file.parent.deleteSync(recursive: true));
    final calls = mock((call) async => true);
    await openAndroidLocalPath(file.path, mimes: const ['audio/*', 'video/*']);
    expect(calls.single.method, 'viewFile');
    expect(calls.single.arguments['mimes'], ['audio/*', 'video/*']);
    final demo = demoFile('clip.mp3');
    expect(openAsMimes('text', demo), ['text/*']);
    expect(openAsMimes('media', demo), ['audio/*', 'video/*']);
    expect(openAsMimes('media', demoFile('movie.mkv')), ['video/*', 'audio/*']);
    expect(openAsMimes('package', demo), [
      'application/vnd.android.package-archive',
    ]);
    expect(openAsMimes('other', demo), ['*/*']);
    await openCachedFileAs(file.path, const ['video/*']);
    expect(calls.last.arguments['mimes'], ['video/*']);
  });

  test('Android: a shared-storage folder opens in the system file manager; a private one reports false', () async {
    androidSafOverride = true;
    final dir = Directory.systemTemp.createTempSync('hspterm-dir-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final calls = mock(
      (call) async =>
          call.arguments['path'] == '/storage/emulated/0/Download/HSPTerm',
    );
    expect(
      await openLocalUri(
        localFileUri('/storage/emulated/0/Download/HSPTerm', directory: true),
        directory: true,
      ),
      isTrue,
    );
    expect(calls.single.method, 'viewDirectory');
    expect(calls.single.arguments, {
      'path': '/storage/emulated/0/Download/HSPTerm',
    });
    // App-private: nothing can show it; false lets the caller open the
    // 本地文件 pane instead (no exception, no dead error).
    expect(
      await openLocalUri(
        localFileUri(dir.path, directory: true),
        directory: true,
      ),
      isFalse,
    );
  });

  test('Android: a failed native open is reported in the user\'s terms', () async {
    androidSafOverride = true;
    final file = File(
      '${Directory.systemTemp.createTempSync('hspterm-open-fail-').path}/a.xyz',
    )..writeAsStringSync('x');
    addTearDown(() => file.parent.deleteSync(recursive: true));
    mock(
      (call) async =>
          throw PlatformException(code: 'no_handler', message: 'raw'),
    );
    await expectLater(
      openLocalUri(localFileUri(file.path)),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', '没有可打开此类型文件的应用'),
      ),
    );
  });

  test('Android: a SAF tree lists by its document URIs and mutates through them', () async {
    androidSafOverride = true;
    final backend = PlatformLocalStorage();
    addTearDown(
      () => Directory(
        '${Directory.systemTemp.path}/${PlatformLocalStorage.appDirectoryName}',
      ).deleteSync(recursive: true),
    );
    final calls = mock((call) async {
      switch (call.method) {
        case 'listTree':
          return [
            {
              'uri': 'content://com.android.externalstorage.documents/tree/primary%3ADownload/document/primary%3ADownload%2FHSPTerm',
              'name': 'HSPTerm',
              'directory': true,
              'size': null,
              'modified': 1765400000000,
              'mime': 'vnd.android.document/directory',
              'path': '/storage/emulated/0/Download/HSPTerm',
            },
            {
              'uri': 'content://com.android.externalstorage.documents/tree/primary%3ADownload/document/primary%3ADownload%2Fnotes.txt',
              'name': 'notes.txt',
              'directory': false,
              'size': 12,
              'modified': 1765400000000,
              'mime': 'text/plain',
              'path': '/storage/emulated/0/Download/notes.txt',
            },
          ];
        case 'createTreeDirectory':
          return 'content://com.android.externalstorage.documents/tree/primary%3ADownload/document/primary%3ADownload%2Fnew';
        case 'renameTreeDocument':
          return 'content://x/document/renamed';
        case 'deleteTreeDocument':
          return 'deleted';
        case 'copyDocumentToCache':
          return {
            'path': '/cache/local-upload/1-notes.txt',
            'name': 'notes.txt',
          };
        case 'viewDocument':
          return true;
        case 'listRoots':
          return [
            {
              'uri': 'content://com.android.externalstorage.documents/tree/primary%3ADownload',
              'name': '手机内部存储/Download',
              'path': '/storage/emulated/0/Download',
            },
          ];
        default:
          return null;
      }
    });
    final roots = await backend.roots();
    expect(roots.map((r) => r.name), ['应用内部存储', '手机内部存储/Download']);
    final tree = roots[1];
    final entries = await backend.list(LocalDirectory(tree, ''));
    expect(calls.last.method, 'listTree');
    expect(calls.last.arguments['tree'], tree.uri);
    expect(calls.last.arguments['parent'], isNull);
    expect(entries.map((e) => e.name), ['HSPTerm', 'notes.txt']);
    expect(
      entries.first.uri,
      startsWith('content://com.android.externalstorage.documents/tree/'),
    );
    expect(entries.first.path, '/storage/emulated/0/Download/HSPTerm');
    // Inside the folder the listing names the directory's document.
    await backend.list(
      LocalDirectory(tree, 'HSPTerm', parentUri: entries.first.uri),
    );
    expect(calls.last.arguments['parent'], entries.first.uri);
    // Opening: a document by URI, a folder in DocumentsUI.
    await backend.open(entries[1]);
    expect(calls.last.method, 'viewDocument');
    expect(calls.last.arguments['uri'], entries[1].uri);
    await backend.open(entries[0]);
    expect(calls.last.arguments['mime'], 'vnd.android.document/directory');
    // Mutations travel with the tree grant.
    await backend.createDirectory(LocalDirectory(tree, ''), 'new');
    expect(calls.last.arguments, {
      'tree': tree.uri,
      'parent': null,
      'name': 'new',
    });
    await backend.rename(LocalDirectory(tree, ''), entries[1], 'renamed.txt');
    expect(calls.last.method, 'renameTreeDocument');
    expect(calls.last.arguments['uri'], entries[1].uri);
    expect(calls.last.arguments['name'], 'renamed.txt');
    await backend.delete(entries[1]);
    expect(calls.last.method, 'deleteTreeDocument');
    expect(calls.last.arguments['tree'], tree.uri);
    // A document without a readable path is copied to the cache.
    expect(
      await backend.copyToCache(entries[1]),
      '/cache/local-upload/1-notes.txt',
    );
    expect(calls.last.method, 'copyDocumentToCache');
  });

  test('Android: treeOf maps a tree-scoped document back to its grant', () {
    expect(
      PlatformLocalStorage.treeOf(
        'content://com.android.externalstorage.documents/tree/primary%3ADownload/document/primary%3ADownload%2Fx',
      ),
      'content://com.android.externalstorage.documents/tree/primary%3ADownload',
    );
    expect(
      PlatformLocalStorage.treeOf('content://p/document/x'),
      'content://p/document/x',
    );
  });

  test('Android: directPath is null for a path the app cannot read, so uploads copy instead', () async {
    androidSafOverride = true;
    final backend = PlatformLocalStorage();
    expect(
      backend.directPath(
        const LocalEntry(
          name: 'a',
          directory: false,
          path: '/nonexistent/a.txt',
        ),
      ),
      isNull,
    );
    expect(
      backend.directPath(
        const LocalEntry(name: 'a', directory: false, uri: 'content://x'),
      ),
      isNull,
    );
    final file = File(
      '${Directory.systemTemp.createTempSync('hspterm-direct-').path}/a.txt',
    )..writeAsStringSync('x');
    addTearDown(() => file.parent.deleteSync(recursive: true));
    expect(
      backend.directPath(
        LocalEntry(name: 'a', directory: false, path: file.path),
      ),
      file.path,
    );
  });

  test('controller: a tree sub-directory without a document URI is resolved by walking down from the root', () async {
    final backend = _WalkBackend();
    final store = LocalFilesController(backend: backend);
    await store.start();
    expect(backend.listed, [''], reason: 'the app root lists once');
    await store.navigate(LocalDirectory(backend.treeRoot, 'a/b'));
    expect(store.directory?.parentUri, 'content://t/document/b');
    expect(backend.listed, ['', '', 'a', 'a/b']);
    // Visited directories remember their document; going up and back does
    // not re-walk the root.
    backend.listed.clear();
    await store.up();
    await store.navigate(LocalDirectory(backend.treeRoot, 'a/b'));
    expect(store.directory?.parentUri, 'content://t/document/b');
    expect(backend.listed, ['a', 'a/b']);
  });

  test('Android 11+: with 所有文件访问权限 the shared-storage root is browsed by path and SAF trees step aside', () async {
    androidSafOverride = true;
    final storage = Directory.systemTemp.createTempSync('hspterm-storage-');
    addTearDown(() => storage.deleteSync(recursive: true));
    Directory('${storage.path}/Download').createSync();
    File('${storage.path}/Download/a.txt').writeAsStringSync('a');
    final backend = PlatformLocalStorage();
    addTearDown(
      () => Directory(
        '${Directory.systemTemp.path}/${PlatformLocalStorage.appDirectoryName}',
      ).deleteSync(recursive: true),
    );
    final calls = mock((call) async {
      switch (call.method) {
        case 'allFilesAccess':
          return {'supported': true, 'granted': true, 'root': storage.path};
        case 'listRoots':
          // A tree the user authorized before the grant: still on record.
          return [
            {
              'uri': 'content://com.android.externalstorage.documents/tree/primary%3ADownload',
              'name': '手机内部存储/Download',
              'path': '/storage/emulated/0/Download',
            },
          ];
        case 'viewFile':
        case 'viewDirectory':
          return true;
        default:
          return null;
      }
    });
    final access = await backend.allFilesAccess();
    expect(access.supported, isTrue);
    expect(access.granted, isTrue);
    final roots = await backend.roots();
    expect(calls.map((c) => c.method), ['allFilesAccess', 'allFilesAccess']);
    expect(roots.map((r) => r.name), ['应用内部存储', '手机内部存储']);
    final root = roots[1];
    expect(root.kind, LocalRootKind.storage);
    expect(root.uri, isNull, reason: 'dart:io, no document tree');
    expect(root.path, storage.path);
    // The root and its first-level folders list through the filesystem.
    final entries = await backend.list(LocalDirectory(root, ''));
    expect(entries.map((e) => e.name), ['Download']);
    expect(entries.single.uri, isNull);
    expect(entries.single.path, '${storage.path}/Download');
    final download = LocalDirectory(root, 'Download');
    final inside = await backend.list(download);
    expect(inside.single.name, 'a.txt');
    expect(inside.single.size, 1);
    expect(
      backend.directPath(inside.single),
      '${storage.path}/Download/a.txt',
      reason: 'uploads read the path directly',
    );
    // Mutations are plain file operations; no channel call.
    calls.clear();
    final created = await backend.createDirectory(
      LocalDirectory(root, ''),
      'New',
    );
    expect(created?.path, '${storage.path}/New');
    expect(Directory('${storage.path}/New').existsSync(), isTrue);
    final renamed = await backend.rename(
      LocalDirectory(root, ''),
      created!,
      'Renamed',
    );
    expect(renamed?.path, '${storage.path}/Renamed');
    await backend.delete(renamed!);
    expect(Directory('${storage.path}/Renamed').existsSync(), isFalse);
    expect(calls, isEmpty);
    // Opening: a file through the FileProvider, a folder in DocumentsUI.
    await backend.open(inside.single);
    expect(calls.last.method, 'viewFile');
    expect(calls.last.arguments['path'], '${storage.path}/Download/a.txt');
    await backend.open(entries.single);
    expect(calls.last.method, 'viewDirectory');
    expect(calls.last.arguments['path'], '${storage.path}/Download');
  });

  test('Android 11+: without the grant the SAF trees remain and 去设置 opens the settings page', () async {
    androidSafOverride = true;
    final backend = PlatformLocalStorage();
    addTearDown(
      () => Directory(
        '${Directory.systemTemp.path}/${PlatformLocalStorage.appDirectoryName}',
      ).deleteSync(recursive: true),
    );
    final calls = mock((call) async {
      switch (call.method) {
        case 'allFilesAccess':
          return {
            'supported': true,
            'granted': false,
            'root': '/storage/emulated/0',
          };
        case 'requestAllFilesAccess':
          return true;
        case 'listRoots':
          return [
            {
              'uri': 'content://com.android.externalstorage.documents/tree/primary%3ADownload',
              'name': '手机内部存储/Download',
              'path': '/storage/emulated/0/Download',
            },
          ];
        default:
          return null;
      }
    });
    final access = await backend.allFilesAccess();
    expect(access.supported, isTrue);
    expect(access.granted, isFalse);
    expect(access.root, '/storage/emulated/0');
    final roots = await backend.roots();
    expect(roots.map((r) => r.name), ['应用内部存储', '手机内部存储/Download']);
    expect(roots.where((r) => r.kind == LocalRootKind.storage), isEmpty);
    expect(await backend.requestAllFilesAccess(), isTrue);
    expect(calls.last.method, 'requestAllFilesAccess');
  });

  test('Android 10 and below: no settings page is offered; the directory trees stay the way in', () async {
    androidSafOverride = true;
    final backend = PlatformLocalStorage();
    addTearDown(
      () => Directory(
        '${Directory.systemTemp.path}/${PlatformLocalStorage.appDirectoryName}',
      ).deleteSync(recursive: true),
    );
    mock((call) async {
      switch (call.method) {
        case 'allFilesAccess':
          return {
            'supported': false,
            'granted': false,
            'root': '/storage/emulated/0',
          };
        case 'requestAllFilesAccess':
          return false;
        case 'listRoots':
          return [];
        default:
          return null;
      }
    });
    final access = await backend.allFilesAccess();
    expect(access.supported, isFalse);
    expect((await backend.roots()).map((r) => r.name), ['应用内部存储']);
    final store = LocalFilesController(backend: backend);
    await store.start();
    expect(store.access.supported, isFalse);
    expect(await store.requestAllFilesAccess(), isFalse);
    expect(store.error, '此设备没有"所有文件访问权限"的设置页');
  });

  test('controller: coming back from the settings page picks the grant up — the storage root opens; a revoked grant returns to the app root', () async {
    final backend = _AccessBackend();
    addTearDown(() => backend.storage.deleteSync(recursive: true));
    final store = LocalFilesController(backend: backend);
    await store.start();
    expect(store.access.supported, isTrue);
    expect(store.access.granted, isFalse);
    expect(store.roots.map((r) => r.name), ['应用内部存储']);
    expect(store.directory?.root.kind, LocalRootKind.app);
    expect(await store.requestAllFilesAccess(), isTrue);
    expect(backend.requested, 1);
    // Resumed without a change: nothing re-lists.
    final listed = backend.listed.length;
    await store.resumed();
    expect(backend.listed.length, listed);
    expect(store.roots.length, 1);
    // The user turned it on in the settings page.
    backend.access = AllFilesAccess(
      supported: true,
      granted: true,
      root: backend.storage.path,
    );
    await store.resumed();
    expect(store.access.granted, isTrue);
    expect(store.roots.map((r) => r.name), ['应用内部存储', '手机内部存储']);
    expect(store.directory?.root.kind, LocalRootKind.storage);
    expect(store.directory?.displayPath, '/手机内部存储');
    expect(store.entries.map((e) => e.name), ['Download']);
    // Turned off again (or the panel is inside it when the grant goes):
    // the root disappears and the panel is back in the app's own storage.
    await store.openEntry(store.entries.single);
    expect(store.directory?.relative, 'Download');
    backend.access = const AllFilesAccess(supported: true, granted: false);
    await store.resumed();
    expect(store.roots.map((r) => r.name), ['应用内部存储']);
    expect(store.directory?.root.kind, LocalRootKind.app);
    // Android 10 and below: a resume never even asks.
    final plain = _AccessBackend()..access = AllFilesAccess.none;
    final oldStore = LocalFilesController(backend: plain);
    await oldStore.start();
    plain.access = AllFilesAccess(
      supported: true,
      granted: true,
      root: plain.storage.path,
    );
    await oldStore.resumed();
    expect(oldStore.roots.length, 1, reason: 'unsupported: nothing to pick up');
  });

  test('Android 11+: a mounted U 盘 is a root of its own under the grant (browsed by path); pulled out, it leaves and the panel returns to the app root', () async {
    androidSafOverride = true;
    final storage = Directory.systemTemp.createTempSync('hspterm-storage-');
    // The drive's mount point: outside the phone's storage, as /storage/
    // XXXX-XXXX is outside /storage/emulated/0.
    final usb = Directory.systemTemp.createTempSync('hspterm-usb-');
    addTearDown(() => storage.deleteSync(recursive: true));
    addTearDown(() {
      if (usb.existsSync()) usb.deleteSync(recursive: true);
    });
    File('${usb.path}/notes.txt').writeAsStringSync('n');
    Directory('${usb.path}/DCIM').createSync();
    final backend = PlatformLocalStorage();
    addTearDown(
      () => Directory(
        '${Directory.systemTemp.path}/${PlatformLocalStorage.appDirectoryName}',
      ).deleteSync(recursive: true),
    );
    // The drive the Kotlin side reports (StorageManager: its description
    // and mount point), or none once unplugged.
    var mounted = true;
    final calls = mock((call) async {
      switch (call.method) {
        case 'allFilesAccess':
          return {'supported': true, 'granted': true, 'root': storage.path};
        case 'listVolumes':
          return [
            if (mounted)
              {
                'path': usb.path,
                'name': 'U 盘 Kingston',
                'state': 'mounted',
                'removable': true,
              },
          ];
        case 'listRoots':
          return [];
        default:
          return null;
      }
    });
    // The channel's volumes become roots named by the volume description.
    final volumes = await backend.volumes();
    expect(calls.last.method, 'listVolumes');
    expect(calls.last.arguments, isNull);
    expect(volumes, hasLength(1));
    final volume = volumes.single;
    expect(volume.kind, LocalRootKind.volume);
    expect(volume.id, 'volume:${usb.path}');
    expect(volume.name, 'U 盘 Kingston');
    expect(volume.path, usb.path);
    // roots() itself names only the fixed roots; the controller adds the
    // volumes it can read by path.
    expect((await backend.roots()).map((r) => r.name), ['应用内部存储', '手机内部存储']);
    final store = LocalFilesController(backend: backend);
    await store.start();
    expect(store.volumes.map((v) => v.name), ['U 盘 Kingston']);
    expect(store.roots.map((r) => r.name), [
      '应用内部存储',
      '手机内部存储',
      'U 盘 Kingston',
    ]);
    expect(store.locations.map((r) => r.name), [
      '应用内部存储',
      '手机内部存储',
      'U 盘 Kingston',
    ]);
    expect(store.needsStorageAccess(volume), isFalse);
    // Browsed like any path-backed root: the drive's own files.
    await store.navigate(LocalDirectory(volume, ''));
    expect(store.directory?.root.kind, LocalRootKind.volume);
    expect(store.directory?.displayPath, '/U 盘 Kingston');
    expect(
      store.entries.map((e) => e.name),
      unorderedEquals(['DCIM', 'notes.txt']),
    );
    await store.openEntry(store.entries.firstWhere((e) => e.name == 'DCIM'));
    expect(store.directory?.displayPath, '/U 盘 Kingston/DCIM');
    expect(store.directory?.path, '${usb.path}/DCIM');
    // A download that landed on the drive is revealed there too.
    expect(await store.revealPath('${usb.path}/notes.txt'), isTrue);
    expect(store.directory?.root.id, volume.id);
    expect(store.directory?.relative, isEmpty);
    // Pulled out while the app was away: back in front, the volume is gone
    // from the locations and the panel is back in the app root, with no
    // error about a directory that no longer exists.
    mounted = false;
    calls.clear();
    await store.resumed();
    expect(calls.map((c) => c.method), contains('listVolumes'));
    expect(store.volumes, isEmpty);
    expect(store.roots.map((r) => r.name), ['应用内部存储', '手机内部存储']);
    expect(store.locations.map((r) => r.name), ['应用内部存储', '手机内部存储']);
    expect(store.directory?.root.kind, LocalRootKind.app);
    expect(store.error, isNull);
    // Plugged in again: it returns with the next enumeration.
    mounted = true;
    await store.resumed();
    expect(store.locations.map((r) => r.name), [
      '应用内部存储',
      '手机内部存储',
      'U 盘 Kingston',
    ]);
    await store.navigate(LocalDirectory(store.volumes.single, ''));
    expect(store.directory?.root.kind, LocalRootKind.volume);
    // Pulled out while the app stayed in front: a refresh of the stale
    // listing notices it and returns to the app root instead of failing.
    mounted = false;
    await store.refresh();
    expect(store.volumes, isEmpty);
    expect(store.directory?.root.kind, LocalRootKind.app);
    expect(store.error, isNull);
    // Entering a folder of the stale listing: the same fallback.
    mounted = true;
    await store.refresh();
    await store.navigate(LocalDirectory(store.volumes.single, ''));
    final stale = store.entries.firstWhere((e) => e.name == 'DCIM');
    usb.deleteSync(recursive: true);
    mounted = false;
    await store.openEntry(stale);
    expect(store.directory?.root.kind, LocalRootKind.app);
    expect(store.error, isNull);
    expect(await store.revealPath('${usb.path}/DCIM'), isFalse);
  });

  test('Android 11+: without the grant a mounted U 盘 is listed as the way to the authorization, not as a root', () async {
    androidSafOverride = true;
    final backend = PlatformLocalStorage();
    addTearDown(
      () => Directory(
        '${Directory.systemTemp.path}/${PlatformLocalStorage.appDirectoryName}',
      ).deleteSync(recursive: true),
    );
    mock((call) async {
      switch (call.method) {
        case 'allFilesAccess':
          return {
            'supported': true,
            'granted': false,
            'root': '/storage/emulated/0',
          };
        case 'listVolumes':
          return [
            {
              'path': '/storage/1234-5678',
              'name': 'USB 存储设备',
              'state': 'mounted',
              'removable': true,
            },
            // A report without a description keeps its mount point as the
            // name; one without a path is dropped.
            {'path': '/storage/8765-4321', 'name': '', 'state': 'mounted'},
            {'name': 'nowhere', 'state': 'mounted'},
          ];
        case 'listRoots':
          return [];
        default:
          return null;
      }
    });
    final volumes = await backend.volumes();
    expect(volumes.map((v) => v.name), ['USB 存储设备', '/storage/8765-4321']);
    final store = LocalFilesController(backend: backend);
    await store.start();
    expect(store.volumes, hasLength(2));
    expect(store.roots.map((r) => r.name), ['应用内部存储']);
    expect(store.locations.map((r) => r.name), [
      '应用内部存储',
      '手机内部存储',
      'USB 存储设备',
      '/storage/8765-4321',
    ]);
    expect(store.needsStorageAccess(store.locations[1]), isTrue);
    expect(store.needsStorageAccess(store.locations[2]), isTrue);
    expect(store.needsStorageAccess(store.roots.first), isFalse);
    // Desktop has no channel to ask: nothing is listed.
    androidSafOverride = false;
    expect(await PlatformLocalStorage().volumes(), isEmpty);
  });

  test('Android 10 and below: a mounted U 盘 is detected (best effort) and offered as the way to the directory authorization', () async {
    androidSafOverride = true;
    final backend = PlatformLocalStorage();
    addTearDown(
      () => Directory(
        '${Directory.systemTemp.path}/${PlatformLocalStorage.appDirectoryName}',
      ).deleteSync(recursive: true),
    );
    mock((call) async {
      switch (call.method) {
        case 'allFilesAccess':
          return {
            'supported': false,
            'granted': false,
            'root': '/storage/emulated/0',
          };
        case 'listVolumes':
          return [
            {
              'path': '/storage/1234-5678',
              'name': '可移动存储 1234-5678',
              'state': 'mounted',
              'removable': true,
            },
          ];
        case 'listRoots':
          return [];
        default:
          return null;
      }
    });
    final store = LocalFilesController(backend: backend);
    await store.start();
    expect(store.access.supported, isFalse);
    expect(store.locations.map((r) => r.name), [
      '应用内部存储',
      '手机内部存储',
      '可移动存储 1234-5678',
    ]);
    expect(store.needsStorageAccess(store.locations.last), isTrue);
    // Not browsable by path there: no root of its own.
    expect(store.roots.map((r) => r.name), ['应用内部存储']);
  });
}

/// A phone whose "所有文件访问权限" the test flips; the shared-storage
/// root maps to a real host directory so dart:io listing works.
class _AccessBackend extends MemoryLocalStorage {
  final storage = Directory.systemTemp.createTempSync('hspterm-access-');
  AllFilesAccess access = const AllFilesAccess(supported: true, granted: false);
  int requested = 0;
  final listed = <String>[];
  @override
  LocalRoot get appRoot => LocalRoot(
    id: 'app',
    name: '应用内部存储',
    kind: LocalRootKind.app,
    path: storage.path,
  );
  @override
  Future<AllFilesAccess> allFilesAccess() async => access;
  @override
  Future<bool> requestAllFilesAccess() async {
    requested++;
    return true;
  }

  @override
  Future<List<LocalRoot>> roots() async => [
    appRoot,
    if (access.granted)
      LocalRoot(
        id: 'storage',
        name: '手机内部存储',
        kind: LocalRootKind.storage,
        path: access.root,
      ),
  ];
  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async {
    listed.add(directory.displayPath);
    if (directory.relative.isEmpty) {
      return [
        LocalEntry(
          name: 'Download',
          directory: true,
          path: '${directory.path}/Download',
        ),
      ];
    }
    return [];
  }
}

DemoFile demoFile(String name) => DemoFile(
  '/$name',
  name,
  kind: sftpFileKind(name, folder: false, symlink: false),
  size: '—',
);

/// A tree root whose listing answers by relative path.
class _WalkBackend extends MemoryLocalStorage {
  final treeRoot = LocalRoot(
    id: 'content://t/tree/primary',
    name: '手机内部存储',
    kind: LocalRootKind.tree,
    uri: 'content://t/tree/primary',
  );
  final listed = <String>[];
  @override
  LocalRoot get appRoot => treeRoot;
  @override
  Future<List<LocalRoot>> roots() async => [treeRoot];
  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async {
    listed.add(directory.relative);
    return switch (directory.relative) {
      '' => [
        LocalEntry(name: 'a', directory: true, uri: 'content://t/document/a'),
      ],
      'a' => [
        LocalEntry(name: 'b', directory: true, uri: 'content://t/document/b'),
      ],
      _ => [],
    };
  }
}
