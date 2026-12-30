import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/android_file.dart';
import 'package:hspterm/platform/desktop_places.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/prototype/design.dart';
import 'package:hspterm/prototype/local_files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/workbench/local_directory_memory.dart';
import 'package:hspterm/workbench/local_files_model.dart';
import 'package:hspterm/workbench/local_location_memory.dart';

/// The 本地文件 panel's roots on a desktop: the shell's well-known folders
/// (主目录, 下载, 桌面, 文档) and every mounted drive letter — a U 盘 among
/// them, marked removable — beside the app's own directory; the directories
/// opened lately under a 最近打开 section, remembered on the device; the
/// location memory finding its root among them; and none of it on Android.

/// The desktop as the shell reports it: real host directories for the four
/// folders and for the two drive letters, each drive removable from the
/// list the way a U 盘 is pulled out.
class _Places implements DesktopPlaces {
  _Places() {
    home = Directory.systemTemp.createTempSync('hspterm-roots-home-');
    downloads = Directory.systemTemp.createTempSync('hspterm-roots-dl-');
    desktop = Directory.systemTemp.createTempSync('hspterm-roots-desk-');
    documents = Directory.systemTemp.createTempSync('hspterm-roots-docs-');
    fixed = Directory.systemTemp.createTempSync('hspterm-roots-c-');
    usb = Directory.systemTemp.createTempSync('hspterm-roots-e-');
  }
  late final Directory home, downloads, desktop, documents, fixed, usb;
  int asked = 0;
  bool usbGone = false;

  @override
  Future<List<DesktopPlace>> places() async {
    asked++;
    return [
      DesktopPlace(id: 'home', name: '主目录', path: home.path),
      DesktopPlace(id: 'downloads', name: '下载', path: downloads.path),
      DesktopPlace(id: 'desktop', name: '桌面', path: desktop.path),
      DesktopPlace(id: 'documents', name: '文档', path: documents.path),
    ];
  }

  @override
  Future<List<DesktopDrive>> drives() async {
    asked++;
    return [
      const DesktopDrive(path: 'C:'),
      if (!usbGone) const DesktopDrive(path: 'E:', removable: true),
    ];
  }

  void cleanup() {
    for (final dir in [home, downloads, desktop, documents, fixed, usb]) {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    }
  }
}

/// The storage over the fake places. A drive root spells its letter the
/// way the product does (`C:`, `E:`); the host has a directory behind each
/// letter instead of a volume, so the listing of a drive goes there.
class _DesktopStorage extends PlatformLocalStorage {
  _DesktopStorage(this.places_) : super(places: places_);
  final _Places places_;

  String _hostPath(LocalDirectory directory) {
    final base = switch (directory.root.id) {
      'drive:C:' => places_.fixed.path,
      'drive:E:' => places_.usb.path,
      _ => directory.path,
    };
    if (base == null) throw StateError('no host directory behind this root');
    return directory.relative.isEmpty ? base : '$base/${directory.relative}';
  }

  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async {
    final base = _hostPath(directory);
    return [
      for (final entity in Directory(base).listSync())
        LocalEntry(
          name: entity.uri.pathSegments.last,
          directory: entity is Directory,
          path: entity.path,
        ),
    ];
  }

  @override
  String? directPath(LocalEntry entry) => entry.path;
}

/// The places spelled the way Windows spells them (no host directory
/// behind them: revealPath resolves by text and the listing is the
/// banner's to report).
class _SpelledPlaces implements DesktopPlaces {
  @override
  Future<List<DesktopPlace>> places() async => const [
    DesktopPlace(id: 'home', name: '主目录', path: r'C:\Users\me'),
    DesktopPlace(id: 'downloads', name: '下载', path: r'C:\Users\me\Downloads'),
    DesktopPlace(id: 'desktop', name: '桌面', path: r'C:\Users\me\Desktop'),
    DesktopPlace(id: 'documents', name: '文档', path: r'C:\Users\me\Documents'),
  ];

  @override
  Future<List<DesktopDrive>> drives() async => const [DesktopDrive(path: 'C:')];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => androidSafOverride = null);

  test('desktop roots: the well-known folders, then the drive letters (a U 盘 marked), then the app directory', () async {
    androidSafOverride = null;
    final places = _Places();
    addTearDown(places.cleanup);
    final backend = PlatformLocalStorage(places: places);
    final roots = await backend.roots();
    expect(roots.map((r) => r.id), [
      'home',
      'downloads',
      'desktop',
      'documents',
      'drive:C:',
      'drive:E:',
      'app',
    ]);
    expect(roots.map((r) => r.kind), [
      LocalRootKind.home,
      LocalRootKind.downloads,
      LocalRootKind.desktop,
      LocalRootKind.documents,
      LocalRootKind.drive,
      LocalRootKind.drive,
      LocalRootKind.app,
    ]);
    expect(roots.map((r) => r.name), [
      '主目录',
      '下载',
      '桌面',
      '文档',
      'C:',
      'E:',
      '应用数据目录',
    ]);
    expect(roots[4].removable, isFalse);
    expect(roots[5].removable, isTrue, reason: 'the U 盘 is told apart');
    expect(roots[4].path, 'C:');
    // A drive root is a letter; the filesystem path completes it to the
    // root (`C:/`), never the drive-relative `C:` alone.
    expect(LocalDirectory(roots[4], '').path, 'C:/');
    expect(LocalDirectory(roots[4], 'Users').path, 'C:/Users');
    expect(LocalDirectory(roots[4], 'Users').displayPath, 'C:/Users');
    expect(LocalDirectory(roots[0], '').displayPath, '/主目录');
    // Read afresh every time: a drive pulled out leaves the roots.
    places.usbGone = true;
    expect(
      (await backend.roots()).map((r) => r.id),
      isNot(contains('drive:E:')),
    );
  });

  test('Android never asks the desktop for its places: the app storage and the SAF trees only', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('hspterm/android_file');
    messenger.setMockMethodCallHandler(
      channel,
      (call) async =>
          call.method == 'allFilesAccess' ? <Object?, Object?>{} : [],
    );
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    androidSafOverride = true;
    final places = _Places();
    addTearDown(places.cleanup);
    final roots = await PlatformLocalStorage(places: places).roots();
    expect(places.asked, 0);
    expect(roots.map((r) => r.kind), [LocalRootKind.app]);
  });

  test('the panel lists every desktop root; the remembered location restores by root id, a drive folder included', () async {
    androidSafOverride = null;
    final places = _Places();
    addTearDown(places.cleanup);
    final backend = _DesktopStorage(places);
    final store = LocalFilesController(
      backend: backend,
      locationMemory: MemoryLocalLocationMemory(),
    );
    await store.start();
    expect(store.locations.map((r) => r.id), [
      'home',
      'downloads',
      'desktop',
      'documents',
      'drive:C:',
      'drive:E:',
      'app',
    ]);
    // Standing on the fixed disk's folder when the app closed: the next
    // start finds the root by its id and the folder inside it.
    Directory('${places.fixed.path}/Projects').createSync();
    await store.navigate(LocalDirectory(store.roots[4], ''));
    await store.openEntry(
      store.entries.firstWhere((e) => e.name == 'Projects'),
    );
    expect(store.directory?.root.id, 'drive:C:');
    expect(store.directory?.relative, 'Projects');
    final again = LocalFilesController(
      backend: backend,
      locationMemory: store.locationMemory,
    );
    await again.start();
    expect(again.directory?.root.id, 'drive:C:');
    expect(again.directory?.relative, 'Projects');
    expect(again.fallbackNotice, isNull);
    store.dispose();
    again.dispose();
  });

  test('最近打开: every folder opened on a desktop is remembered, newest first, capped, never a root itself; a U 盘 pulled out takes its folders off the list; the list survives a restart', () async {
    androidSafOverride = null;
    final places = _Places();
    addTearDown(places.cleanup);
    final backend = _DesktopStorage(places);
    for (final name in ['a', 'b', 'c']) {
      Directory('${places.downloads.path}/$name').createSync();
    }
    Directory('${places.usb.path}/on-usb').createSync();
    final memory = MemoryLocalRecentMemory();
    final store = LocalFilesController(
      backend: backend,
      recentMemory: memory,
      locationMemory: MemoryLocalLocationMemory(),
    );
    await store.start();
    expect(store.recentLocations, isEmpty);
    final downloads = store.roots.firstWhere((r) => r.id == 'downloads');
    final usb = store.roots.firstWhere((r) => r.id == 'drive:E:');
    // A root of the menu is not repeated under 最近打开.
    await store.navigate(LocalDirectory(downloads, ''));
    expect(store.recentLocations, isEmpty);
    await store.navigate(LocalDirectory(downloads, 'a'));
    await store.navigate(LocalDirectory(downloads, 'b'));
    expect(store.recentLocations.map((r) => r.relative), ['b', 'a']);
    // Opening a again moves it to the front, once.
    await store.navigate(LocalDirectory(downloads, 'a'));
    expect(store.recentLocations.map((r) => r.relative), ['a', 'b']);
    expect(store.recents, hasLength(2));
    // A folder on the U 盘 is remembered by the drive's id; the drive
    // gone, the entry waits until it is back.
    await store.navigate(LocalDirectory(usb, 'on-usb'));
    expect(store.recentLocations.map((r) => '${r.rootId}/${r.relative}'), [
      'drive:E:/on-usb',
      'downloads/a',
      'downloads/b',
    ]);
    places.usbGone = true;
    await store.refreshRoots();
    expect(store.recentLocations.map((r) => r.relative), ['a', 'b']);
    expect(
      await store.openRecent(
        const RememberedLocalLocation(
          rootId: 'drive:E:',
          name: 'E:',
          relative: 'on-usb',
        ),
      ),
      isFalse,
      reason: 'the root is gone: told, not navigated',
    );
    places.usbGone = false;
    await store.refreshRoots();
    expect(store.recentLocations, hasLength(3));
    expect(
      await store.openRecent(
        const RememberedLocalLocation(
          rootId: 'drive:E:',
          name: 'E:',
          relative: 'on-usb',
        ),
      ),
      isTrue,
    );
    expect(store.directory?.root.id, 'drive:E:');
    // The list is capped: the oldest folder gives way.
    for (final name in ['c', 'a', 'b', 'c', 'a', 'b', 'c']) {
      await store.navigate(LocalDirectory(downloads, name));
    }
    expect(store.recents.length, LocalRecentMemory.limit);
    expect(store.recentLocations.first.relative, 'c');
    // The next start on this device has the list.
    final restart = LocalFilesController(
      backend: backend,
      recentMemory: memory,
    );
    await restart.start();
    expect(restart.recents.length, LocalRecentMemory.limit);
    expect(
      restart.recentLocations.map((r) => r.relative),
      containsAll(['a', 'b', 'c']),
    );
    store.dispose();
    restart.dispose();
  });

  test('a panel standing on a U 盘 that was pulled out returns to the app directory on resume and on refresh, told once', () async {
    androidSafOverride = null;
    final places = _Places();
    addTearDown(places.cleanup);
    final backend = _DesktopStorage(places);
    final store = LocalFilesController(backend: backend);
    await store.start();
    final usb = store.roots.firstWhere((r) => r.id == 'drive:E:');
    Directory('${places.usb.path}/on-usb').createSync();
    await store.navigate(LocalDirectory(usb, 'on-usb'));
    expect(store.directory?.root.id, 'drive:E:');
    places.usbGone = true;
    await store.resumed();
    expect(store.directory?.root.id, 'app');
    expect(store.fallbackNotice, contains('已拔出'));
    expect(store.roots.map((r) => r.id), isNot(contains('drive:E:')));
    store.fallbackNotice = null;
    // Standing elsewhere, a refresh only re-reads the roots (the drive is
    // back in the menu) and says nothing.
    places.usbGone = false;
    await store.refresh();
    expect(store.roots.map((r) => r.id), contains('drive:E:'));
    expect(store.fallbackNotice, isNull);
    expect(store.directory?.root.id, 'app');
    store.dispose();
  });

  test('revealPath finds the root under Windows spelling (backslashes, a drive letter) and prefers the deepest one', () async {
    androidSafOverride = null;
    final backend = PlatformLocalStorage(places: _SpelledPlaces());
    final store = LocalFilesController(backend: backend);
    await store.start();
    // The home folder spelled with backslashes contains the path: the
    // deepest root wins over the home and the drive letter around it.
    expect(await store.revealPath(r'C:\Users\me\Documents\report'), isTrue);
    expect(store.directory?.root.id, 'documents');
    expect(store.directory?.relative, 'report');
    expect(await store.revealPath('C:/Program Files'), isTrue);
    expect(store.directory?.root.id, 'drive:C:');
    expect(store.directory?.relative, 'Program Files');
    // The listing of a folder that is not there on this host is the
    // banner's to say; the panel stands where the path named.
    expect(store.error, isNotNull);
    expect(await store.revealPath('/elsewhere/entirely'), isFalse);
    store.dispose();
  });

  test('the device-local memories round-trip: recent directories, the last send-to directory per host; a damaged file yields nothing', () async {
    final dir = Directory.systemTemp.createTempSync('hspterm-memories-');
    addTearDown(() => dir.deleteSync(recursive: true));
    Future<Directory> where() async => dir;
    final recent = FileLocalRecentMemory(directory: where);
    expect(await recent.load(), isEmpty);
    const entries = [
      RememberedLocalLocation(rootId: 'home', name: '主目录', relative: 'a/b'),
      RememberedLocalLocation(rootId: 'drive:E:', name: 'E:', relative: 'x'),
    ];
    await recent.save(entries);
    expect(await FileLocalRecentMemory(directory: where).load(), entries);
    expect(
      parseRecentLocations(
        '{"version":1,"recent":[{"root":"home","name":"h","relative":"../up"}]}',
      ),
      isNull,
      reason: 'a relative path that is not plain is not a memory',
    );
    expect(parseRecentLocations('not json'), isNull);
    final targets = FileLocalSendTargetMemory(directory: where);
    expect(await targets.load('host-1'), isNull);
    await targets.save('host-1', '/srv/upload');
    await targets.save('host-2', '/var/tmp');
    final reread = FileLocalSendTargetMemory(directory: where);
    expect(await reread.load('host-1'), '/srv/upload');
    expect(await reread.load('host-2'), '/var/tmp');
    expect(await reread.load('host-3'), isNull);
    // Through the controller's convenience.
    final store = LocalFilesController(
      backend: MemoryLocalStorage(),
      sendTargetMemory: targets,
    );
    expect(await store.rememberedSendTarget('host-1'), '/srv/upload');
    store.rememberSendTarget('host-1', '/srv/next');
    await Future<void>.delayed(Duration.zero);
    expect(await store.rememberedSendTarget('host-1'), '/srv/next');
    store.dispose();
  });

  testWidgets(
    'desktop: the location pill lists the roots with their icons (the U 盘 as a usb icon) and 最近打开 under a divider; a tap opens the folder',
    (tester) async {
      androidSafOverride = null;
      final places = _Places();
      addTearDown(places.cleanup);
      final backend = _DesktopStorage(places);
      Directory('${places.downloads.path}/a').createSync();
      final memory = MemoryLocalRecentMemory();
      final store = LocalFilesController(
        backend: backend,
        recentMemory: memory,
        locationMemory: MemoryLocalLocationMemory(),
      );
      await store.start();
      final downloads = store.roots.firstWhere((r) => r.id == 'downloads');
      await store.navigate(LocalDirectory(downloads, 'a'));
      final m = WorkbenchModel()..demo();
      m.localStore = store;
      await tester.pumpWidget(
        MaterialApp(
          home: AnimatedBuilder(
            animation: Listenable.merge([m, store]),
            builder: (_, _) => Scaffold(
              body: SizedBox(width: 420, child: LocalFilesPanel(model: m)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // More than one location: the pill is there and names the current root.
      expect(find.byKey(const ValueKey('local-roots')), findsOneWidget);
      expect(find.text('/下载'), findsOneWidget);
      expect(find.text('a'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('local-roots-trigger')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('local-location-home')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('local-location-drive-E:')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('local-location-drive-E:')),
          matching: find.byIcon(Icons.usb),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('local-location-drive-C:')),
          matching: find.byIcon(Icons.storage_outlined),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('local-location-home')),
          matching: find.byIcon(Icons.home_outlined),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('local-location-downloads')),
          matching: find.byIcon(Icons.download_outlined),
        ),
        findsOneWidget,
      );
      // The folder opened lately is listed under the roots; the current
      // directory's own entry is disabled.
      final recent = find.byKey(const ValueKey('local-recent-downloads/a'));
      expect(recent, findsOneWidget);
      expect(tester.widget<DeskMenuItem<Object>>(recent).enabled, isFalse);
      // 主目录 opens the home root.
      await tester.tap(find.byKey(const ValueKey('local-location-home')));
      await tester.pumpAndSettle();
      expect(store.directory?.root.id, 'home');
      expect(find.text('/主目录'), findsOneWidget);
      // Back to 下载: the recent entry is enabled now and opens the folder.
      await tester.tap(find.byKey(const ValueKey('local-roots-trigger')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('local-location-downloads')));
      await tester.pumpAndSettle();
      expect(store.directory?.root.id, 'downloads');
      await tester.tap(find.byKey(const ValueKey('local-roots-trigger')));
      await tester.pumpAndSettle();
      expect(tester.widget<DeskMenuItem<Object>>(recent).enabled, isTrue);
      await tester.tap(recent);
      await tester.pumpAndSettle();
      expect(store.directory?.relative, 'a');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );
}
