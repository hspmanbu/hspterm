import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/android_file.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/workbench/local_files_model.dart';

/// The 本地文件 panel's copy / cut / paste: the controller's clipboard
/// (conflicts are skipped, a cut is used up) and the device backend's
/// transfer — plain file operations where the app can read and write by
/// path, a cache copy for documents only reachable by URI, a stream into an
/// authorized directory — never an overwrite.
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

  Directory temp(String prefix) =>
      Directory.systemTemp.createTempSync('hspterm-$prefix-');

  test('controller: a copy pastes again and again, a cut once; names the directory already has are skipped, never overwritten', () async {
    final backend = _FailingBackend();
    final store = LocalFilesController(backend: backend);
    await store.start();
    final notes = store.entries.firstWhere((e) => e.name == 'notes.txt');
    final photo = store.entries.firstWhere((e) => e.name == 'photo.jpg');
    // Copy two files, then enter Documents and paste.
    store.copyEntries([notes, photo], cut: false);
    expect(store.hasClipboard, isTrue);
    expect(store.clipboardIsCut, isFalse);
    await store.openEntry(
      store.entries.firstWhere((e) => e.name == 'Documents'),
    );
    final first = await store.paste();
    expect(first.pasted, 2);
    expect(
      store.entries.map((e) => e.name),
      containsAll(['notes.txt', 'photo.jpg']),
    );
    // A copy stays on the clipboard; pasting again skips both names.
    final again = await store.paste();
    expect(again.pasted, 0);
    expect(again.skipped, unorderedEquals(['notes.txt', 'photo.jpg']));
    expect(store.entries.where((e) => e.name == 'notes.txt'), hasLength(1));
    // A cut moves: back at the root, cut the backup, paste it into
    // Documents; the clipboard is empty afterwards.
    await store.up();
    final backup = store.entries.firstWhere(
      (e) => e.name == 'backup-2026-12-11.tar',
    );
    store.copyEntries([backup], cut: true);
    await store.openEntry(
      store.entries.firstWhere((e) => e.name == 'Documents'),
    );
    final moved = await store.paste();
    expect(moved.pasted, 1);
    expect(store.hasClipboard, isFalse);
    expect(store.clipboardIsCut, isFalse);
    await store.up();
    expect(
      store.entries.map((e) => e.name),
      isNot(contains('backup-2026-12-11.tar')),
    );
    // A cut with a conflict keeps exactly the skipped entries for another
    // try elsewhere.
    store.copyEntries([
      store.entries.firstWhere((e) => e.name == 'notes.txt'),
    ], cut: true);
    await store.openEntry(
      store.entries.firstWhere((e) => e.name == 'Documents'),
    );
    final conflict = await store.paste();
    expect(conflict.pasted, 0);
    expect(conflict.skipped, ['notes.txt']);
    expect(store.hasClipboard, isTrue);
    expect(store.clipboardIsCut, isTrue);
    expect(store.clipboard.single.name, 'notes.txt');
    // Pasting at the same directory as the source is a conflict too (a
    // name the directory has), so nothing is duplicated over itself.
    await store.up();
    final same = await store.paste();
    expect(same.pasted, 0);
    expect(same.skipped, ['notes.txt']);
    // A failure on one entry reports the rest and keeps the failed ones:
    // a fresh folder for the cut notes.txt, which the backend refuses.
    await store.up();
    await store.createFolder('Fails');
    await store.openEntry(store.entries.firstWhere((e) => e.name == 'Fails'));
    backend.failOn = 'notes.txt';
    await expectLater(
      store.paste(),
      throwsA(
        isA<LocalPasteFailure>()
            .having((e) => e.result.failed, 'failed', ['notes.txt'])
            .having((e) => e.message, 'message', contains('refused')),
      ),
    );
    expect(store.clipboard.single.name, 'notes.txt');
  });

  test('controller: the download-location picker\'s controller never prepares the backend again', () async {
    final backend = _FailingBackend();
    final main = LocalFilesController(backend: backend);
    await main.start();
    expect(backend.prepared, 1);
    final picker = LocalFilesController(backend: backend, prepare: false);
    await picker.start();
    expect(backend.prepared, 1, reason: 'upload copies in flight stay');
    expect(picker.directory?.root.kind, LocalRootKind.app);
  });

  test('controller: locations are the app storage, the phone storage (even unauthorized) and the authorized folders', () async {
    androidSafOverride = true;
    final backend = _AccessMemory();
    final store = LocalFilesController(backend: backend);
    await store.start();
    expect(store.locations.map((l) => l.name), ['应用内部存储', '手机内部存储']);
    expect(store.storageAvailable, isFalse);
    backend.access = AllFilesAccess(
      supported: true,
      granted: true,
      root: backend.storage.path,
    );
    await store.refreshRoots();
    expect(store.locations.map((l) => l.name), ['应用内部存储', '手机内部存储']);
    expect(store.storageAvailable, isTrue);
    expect(identical(store.locations[1], store.storageRoot), isTrue);
    expect(store.locations[1].path, backend.storage.path);
    // Authorized folders follow the two fixed locations.
    backend.trees.add(
      LocalRoot(
        id: 'content://t/tree/x',
        name: '手机内部存储/Download',
        kind: LocalRootKind.tree,
        uri: 'content://t/tree/x',
      ),
    );
    await store.refreshRoots();
    expect(store.locations.map((l) => l.name), [
      '应用内部存储',
      '手机内部存储',
      '手机内部存储/Download',
    ]);
    // Not Android: only what the backend lists, no phone-storage entry.
    androidSafOverride = null;
    expect(store.locations.map((l) => l.name), ['应用内部存储', '手机内部存储/Download']);
  });

  test('device: files and folders copy or move by path; a name the target has is refused', () async {
    final dir = temp('transfer');
    addTearDown(() => dir.deleteSync(recursive: true));
    final source = Directory('${dir.path}/src')..createSync();
    final target = Directory('${dir.path}/dst')..createSync();
    File('${source.path}/a.txt').writeAsStringSync('a');
    Directory('${source.path}/inner').createSync();
    File('${source.path}/inner/b.txt').writeAsStringSync('b');
    final backend = PlatformLocalStorage();
    final to = LocalDirectory(
      LocalRoot(
        id: 'dst',
        name: 'dst',
        kind: LocalRootKind.app,
        path: target.path,
      ),
      '',
    );
    final a = LocalEntry(
      name: 'a.txt',
      directory: false,
      path: '${source.path}/a.txt',
    );
    final inner = LocalEntry(
      name: 'inner',
      directory: true,
      path: '${source.path}/inner',
    );
    // Copy a file, copy a folder with its contents.
    await backend.transferEntry(a, to, move: false);
    expect(File('${target.path}/a.txt').readAsStringSync(), 'a');
    expect(File('${source.path}/a.txt').existsSync(), isTrue);
    await backend.transferEntry(inner, to, move: false);
    expect(File('${target.path}/inner/b.txt').readAsStringSync(), 'b');
    expect(Directory('${source.path}/inner').existsSync(), isTrue);
    // Never overwrite.
    await expectLater(
      backend.transferEntry(a, to, move: false),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('目标已存在'),
        ),
      ),
    );
    expect(File('${target.path}/a.txt').readAsStringSync(), 'a');
    // The copies are cleared; a move then relocates the source.
    File('${target.path}/a.txt').deleteSync();
    Directory('${target.path}/inner').deleteSync(recursive: true);
    await backend.transferEntry(inner, to, move: true);
    expect(File('${target.path}/inner/b.txt').readAsStringSync(), 'b');
    expect(Directory('${source.path}/inner').existsSync(), isFalse);
    await backend.transferEntry(a, to, move: true);
    expect(File('${target.path}/a.txt').readAsStringSync(), 'a');
    expect(File('${source.path}/a.txt').existsSync(), isFalse);
    // A target without a path (and no tree grant) cannot take anything.
    await expectLater(
      backend.transferEntry(
        a,
        const LocalDirectory(
          LocalRoot(
            id: 'u',
            name: 'u',
            kind: LocalRootKind.tree,
            uri: 'content://t/tree/x',
          ),
          '',
        ),
        move: false,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('只能通过系统授权访问'),
        ),
      ),
    );
  });

  test('Android: a document only reachable by URI is pasted through a cache copy that is dropped afterwards; a folder cannot', () async {
    androidSafOverride = true;
    final dir = temp('uri-transfer');
    addTearDown(() => dir.deleteSync(recursive: true));
    final cache = File('${dir.path}/local-upload/1-notes.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('n');
    final calls = mock((call) async {
      if (call.method == 'copyDocumentToCache') {
        return {'path': cache.path, 'name': 'notes.txt'};
      }
      return null;
    });
    final backend = PlatformLocalStorage();
    final target = LocalDirectory(
      LocalRoot(
        id: 'app',
        name: '应用内部存储',
        kind: LocalRootKind.app,
        path: '${dir.path}/app',
      ),
      '',
    );
    Directory(target.path!).createSync();
    final document = LocalEntry(
      name: 'notes.txt',
      directory: false,
      uri: 'content://t/tree/x/document/1',
      path: '/storage/emulated/0/Download/notes.txt',
      mime: 'text/plain',
    );
    await backend.transferEntry(document, target, move: false);
    expect(calls.map((c) => c.method), ['copyDocumentToCache']);
    expect(File('${target.path}/notes.txt').readAsStringSync(), 'n');
    expect(
      cache.existsSync(),
      isFalse,
      reason: 'the temporary copy is dropped',
    );
    // A folder only reachable by URI cannot be copied whole.
    await expectLater(
      backend.transferEntry(
        LocalEntry(
          name: 'Docs',
          directory: true,
          uri: 'content://t/tree/x/document/2',
        ),
        target,
        move: false,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('请进入后选择文件'),
        ),
      ),
    );
  });

  test('Android: into an authorized directory a readable file is streamed in through the tree; a folder is refused; a cut removes the source document', () async {
    androidSafOverride = true;
    final dir = temp('tree-transfer');
    addTearDown(() => dir.deleteSync(recursive: true));
    File('${dir.path}/a.txt').writeAsStringSync('a');
    final cacheFile = File('${dir.path}/local-upload/2-notes.txt');
    final calls = mock(
      (call) async => switch (call.method) {
        'writeTreeDocument' => 'a.txt',
        'copyDocumentToCache' => {'path': cacheFile.path, 'name': 'notes.txt'},
        _ => 'deleted',
      },
    );
    final backend = PlatformLocalStorage();
    final tree = LocalDirectory(
      const LocalRoot(
        id: 'content://t/tree/primary%3ADownload',
        name: '手机内部存储/Download',
        kind: LocalRootKind.tree,
        uri: 'content://t/tree/primary%3ADownload',
        path: '/storage/emulated/0/Download',
      ),
      'HSPTerm',
      parentUri: 'content://t/tree/primary%3ADownload/document/primary%3ADownload%2FHSPTerm',
    );
    final file = LocalEntry(
      name: 'a.txt',
      directory: false,
      path: '${dir.path}/a.txt',
      mime: 'text/plain',
    );
    await backend.transferEntry(file, tree, move: true);
    expect(calls.single.method, 'writeTreeDocument');
    expect(calls.single.arguments, {
      'tree': 'content://t/tree/primary%3ADownload',
      'parent': 'content://t/tree/primary%3ADownload/document/primary%3ADownload%2FHSPTerm',
      'path': '${dir.path}/a.txt',
      'name': 'a.txt',
      'mime': 'text/plain',
    });
    // A path-based source is removed by path after the move: no channel call.
    expect(File('${dir.path}/a.txt').existsSync(), isFalse);
    // A folder cannot be written whole through the tree API.
    Directory('${dir.path}/folder').createSync();
    await expectLater(
      backend.transferEntry(
        LocalEntry(name: 'folder', directory: true, path: '${dir.path}/folder'),
        tree,
        move: false,
      ),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('无法放入授权目录'),
        ),
      ),
    );
    // A URI-only source in the same tree: copied through the cache, then
    // the source document is deleted for a move.
    final cache = cacheFile
      ..createSync(recursive: true)
      ..writeAsStringSync('n');
    calls.clear();
    await backend.transferEntry(
      LocalEntry(
        name: 'notes.txt',
        directory: false,
        uri: 'content://t/tree/primary%3ADownload/document/primary%3ADownload%2Fnotes.txt',
        mime: 'text/plain',
      ),
      tree,
      move: true,
    );
    expect(calls.map((c) => c.method), [
      'copyDocumentToCache',
      'writeTreeDocument',
      'deleteTreeDocument',
    ]);
    expect(cache.existsSync(), isFalse);
  });

  test('Android: 新建文件 creates an empty file by path, refuses an existing name, and streams an empty document into a tree', () async {
    androidSafOverride = true;
    final dir = temp('new-file');
    addTearDown(() => dir.deleteSync(recursive: true));
    final calls = mock(
      (call) async => call.method == 'writeTreeDocument' ? 'new.txt' : null,
    );
    final backend = PlatformLocalStorage();
    final at = LocalDirectory(
      LocalRoot(
        id: 'app',
        name: '应用内部存储',
        kind: LocalRootKind.app,
        path: dir.path,
      ),
      '',
    );
    final created = await backend.createFile(at, 'new.txt');
    expect(created?.path, '${dir.path}/new.txt');
    expect(File('${dir.path}/new.txt').existsSync(), isTrue);
    expect(File('${dir.path}/new.txt').lengthSync(), 0);
    await expectLater(
      backend.createFile(at, 'new.txt'),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', contains('已存在')),
      ),
    );
    // In an authorized directory: an empty document streamed in.
    await backend.createFile(
      const LocalDirectory(
        LocalRoot(
          id: 'content://t/tree/primary%3ADownload',
          name: '手机内部存储/Download',
          kind: LocalRootKind.tree,
          uri: 'content://t/tree/primary%3ADownload',
        ),
        '',
      ),
      'note.txt',
    );
    expect(calls.single.method, 'writeTreeDocument');
    expect(calls.single.arguments['name'], 'note.txt');
    expect(
      File(calls.single.arguments['path'] as String).existsSync(),
      isFalse,
      reason: 'the empty source is cleaned up',
    );
  });
}

/// Memory storage that can be told to refuse one name and counts prepare().
class _FailingBackend extends MemoryLocalStorage {
  int prepared = 0;
  String? failOn;
  @override
  Future<void> prepare() async {
    prepared++;
  }

  @override
  Future<void> transferEntry(
    LocalEntry entry,
    LocalDirectory destination, {
    required bool move,
  }) async {
    if (entry.name == failOn) throw StateError('refused: ${entry.name}');
    return super.transferEntry(entry, destination, move: move);
  }
}

/// A phone whose \"所有文件访问权限\" the test flips, with authorized folders.
class _AccessMemory extends MemoryLocalStorage {
  final storage = Directory.systemTemp.createTempSync('hspterm-locations-');
  AllFilesAccess access = const AllFilesAccess(supported: true, granted: false);
  final trees = <LocalRoot>[];
  @override
  Future<AllFilesAccess> allFilesAccess() async => access;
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
    ...trees,
  ];
}
