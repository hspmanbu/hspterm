import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart';
import 'package:hspterm/platform/android_file.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/local_files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/workbench/local_files_model.dart';

/// The "本地文件" pane reuses the SFTP list over the device's own storage:
/// roots, breadcrumbs, sorting, long-press multi-select with its action
/// bar, and "发送到 SFTP" into the focused session's queue. The prototype's
/// in-memory store stands in for the phone here.
Future<void> onAndroid(Future<void> Function() body) async {
  touchShellOverride = true;
  try {
    await body();
  } finally {
    touchShellOverride = null;
  }
}

Future<void> mount(WidgetTester tester, WorkbenchModel m) async {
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
}

Offset rowPoint(WidgetTester tester, Finder row) =>
    tester.getTopLeft(row) + const Offset(40, 16);

Finder row(String name) => find.byKey(ValueKey('local-file-$name'));

Future<void> longPressAt(WidgetTester tester, Offset at) async {
  final gesture = await tester.startGesture(at, kind: PointerDeviceKind.touch);
  await tester.pump(kLongPressTimeout + kPressTimeout);
  await gesture.up();
  await tester.pumpAndSettle();
}

String? lastNotice() => quietNoticeNotifier.value?.message;

/// A store with a single root and one folder plus files, as a phone before
/// any directory was authorized.
class OneRootMemory extends MemoryLocalStorage {
  @override
  Future<List<LocalRoot>> roots() async => [appRoot];
  @override
  Future<bool> open(LocalEntry entry, {List<String>? mimes}) async {
    opened.add(entry.name);
    return true;
  }

  final opened = <String>[];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('controller: start reveals the app root; a folder tap descends and 上级 returns', () async {
    final store = LocalFilesController(backend: MemoryLocalStorage());
    await store.start();
    expect(store.roots.map((r) => r.name), ['应用内部存储', '内部存储/Download']);
    expect(store.directory?.displayPath, '/应用内部存储');
    expect(store.entries.map((e) => e.name), contains('notes.txt'));
    await store.openEntry(store.entries.firstWhere((e) => e.directory));
    expect(store.directory?.displayPath, '/应用内部存储/Documents');
    expect(store.back, hasLength(1));
    await store.up();
    expect(store.directory?.displayPath, '/应用内部存储');
    await store.navigate(LocalDirectory(store.roots[1], ''));
    expect(store.directory?.displayPath, '/内部存储/Download');
    expect(store.directory?.path, isNull, reason: 'the prototype maps no path');
  });

  test('controller: revealPath finds the root containing a file and shows its folder', () async {
    final backend = _PathedMemory();
    addTearDown(() => backend.dir.deleteSync(recursive: true));
    (File(
      '${backend.download.path}/deep/a.txt',
    )..createSync(recursive: true)).writeAsStringSync('a');
    (File(
      '${backend.app.path}/x.bin',
    )..createSync(recursive: true)).writeAsStringSync('x');
    final store = LocalFilesController(backend: backend);
    expect(
      await store.revealPath('${backend.download.path}/deep/a.txt'),
      isTrue,
    );
    expect(store.directory?.root.name, '内部存储/Download');
    expect(store.directory?.relative, 'deep');
    expect(store.directory?.path, '${backend.download.path}/deep');
    expect(await store.revealPath('${backend.app.path}/x.bin'), isTrue);
    expect(store.directory?.relative, '', reason: 'a file at the app root');
    expect(await store.revealPath('/nowhere/else'), isFalse);
    expect(store.directory?.relative, '', reason: 'unchanged');
  });

  test('controller: upload requests use the readable path, else a cache copy that a finished task drops', () async {
    final backend = _CopyBackend();
    addTearDown(() => backend.dir.deleteSync(recursive: true));
    final store = LocalFilesController(backend: backend);
    await store.start();
    final direct = LocalEntry(
      name: 'direct.txt',
      directory: false,
      path: backend.directFile,
    );
    final copied = LocalEntry(
      name: 'copied.txt',
      directory: false,
      uri: 'content://tree/x/document/1',
    );
    final requests = await store.uploadRequests([direct, copied], '/home/u');
    expect(requests.map((r) => r.local), [
      backend.directFile,
      backend.cacheCopy!.path,
    ]);
    expect(requests.map((r) => r.remote), [
      '/home/u/direct.txt',
      '/home/u/copied.txt',
    ]);
    expect(backend.cacheCopy!.existsSync(), isTrue);
    // One task id per request, in order; only the copied one is tracked.
    store.trackUploads(['task-0', 'task-1'], requests);
    store.uploadsFinished([(id: 'task-0', finished: true)]);
    expect(backend.cacheCopy!.existsSync(), isTrue);
    store.uploadsFinished([(id: 'task-1', finished: false)]);
    expect(
      backend.cacheCopy!.existsSync(),
      isTrue,
      reason: 'a retry may still need it',
    );
    store.uploadsFinished([(id: 'task-1', finished: true)]);
    expect(backend.cacheCopy!.existsSync(), isFalse);
    // A request the queue never took loses its copy at once.
    final second = await store.uploadRequests([copied], '/home/u');
    store.trackUploads([], second, accepted: 0);
    expect(backend.cacheCopy!.existsSync(), isFalse);
  });

  testWidgets(
    'Android: the pane lists the app root, sorts, filters and browses',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      await mount(tester, m);
      expect(find.text('本地文件'), findsOneWidget);
      expect(find.byKey(const ValueKey('local-current-root')), findsOneWidget);
      // Folders first (the SFTP order), then the name sort.
      final folder = tester.getCenter(row('Documents')).dy;
      final backup = tester.getCenter(row('backup-2026-12-11.tar')).dy;
      final notes = tester.getCenter(row('notes.txt')).dy;
      final photo = tester.getCenter(row('photo.jpg')).dy;
      expect(folder, lessThan(backup));
      expect(backup, lessThan(notes));
      expect(notes, lessThan(photo));
      // A tap enters a folder; the breadcrumb follows and 上级 returns.
      await tester.tapAt(
        rowPoint(tester, row('Documents')),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('Documents'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('local-parent-directory')),
        findsOneWidget,
      );
      expect(m.localStore.directory?.relative, 'Documents');
      await tester.tap(find.byKey(const ValueKey('local-up')));
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.relative, isEmpty);
      // Sort by 大小 through the header: the first click sorts ascending
      // (the smaller notes above the photo), the second descending.
      await tester.tap(find.byKey(const ValueKey('local-column-size')));
      await tester.pumpAndSettle();
      expect(
        tester.getCenter(row('notes.txt')).dy,
        lessThan(tester.getCenter(row('photo.jpg')).dy),
      );
      await tester.tap(find.byKey(const ValueKey('local-column-size')));
      await tester.pumpAndSettle();
      expect(
        tester.getCenter(row('photo.jpg')).dy,
        lessThan(tester.getCenter(row('notes.txt')).dy),
      );
      // Filter narrows the list.
      await tester.tap(find.byKey(const ValueKey('local-filter')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('local-filter-field')),
        'photo',
      );
      await tester.pumpAndSettle();
      expect(row('photo.jpg'), findsOneWidget);
      expect(row('notes.txt'), findsNothing);
      // The roots menu lists every authorized location.
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      expect(find.text('应用内部存储'), findsWidgets);
      expect(find.text('内部存储/Download'), findsOneWidget);
      await tester.tap(find.text('内部存储/Download'));
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.root.name, '内部存储/Download');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: long press multi-selects; 发送到 SFTP goes to the focused session',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      m.transfers.clear();
      await mount(tester, m);
      await longPressAt(tester, rowPoint(tester, row('notes.txt')));
      expect(find.byKey(const ValueKey('local-selection-bar')), findsOneWidget);
      expect(find.text('已选 1'), findsOneWidget);
      for (final action in ['send', 'rename', 'delete', 'more', 'cancel']) {
        expect(
          find.byKey(ValueKey('local-action-$action')),
          findsOneWidget,
          reason: action,
        );
      }
      await tester.tapAt(
        rowPoint(tester, row('photo.jpg')),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('已选 2'), findsOneWidget);
      final rename = tester.widget<IconButton>(
        find.descendant(
          of: find.byKey(const ValueKey('local-action-rename')),
          matching: find.byType(IconButton),
        ),
      );
      expect(rename.onPressed, isNull, reason: 'two entries selected');
      // Mock: the prototype queue gets one upload per file for the session's
      // current directory.
      await tester.tap(find.byKey(const ValueKey('local-action-send')));
      await tester.pumpAndSettle();
      expect(m.transfers.where((t) => t.upload), hasLength(2));
      expect(m.transfers.first.name, anyOf('notes.txt', 'photo.jpg'));
      expect(m.transfers.first.sessionId, source.id);
      expect(lastNotice(), contains('上传任务'));
      expect(find.byKey(const ValueKey('local-selection-bar')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 更多 offers 打开 / 打开为 / 发送到 SFTP and opens by MIME group',
    (tester) => onAndroid(() async {
      final backend = OneRootMemory();
      final m = WorkbenchModel()
        ..demo()
        ..localStore = LocalFilesController(backend: backend);
      await mount(tester, m);
      await longPressAt(tester, rowPoint(tester, row('notes.txt')));
      await tester.tap(find.byKey(const ValueKey('local-action-more')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('local-menu-open-as')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('local-menu-save-as')),
        findsNothing,
        reason: 'desktop host: no system picker',
      );
      await tester.tap(find.byKey(const ValueKey('local-menu-open-as')));
      await tester.pumpAndSettle();
      for (final choice in ['text', 'media', 'package', 'other']) {
        expect(
          find.byKey(ValueKey('local-open-as-$choice')),
          findsOneWidget,
          reason: choice,
        );
      }
      await tester.tap(find.byKey(const ValueKey('local-open-as-text')));
      await tester.pumpAndSettle();
      expect(backend.opened, ['notes.txt']);
      expect(find.byKey(const ValueKey('local-selection-bar')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 新建文件夹 / 重命名 / 删除 act on the store',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      await mount(tester, m);
      await tester.tap(find.byKey(const ValueKey('local-new-folder')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('local-new-folder-field')),
        '旅行',
      );
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(m.localStore.entries.map((e) => e.name), contains('旅行'));
      await longPressAt(tester, rowPoint(tester, row('旅行')));
      await tester.tap(find.byKey(const ValueKey('local-action-rename')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('local-rename-field')),
        'Trips',
      );
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(m.localStore.entries.map((e) => e.name), contains('Trips'));
      await longPressAt(tester, rowPoint(tester, row('Trips')));
      await tester.tap(find.byKey(const ValueKey('local-action-delete')));
      await tester.pumpAndSettle();
      expect(
        find.text('删除 1 个项目？'),
        findsOneWidget,
        reason: 'a folder counts as recursive',
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(m.localStore.entries.map((e) => e.name), contains('Trips'));
      await longPressAt(tester, rowPoint(tester, row('Trips')));
      await tester.tap(find.byKey(const ValueKey('local-action-delete')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(m.localStore.entries.map((e) => e.name), isNot(contains('Trips')));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: the bottom tab bar has 本地文件 beside SFTP',
    (tester) => onAndroid(() async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(480, 900);
      tester.view.viewInsets = const FakeViewPadding();
      addTearDown(tester.view.reset);
      final m = WorkbenchModel()..demo();
      m.transfers.clear();
      await tester.pumpWidget(
        MaterialApp(
          home: PrototypeApp(
            model: m,
            terminalBuilder: (_, _) =>
                const SizedBox.expand(key: ValueKey('fake-terminal')),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('touch-nav-local')), findsOneWidget);
      expect(find.byType(FilesPanel), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('touch-nav-local')));
      await tester.pumpAndSettle();
      expect(m.localFiles, isTrue);
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      expect(find.byType(FilesPanel), findsNothing);
      expect(find.byKey(const ValueKey('local-queue')), findsOneWidget);
      // The queue page opens behind the pane's button and returns.
      await tester.tap(find.byKey(const ValueKey('local-queue')));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isTrue);
      expect(find.byType(LocalFilesPanel), findsNothing);
      await tester.tap(find.byKey(const ValueKey('maximize-queue')));
      await tester.pumpAndSettle();
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      // The terminal tab hides the pane but keeps 本地文件 as the file pane
      // in front; SFTP then selects the remote list again.
      await tester.tap(find.byKey(const ValueKey('touch-nav-terminal')));
      await tester.pumpAndSettle();
      expect(find.byType(LocalFilesPanel), findsNothing);
      expect(m.localFiles, isTrue);
      await tester.tap(find.byKey(const ValueKey('touch-nav-local')));
      await tester.pumpAndSettle();
      expect(m.sidebar, isTrue);
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('touch-nav-sftp')));
      await tester.pumpAndSettle();
      expect(m.localFiles, isFalse);
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  test(
    'showLocalFiles opens the pane and the panel reveals the requested path',
    () async {
      final backend = _PathedMemory();
      addTearDown(() => backend.dir.deleteSync(recursive: true));
      final m = WorkbenchModel()..demo();
      m.localStore = LocalFilesController(backend: backend);
      m.localFiles = false;
      m.queueMaximized = true;
      m.showLocalFiles('${backend.download.path}/deep');
      expect(m.localFiles, isTrue);
      expect(m.sidebar, isTrue);
      expect(m.queueMaximized, isFalse);
      expect(m.localFilesRequest, '${backend.download.path}/deep');
      await m.localStore.start(openPath: m.localFilesRequest);
      m.localFilesRequest = null;
      expect(m.localStore.directory?.relative, 'deep');
      expect(m.localStore.directory?.path, '${backend.download.path}/deep');
      m.dispose();
    },
  );

  testWidgets(
    'Android 11+: first use offers 去设置 plus the directory fallback; back from settings with the grant, the root and a first-level folder browse',
    (tester) => onAndroid(() async {
      androidSafOverride = true;
      addTearDown(() => androidSafOverride = null);
      final backend = _AllFilesMemory();
      addTearDown(() => backend.storage.deleteSync(recursive: true));
      final m = WorkbenchModel()..demo();
      m.localStore = LocalFilesController(backend: backend);
      await mount(tester, m);
      // Nothing granted yet: the settings page is the primary offer, the
      // SAF picker (which cannot pick the root) the fallback.
      expect(
        find.byKey(const ValueKey('local-files-grant-hint')),
        findsOneWidget,
      );
      expect(find.textContaining('所有文件访问权限'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('local-files-all-files-access')),
        findsOneWidget,
      );
      expect(find.text('授权单个目录'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('local-files-all-files-access')),
      );
      await tester.pumpAndSettle();
      expect(backend.requested, 1);
      // Back without the grant: the offer stays, nothing changed.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local-files-grant-hint')),
        findsOneWidget,
      );
      // The user turned it on in the settings page and came back.
      backend.access = AllFilesAccess(
        supported: true,
        granted: true,
        root: backend.storage.path,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local-files-grant-hint')),
        findsNothing,
      );
      expect(m.localStore.directory?.root.kind, LocalRootKind.storage);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('local-current-root')))
            .data,
        '内部存储',
      );
      expect(row('Download'), findsOneWidget);
      expect(row('notes.txt'), findsOneWidget);
      // A first-level folder opens like any other.
      await tester.tapAt(
        rowPoint(tester, row('Download')),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.relative, 'Download');
      expect(m.localStore.directory?.path, '${backend.storage.path}/Download');
      expect(
        find.byKey(const ValueKey('local-parent-directory')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('local-up')));
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.relative, isEmpty);
      // The roots menu names both locations (the header shows the current
      // one too); switching back to the app root is one tap.
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      expect(find.text('应用内部存储'), findsWidgets);
      expect(find.text('内部存储'), findsNWidgets(2));
      await tester.tap(find.text('应用内部存储').last);
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.root.kind, LocalRootKind.app);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android 10 and below: first use offers only the directory picker',
    (tester) => onAndroid(() async {
      androidSafOverride = true;
      addTearDown(() => androidSafOverride = null);
      final backend = _AllFilesMemory()
        ..access = const AllFilesAccess(supported: false, granted: false);
      addTearDown(() => backend.storage.deleteSync(recursive: true));
      final m = WorkbenchModel()..demo();
      m.localStore = LocalFilesController(backend: backend);
      await mount(tester, m);
      expect(
        find.byKey(const ValueKey('local-files-grant-hint')),
        findsOneWidget,
      );
      expect(find.textContaining('请授权一个目录'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('local-files-all-files-access')),
        findsNothing,
      );
      expect(find.text('授权目录'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      expect(find.text('内部存储'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );
}

/// A phone whose "所有文件访问权限" the test flips; the shared-storage
/// root maps to a real host directory so the panel lists real files.
class _AllFilesMemory extends MemoryLocalStorage {
  final storage = Directory.systemTemp.createTempSync('hspterm-all-files-');
  AllFilesAccess access = const AllFilesAccess(supported: true, granted: false);
  int requested = 0;
  _AllFilesMemory() {
    Directory('${storage.path}/Download').createSync();
    File('${storage.path}/notes.txt').writeAsStringSync('n');
  }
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
        name: '内部存储',
        kind: LocalRootKind.storage,
        path: access.root,
      ),
  ];

  /// Like the phone with the grant: the directories are read by path.
  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async {
    final path = directory.path;
    if (path == null) return super.list(directory);
    return [
      for (final entity in Directory(path).listSync(followLinks: false))
        if (entity is Directory)
          LocalEntry(
            name: entity.uri.pathSegments.where((s) => s.isNotEmpty).last,
            directory: true,
            path: entity.path,
          )
        else if (entity is File)
          LocalEntry(
            name: entity.uri.pathSegments.where((s) => s.isNotEmpty).last,
            directory: false,
            path: entity.path,
          ),
    ];
  }
}

/// Memory store whose roots map to real host directories, like the phone's
/// app directory and a shared-storage tree do.
class _PathedMemory extends MemoryLocalStorage {
  final dir = Directory.systemTemp.createTempSync('hspterm-local-paths-');
  late final Directory app = Directory('${dir.path}/app')..createSync();
  late final Directory download = Directory('${dir.path}/download')
    ..createSync();
  late final List<LocalRoot> _roots = [
    LocalRoot(
      id: 'app',
      name: '应用内部存储',
      kind: LocalRootKind.app,
      path: app.path,
    ),
    LocalRoot(
      id: 'demo',
      name: '内部存储/Download',
      kind: LocalRootKind.tree,
      path: download.path,
    ),
  ];
  @override
  Future<List<LocalRoot>> roots() async => _roots;
}

/// Backend whose documents are only reachable by URI: every upload copies.
class _CopyBackend extends MemoryLocalStorage {
  final dir = Directory.systemTemp.createTempSync('hspterm-local-copy-');
  late final String directFile = (File(
    '${dir.path}/direct.txt',
  )..writeAsStringSync('d')).path;
  File? cacheCopy;
  @override
  LocalRoot get appRoot => LocalRoot(
    id: 'app',
    name: '应用内部存储',
    kind: LocalRootKind.app,
    path: dir.path,
  );
  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async => [];
  @override
  String? directPath(LocalEntry entry) => entry.path;
  @override
  Future<String> copyToCache(LocalEntry entry) async {
    final copy = File('${dir.path}/local-upload/copy.txt')
      ..createSync(recursive: true)
      ..writeAsStringSync('x');
    return (cacheCopy = copy).path;
  }
}
