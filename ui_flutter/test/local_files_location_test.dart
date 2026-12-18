//! The 本地文件 panel remembers where it last stood on this device: the
//! root (应用内部存储 / 手机内部存储 / a U 盘 / an authorized folder) and
//! the path inside it, kept in a real file beside the vault. A restart
//! returns there; a place that no longer exists (a drive pulled out, a
//! grant revoked, a folder deleted) falls back to the app root and says
//! so once. The download-location picker never touches the memory.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart';
import 'package:hspterm/platform/android_file.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/local_files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/workbench/local_files_model.dart';
import 'package:hspterm/workbench/local_location_memory.dart';

/// The prototype storage with the Android 11+ grant state and removable
/// volumes; a directory named in [gone] no longer exists (its listing
/// fails like a deleted folder's would).
class _Phone extends MemoryLocalStorage {
  AllFilesAccess access = const AllFilesAccess(supported: true, granted: true);
  final gone = <String>{};
  int requested = 0;

  @override
  Future<AllFilesAccess> allFilesAccess() async => access;
  @override
  Future<bool> requestAllFilesAccess() async {
    requested++;
    return false;
  }

  @override
  Future<List<LocalRoot>> roots() async {
    final result = <LocalRoot>[appRoot];
    if (access.granted) {
      result.add(
        LocalRoot(
          id: 'storage',
          name: '手机内部存储',
          kind: LocalRootKind.storage,
          path: '/storage/emulated/0',
        ),
      );
    }
    result.addAll((await super.roots()).skip(1));
    return result;
  }

  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async {
    if (gone.contains('${directory.root.id}/${directory.relative}')) {
      throw StateError('目录已不存在');
    }
    return super.list(directory);
  }
}

Future<void> _until(bool Function() condition) async {
  for (var n = 0; n < 200 && !condition(); n++) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  expect(condition(), true, reason: 'the location file was not written');
}

FileLocalLocationMemory _memoryAt(Directory dir) =>
    FileLocalLocationMemory(directory: () async => dir);

Map<String, dynamic>? _stored(Directory dir) {
  final file = File('${dir.path}/local-files-location.json');
  if (!file.existsSync()) return null;
  return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
}

LocalRoot _root(LocalFilesController store, String id) =>
    store.roots.firstWhere((r) => r.id == id);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('hspterm-local-location-');
  });
  tearDown(() async {
    androidSafOverride = null;
    touchShellOverride = null;
    quietNoticeNotifier.value = null;
    await dir.delete(recursive: true);
  });

  group('the stored document', () {
    test(
      'parses a valid location; a name that is missing falls back to the id',
      () {
        final parsed = parseRememberedLocalLocation(
          jsonEncode({
            'version': 1,
            'location': {
              'root': 'volume:/storage/1234-ABCD',
              'relative': 'DCIM',
            },
          }),
        );
        expect(parsed?.rootId, 'volume:/storage/1234-ABCD');
        expect(parsed?.relative, 'DCIM');
        expect(parsed?.name, 'volume:/storage/1234-ABCD');
      },
    );

    test('rejects another version, a damaged file and a path that is not a plain relative one', () {
      expect(parseRememberedLocalLocation('not json'), isNull);
      expect(
        parseRememberedLocalLocation(
          jsonEncode({
            'version': 2,
            'location': {'root': 'app'},
          }),
        ),
        isNull,
      );
      for (final bad in ['/DCIM', '../etc', 'DCIM/..', 'DCIM//x', 'a\\b']) {
        expect(
          parseRememberedLocalLocation(
            jsonEncode({
              'version': 1,
              'location': {'root': 'app', 'relative': bad},
            }),
          ),
          isNull,
          reason: bad,
        );
      }
      expect(
        parseRememberedLocalLocation(
          jsonEncode({
            'version': 1,
            'location': {'root': '', 'relative': ''},
          }),
        ),
        isNull,
      );
    });

    test('a missing or damaged file loads as no memory; a write replaces it atomically', () async {
      final memory = _memoryAt(dir);
      expect(await memory.load(), isNull);
      File('${dir.path}/local-files-location.json').writeAsStringSync('{');
      expect(await memory.load(), isNull);
      const value = RememberedLocalLocation(
        rootId: 'demo',
        name: '手机内部存储/Download',
        relative: 'Documents',
      );
      await memory.save(value);
      expect(await memory.load(), value);
      expect(
        File('${dir.path}/local-files-location.json.tmp').existsSync(),
        false,
      );
    });

    test('rapid saves (one per directory shown, none awaited) never splice; the record ends on the last one', () async {
      final memory = _memoryAt(dir);
      // Five writers at a time, none awaited by its caller.
      for (var batch = 0; batch < 8; batch++) {
        final first = batch * 5;
        final writes = [
          for (var i = first; i < first + 5; i++)
            memory.save(
              RememberedLocalLocation(
                rootId: 'app',
                name: '应用内部存储',
                relative: 'd$i',
              ),
            ),
        ];
        await Future.wait(writes);
        // The record is a complete document and names the last write.
        expect((await memory.load())?.relative, 'd${first + 4}');
      }
      expect(
        await memory.load(),
        const RememberedLocalLocation(
          rootId: 'app',
          name: '应用内部存储',
          relative: 'd39',
        ),
      );
    });
  });

  test('controller: a restart returns to the folder last shown; reopening within a run keeps the place', () async {
    final first = LocalFilesController(
      backend: MemoryLocalStorage(),
      locationMemory: _memoryAt(dir),
    );
    await first.start();
    expect(first.directory?.root.id, 'app', reason: 'nothing remembered yet');
    expect(first.fallbackNotice, isNull);
    await first.navigate(LocalDirectory(_root(first, 'demo'), 'Documents'));
    await _until(() => _stored(dir)?['location'] != null);
    expect(_stored(dir)?['location'], {
      'root': 'demo',
      'name': '手机内部存储/Download',
      'relative': 'Documents',
    });
    // Reopening the panel in the same run: the controller still stands there.
    await first.start();
    expect(first.directory?.displayPath, '/手机内部存储/Download/Documents');
    // After a restart (a new controller over the same file): back there,
    // no notice, no error, and the back history starts clean.
    final second = LocalFilesController(
      backend: MemoryLocalStorage(),
      locationMemory: _memoryAt(dir),
    );
    await second.start();
    expect(second.directory?.root.id, 'demo');
    expect(second.directory?.relative, 'Documents');
    expect(second.fallbackNotice, isNull);
    expect(second.error, isNull);
    expect(second.back, isEmpty);
    // An explicit reveal (a download's folder) wins over the memory; a
    // path no root contains leaves the panel where it would have started.
    final third = LocalFilesController(
      backend: MemoryLocalStorage(),
      locationMemory: _memoryAt(dir),
    );
    await third.start(openPath: '/nonexistent/place');
    expect(third.directory?.displayPath, '/手机内部存储/Download/Documents');
    expect(third.fallbackNotice, isNull);
  });

  test('controller: a U 盘 pulled out — or an authorized folder revoked — falls back to the app root and says so', () async {
    androidSafOverride = true;
    final backend = _Phone();
    final usb = LocalRoot(
      id: 'volume:/storage/1234-ABCD',
      name: 'U 盘 Kingston',
      kind: LocalRootKind.volume,
      path: '/storage/1234-ABCD',
    );
    backend.mountedVolumes = [usb];
    final first = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await first.start();
    await first.navigate(const LocalDirectory(usbRoot, 'DCIM'));
    await _until(() => _stored(dir)?['location']?['root'] == usb.id);
    // The drive left before the next run.
    backend.mountedVolumes = [];
    final second = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await second.start();
    expect(second.directory?.root.id, 'app');
    expect(second.fallbackNotice, '上次的位置「U 盘 Kingston」已不可用，已回到应用内部存储');
    expect(second.error, isNull);
    expect(
      backend.requested,
      0,
      reason: 'no authorization is opened on the way',
    );
    // The fallback is the remembered place now: the next run starts clean.
    await _until(() => _stored(dir)?['location']?['root'] == 'app');
    final third = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await third.start();
    expect(third.fallbackNotice, isNull);
    // An authorized folder whose grant was revoked: the same fallback.
    final demo = _root(third, 'demo');
    await third.navigate(LocalDirectory(demo, 'Documents'));
    await _until(() => _stored(dir)?['location']?['root'] == 'demo');
    await backend.releaseRoot(demo);
    final fourth = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await fourth.start();
    expect(fourth.directory?.root.id, 'app');
    expect(fourth.fallbackNotice, contains('手机内部存储/Download'));
    expect(fourth.fallbackNotice, contains('应用内部存储'));
  });

  test('controller: 手机内部存储 remembered, the 所有文件访问权限 turned off since — the app root, no authorization prompt', () async {
    androidSafOverride = true;
    final backend = _Phone();
    final first = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await first.start();
    await first.navigate(LocalDirectory(_root(first, 'storage'), 'Download'));
    await _until(() => _stored(dir)?['location']?['root'] == 'storage');
    // The permission was revoked in the system settings.
    backend.access = const AllFilesAccess(supported: true, granted: false);
    final second = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await second.start();
    expect(second.directory?.root.id, 'app');
    expect(second.fallbackNotice, '上次的位置「手机内部存储」已不可用，已回到应用内部存储');
    expect(backend.requested, 0);
    expect(second.error, isNull);
  });

  test('controller: a folder deleted since — back to the root that still exists, told', () async {
    final backend = _Phone()..access = AllFilesAccess.none;
    final first = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await first.start();
    await first.createFolder('Trips');
    await first.navigate(LocalDirectory(_root(first, 'app'), 'Trips'));
    await _until(() => _stored(dir)?['location']?['relative'] == 'Trips');
    // The folder was deleted elsewhere before the next run; the app root
    // itself is gone too in this fixture's listing terms only for Trips.
    backend.gone.add('app/Trips');
    final second = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await second.start();
    expect(second.directory?.root.id, 'app');
    expect(second.directory?.relative, '');
    expect(second.fallbackNotice, '上次的目录已不存在，已回到「应用内部存储」');
    expect(second.error, isNull, reason: 'the listing failure is not bannered');
    // A root whose listing fails entirely: the app root, when it is another root.
    final demo = _root(second, 'demo');
    await second.navigate(LocalDirectory(demo, ''));
    await _until(() => _stored(dir)?['location']?['root'] == 'demo');
    backend.gone.add('demo/');
    final third = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await third.start();
    expect(third.directory?.root.id, 'app');
    expect(third.fallbackNotice, '上次的位置「手机内部存储/Download」已不可用，已回到应用内部存储');
    expect(third.error, isNull);
  });

  test('controller: a remembered folder inside an authorized tree that was deleted — the tree\'s root, told; one still there — back in it', () async {
    final backend = _TreeBackend();
    final first = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await first.start();
    await first.navigate(LocalDirectory(backend.tree, 'a'));
    expect(first.directory?.parentUri, 'content://t/document/a');
    await _until(() => _stored(dir)?['location']?['relative'] == 'a');
    // Still there after the restart: back inside, through its document.
    final second = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await second.start();
    expect(second.directory?.root.id, backend.tree.id);
    expect(second.directory?.relative, 'a');
    expect(second.directory?.parentUri, 'content://t/document/a');
    expect(second.fallbackNotice, isNull);
    // Deleted elsewhere since: the tree's root, told; the root's own
    // listing is never shown under the remembered path's name.
    backend.gone.add('a');
    final third = LocalFilesController(
      backend: backend,
      locationMemory: _memoryAt(dir),
    );
    await third.start();
    expect(third.directory?.root.id, backend.tree.id);
    expect(third.directory?.relative, '');
    expect(third.directory?.parentUri, isNull);
    expect(third.fallbackNotice, '上次的目录已不存在，已回到「手机内部存储」');
    expect(third.error, isNull);
  });

  test('controller without a memory (the download-location picker) neither restores nor writes', () async {
    // The main panel left the device standing on the demo tree.
    final memory = _memoryAt(dir);
    await memory.save(
      const RememberedLocalLocation(
        rootId: 'demo',
        name: '手机内部存储/Download',
        relative: 'Documents',
      ),
    );
    final picker = LocalFilesController(
      backend: MemoryLocalStorage(),
      prepare: false,
    );
    await picker.start();
    expect(
      picker.directory?.root.id,
      'app',
      reason: 'the picker starts at the app root',
    );
    await picker.navigate(LocalDirectory(_root(picker, 'app'), ''));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect((await memory.load())?.relative, 'Documents', reason: 'untouched');
  });

  testWidgets(
    'panel: the fallback is told once as a warning, then the app root is shown',
    (tester) async {
      touchShellOverride = true;
      // Process memory stands in for the file here: the widget clock does
      // not let file I/O complete (the controller tests cover the file).
      final memory = MemoryLocalLocationMemory()
        ..value = const RememberedLocalLocation(
          rootId: 'volume:/storage/1234-ABCD',
          name: 'U 盘 Kingston',
          relative: 'DCIM',
        );
      final backend = MemoryLocalStorage();
      final m = WorkbenchModel()..demo();
      m.localStore = LocalFilesController(
        backend: backend,
        locationMemory: memory,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: AnimatedBuilder(
            animation: Listenable.merge([m, m.localStore]),
            builder: (_, _) => Scaffold(
              body: SizedBox(width: 400, child: LocalFilesPanel(model: m)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.root.id, 'app');
      expect(
        find.text('上次的位置「U 盘 Kingston」已不可用，已回到应用内部存储'),
        findsOneWidget,
        reason: 'a warning SnackBar, once',
      );
      expect(m.localStore.fallbackNotice, isNull, reason: 'told once');
      expect(find.byKey(const ValueKey('local-files-error')), findsNothing);
      // The next rebuild shows nothing again.
      await tester.pumpAndSettle();
      expect(m.localStore.fallbackNotice, isNull);
      expect(
        find.text('上次的位置「U 盘 Kingston」已不可用，已回到应用内部存储'),
        findsOneWidget,
        reason: 'the SnackBar of the one notice is still up',
      );
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );
}

/// An authorized tree: the folder `a` at its root (with its document),
/// `b` inside it; a folder named in [gone] was deleted elsewhere.
class _TreeBackend extends MemoryLocalStorage {
  final tree = LocalRoot(
    id: 'content://t/tree/primary',
    name: '手机内部存储',
    kind: LocalRootKind.tree,
    uri: 'content://t/tree/primary',
  );
  final gone = <String>{};

  @override
  Future<List<LocalRoot>> roots() async => [appRoot, tree];

  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async {
    if (directory.root.id == appRoot.id) return super.list(directory);
    final inside = directory.relative;
    return switch (inside) {
      '' when !gone.contains('a') => [
        LocalEntry(name: 'a', directory: true, uri: 'content://t/document/a'),
      ],
      'a' when !gone.contains('a') => [
        LocalEntry(name: 'b', directory: true, uri: 'content://t/document/b'),
      ],
      _ => const [],
    };
  }
}

/// The drive of the volume test; its path is only a label here.
const usbRoot = LocalRoot(
  id: 'volume:/storage/1234-ABCD',
  name: 'U 盘 Kingston',
  kind: LocalRootKind.volume,
  path: '/storage/1234-ABCD',
);
