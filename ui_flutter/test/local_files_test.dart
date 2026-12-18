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
import 'package:hspterm/prototype/local_directory_picker.dart';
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

Future<void> mount(
  WidgetTester tester,
  WorkbenchModel m, {
  double width = 400,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: AnimatedBuilder(
        animation: Listenable.merge([m, m.localStore]),
        builder: (_, _) => Scaffold(
          body: SizedBox(
            width: width,
            child: LocalFilesPanel(model: m),
          ),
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
    expect(store.roots.map((r) => r.name), ['应用内部存储', '手机内部存储/Download']);
    expect(store.directory?.displayPath, '/应用内部存储');
    expect(store.entries.map((e) => e.name), contains('notes.txt'));
    await store.openEntry(store.entries.firstWhere((e) => e.directory));
    expect(store.directory?.displayPath, '/应用内部存储/Documents');
    expect(store.back, hasLength(1));
    await store.up();
    expect(store.directory?.displayPath, '/应用内部存储');
    await store.navigate(LocalDirectory(store.roots[1], ''));
    expect(store.directory?.displayPath, '/手机内部存储/Download');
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
    expect(store.directory?.root.name, '手机内部存储/Download');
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
      // Filter narrows the list: the toggle sits in the row's 更多 menu.
      await tester.tap(find.byKey(const ValueKey('local-view-options')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('local-filter')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('local-filter-field')),
        'photo',
      );
      await tester.pumpAndSettle();
      expect(row('photo.jpg'), findsOneWidget);
      expect(row('notes.txt'), findsNothing);
      // The location menu lists every location and looks like one: the
      // current name sits on a tinted pill with a caret.
      final trigger = find.byKey(const ValueKey('local-roots-trigger'));
      expect(trigger, findsOneWidget);
      final pill =
          tester.widget<Container>(trigger).decoration as BoxDecoration;
      expect(pill.color, isNot(Colors.transparent));
      expect(find.byKey(const ValueKey('local-roots-caret')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-roots')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      expect(find.text('应用内部存储'), findsWidgets);
      expect(find.text('手机内部存储/Download'), findsOneWidget);
      await tester.tap(find.text('手机内部存储/Download'));
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.root.name, '手机内部存储/Download');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: long press switches the same toolbar row to 已选 + actions, without moving the list',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      await mount(tester, m);
      // Idle row: 新建文件 / 新建文件夹 / 更多 — no copy/cut/paste yet.
      expect(find.byKey(const ValueKey('local-toolbar')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-selection-bar')), findsNothing);
      expect(find.byKey(const ValueKey('local-new-file')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-new-folder')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-view-options')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-action-paste')), findsNothing);
      expect(find.byKey(const ValueKey('local-action-copy')), findsNothing);
      expect(find.byKey(const ValueKey('local-add-root')), findsNothing);
      final list = find.byType(ListView);
      final listTop = tester.getTopLeft(list);
      final toolbar = find.byKey(const ValueKey('local-toolbar'));
      final toolbarRect = tester.getRect(toolbar);
      await longPressAt(tester, rowPoint(tester, row('notes.txt')));
      // The row switched in place: same slot, same height, the list did not
      // move down for a separate selection bar.
      final selected = find.byKey(const ValueKey('local-selection-bar'));
      expect(selected, findsOneWidget);
      expect(find.byKey(const ValueKey('local-toolbar')), findsNothing);
      expect(tester.getRect(selected), toolbarRect);
      expect(tester.getTopLeft(list), listTop);
      expect(find.text('已选 1'), findsOneWidget);
      for (final action in [
        'copy',
        'cut',
        'rename',
        'delete',
        'more',
        'cancel',
      ]) {
        expect(
          find.byKey(ValueKey('local-action-$action')),
          findsOneWidget,
          reason: action,
        );
      }
      expect(find.byKey(const ValueKey('local-action-paste')), findsNothing);
      // Cancel: the idle row is back at the same place.
      await tester.tap(find.byKey(const ValueKey('local-action-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('local-toolbar')), findsOneWidget);
      expect(
        tester.getRect(find.byKey(const ValueKey('local-toolbar'))),
        toolbarRect,
      );
      expect(tester.getTopLeft(list), listTop);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 复制 / 剪切 close the selection at once and light up 粘贴; 粘贴 copies or moves into the folder shown',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      m.transfers.clear();
      await mount(tester, m);
      IconButton? pasteButton() => tester.widget<IconButton>(
        find.descendant(
          of: find.byKey(const ValueKey('local-action-paste')),
          matching: find.byType(IconButton),
        ),
      );
      expect(find.byKey(const ValueKey('local-action-paste')), findsNothing);
      // 复制: the selection closes, the idle row shows 粘贴, and the
      // confirmation is visible on the phone.
      await longPressAt(tester, rowPoint(tester, row('notes.txt')));
      await tester.tap(find.byKey(const ValueKey('local-action-copy')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('local-selection-bar')), findsNothing);
      expect(find.text('已复制 1 项，可粘贴'), findsOneWidget);
      expect(lastNotice(), contains('已复制 1 项，可粘贴'));
      expect(pasteButton()?.onPressed, isNotNull);
      // A copy may be pasted again and again: twice into Documents.
      await tester.tapAt(
        rowPoint(tester, row('Documents')),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.relative, 'Documents');
      await tester.tap(find.byKey(const ValueKey('local-action-paste')));
      await tester.pumpAndSettle();
      expect(m.localStore.entries.map((e) => e.name), contains('notes.txt'));
      expect(lastNotice(), contains('已粘贴 1 项'));
      expect(pasteButton()?.onPressed, isNotNull, reason: 'a copy stays');
      // Pasting again does not overwrite: the same name is skipped.
      await tester.tap(find.byKey(const ValueKey('local-action-paste')));
      await tester.pumpAndSettle();
      expect(
        m.localStore.entries.where((e) => e.name == 'notes.txt'),
        hasLength(1),
      );
      expect(lastNotice(), contains('1 项同名已跳过'));
      // 剪切 moves: back in the app root, cut the photo, paste it into
      // Documents; the clipboard is used up afterwards.
      await tester.tap(find.byKey(const ValueKey('local-up')));
      await tester.pumpAndSettle();
      await longPressAt(tester, rowPoint(tester, row('photo.jpg')));
      await tester.tap(find.byKey(const ValueKey('local-action-cut')));
      await tester.pumpAndSettle();
      expect(find.text('已剪切 1 项，可粘贴'), findsOneWidget);
      expect(find.byKey(const ValueKey('local-selection-bar')), findsNothing);
      await tester.tapAt(
        rowPoint(tester, row('Documents')),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('local-action-paste')));
      await tester.pumpAndSettle();
      expect(lastNotice(), contains('已移动 1 项'));
      expect(m.localStore.entries.map((e) => e.name), contains('photo.jpg'));
      expect(find.byKey(const ValueKey('local-action-paste')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('local-up')));
      await tester.pumpAndSettle();
      expect(
        m.localStore.entries.map((e) => e.name),
        isNot(contains('photo.jpg')),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: both toolbar states fit a 360dp phone, clipboard or not',
    (tester) => onAndroid(() async {
      androidSafOverride = true;
      addTearDown(() => androidSafOverride = null);
      final m = WorkbenchModel()..demo();
      await mount(tester, m, width: 360);
      expect(tester.takeException(), isNull, reason: 'idle row');
      await longPressAt(tester, rowPoint(tester, row('notes.txt')));
      expect(find.byKey(const ValueKey('local-selection-bar')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'selected row');
      // A filled clipboard adds 粘贴 to both states.
      await tester.tap(find.byKey(const ValueKey('local-action-copy')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('local-toolbar')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-action-paste')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'idle row with 粘贴');
      await longPressAt(tester, rowPoint(tester, row('photo.jpg')));
      expect(find.byKey(const ValueKey('local-selection-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('local-action-paste')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'selected row with 粘贴');
      // The header carries the location pill beside its buttons.
      expect(find.byKey(const ValueKey('local-roots-trigger')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 新建文件 creates an empty file in the store',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      await mount(tester, m);
      await tester.tap(find.byKey(const ValueKey('local-new-file')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('local-new-file-field')),
        'ideas.txt',
      );
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      final created = m.localStore.entries.firstWhere(
        (e) => e.name == 'ideas.txt',
      );
      expect(created.directory, isFalse);
      expect(created.size, 0);
      // A name the folder already has is refused, nothing is created.
      await tester.tap(find.byKey(const ValueKey('local-new-file')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('local-new-file-field')),
        'notes.txt',
      );
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(
        m.localStore.entries.where((e) => e.name == 'notes.txt'),
        hasLength(1),
      );
      expect(find.text('名称无效或已存在'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: long press multi-selects; 发送到 SFTP (更多) goes to the focused session',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      m.transfers.clear();
      await mount(tester, m);
      await longPressAt(tester, rowPoint(tester, row('notes.txt')));
      expect(find.byKey(const ValueKey('local-selection-bar')), findsOneWidget);
      expect(find.text('已选 1'), findsOneWidget);
      expect(find.byKey(const ValueKey('local-action-send')), findsNothing);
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
      // current directory, through 更多 › 发送到 SFTP.
      await tester.tap(find.byKey(const ValueKey('local-action-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(MenuItemButton, '发送到 SFTP'));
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
    'Android 11+: 手机内部存储 without the grant opens the authorization dialog; 去设置 leads to the app\'s switch page and back with the grant the root browses',
    (tester) => onAndroid(() async {
      androidSafOverride = true;
      addTearDown(() => androidSafOverride = null);
      final backend = _AllFilesMemory();
      addTearDown(() => backend.storage.deleteSync(recursive: true));
      final m = WorkbenchModel()..demo();
      m.localStore = LocalFilesController(backend: backend);
      await mount(tester, m);
      // No banner any more: the location menu carries the two fixed
      // locations, the phone's storage marked as not authorized yet.
      expect(
        find.byKey(const ValueKey('local-files-grant-hint')),
        findsNothing,
      );
      expect(find.textContaining('所有文件访问权限'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      expect(find.text('应用内部存储'), findsWidgets);
      expect(find.text('手机内部存储'), findsOneWidget);
      expect(find.text('未授权'), findsOneWidget);
      expect(
        find.textContaining('/Download'),
        findsNothing,
        reason: 'no folder authorized yet',
      );
      await tester.tap(find.text('手机内部存储'));
      await tester.pumpAndSettle();
      // The dialog explains the permission and offers 去设置 only.
      expect(
        find.byKey(const ValueKey('local-storage-access-dialog')),
        findsOneWidget,
      );
      expect(find.text('需要"所有文件访问权限"'), findsOneWidget);
      expect(find.textContaining('在系统设置中为本应用开启'), findsOneWidget);
      expect(find.text('去授权'), findsNothing, reason: 'no picker on 11+');
      expect(backend.requested, 0);
      await tester.tap(
        find.byKey(const ValueKey('local-storage-access-cancel')),
      );
      await tester.pumpAndSettle();
      expect(backend.requested, 0);
      expect(
        m.localStore.directory?.root.kind,
        LocalRootKind.app,
        reason: 'still in the app storage',
      );
      // 去设置 opens this app's page; back without the grant: no change.
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手机内部存储'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('local-storage-access-go')));
      await tester.pumpAndSettle();
      expect(backend.requested, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.root.kind, LocalRootKind.app);
      // The user turned it on in the settings page and came back.
      backend.access = AllFilesAccess(
        supported: true,
        granted: true,
        root: backend.storage.path,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.root.kind, LocalRootKind.storage);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('local-current-root')))
            .data,
        '手机内部存储',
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
      await tester.tap(find.byKey(const ValueKey('local-up')));
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.relative, isEmpty);
      // The location menu names both locations without the 未授权 mark;
      // switching back to the app root is one tap.
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      expect(find.text('未授权'), findsNothing);
      expect(find.text('应用内部存储'), findsWidgets);
      await tester.tap(find.text('应用内部存储').last);
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.root.kind, LocalRootKind.app);
      // With the grant the entry navigates at once: no dialog.
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手机内部存储').last);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local-storage-access-dialog')),
        findsNothing,
      );
      expect(m.localStore.directory?.root.kind, LocalRootKind.storage);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android 10 and below: 手机内部存储 opens the dialog whose button launches the directory picker; 添加授权目录 lives in 更多',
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
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('local-add-root')),
        findsNothing,
        reason: 'no toolbar button any more',
      );
      // The phone's storage: the dialog explains the per-folder
      // authorization and its button opens the system picker.
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      expect(find.text('手机内部存储'), findsOneWidget);
      expect(find.text('未授权'), findsOneWidget);
      await tester.tap(find.text('手机内部存储'));
      await tester.pumpAndSettle();
      expect(find.text('需要授权目录'), findsOneWidget);
      expect(find.textContaining('逐个授权'), findsOneWidget);
      expect(find.text('去设置'), findsNothing);
      expect(backend.picked, 0);
      await tester.tap(find.byKey(const ValueKey('local-storage-access-go')));
      await tester.pumpAndSettle();
      expect(backend.picked, 1, reason: 'the SAF picker opened');
      expect(m.localStore.directory?.root.kind, LocalRootKind.tree);
      expect(m.localStore.directory?.root.name, '手机内部存储/Download');
      expect(row('notes.txt'), findsOneWidget);
      // The authorized folder is a location now; the way to add more, and
      // to release one, is 更多 (no all-files setting on this version).
      await tester.tap(find.byKey(const ValueKey('local-view-options')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('local-add-root')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('local-all-files-access')),
        findsNothing,
      );
      expect(find.text('取消授权"手机内部存储/Download"'), findsOneWidget);
      await tester.tap(find.text('添加授权目录…'));
      await tester.pumpAndSettle();
      expect(backend.picked, 2);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: the download-location picker browses with its own directory, enters folders on tap and returns the one shown; a location without a path is no target',
    (tester) => onAndroid(() async {
      androidSafOverride = true;
      addTearDown(() => androidSafOverride = null);
      final backend = _PathedMemory();
      addTearDown(() => backend.dir.deleteSync(recursive: true));
      final m = WorkbenchModel()..demo();
      m.localStore = LocalFilesController(backend: backend);
      await mount(tester, m);
      expect(m.localStore.directory?.root.kind, LocalRootKind.app);
      final picked = showLocalDirectoryPicker(
        tester.element(find.byType(LocalFilesPanel)),
        model: m,
      );
      await tester.pumpAndSettle();
      // The built-in list, not a system picker: the two locations and the
      // authorized folder, with the save bar under it.
      expect(
        find.byKey(const ValueKey('local-directory-picker')),
        findsOneWidget,
      );
      expect(find.text('选择保存位置'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('local-picker-confirm')),
        findsOneWidget,
      );
      expect(find.text('保存到：${backend.app.path}'), findsOneWidget);
      // Inside the dialog: no queue, collapse or 新建文件 entries (the
      // panel behind it keeps its own).
      Finder inside(String key) => find.descendant(
        of: find.byKey(const ValueKey('local-directory-picker')),
        matching: find.byKey(ValueKey(key)),
      );
      expect(inside('local-queue'), findsNothing);
      expect(inside('collapse-local-files'), findsNothing);
      expect(inside('local-new-file'), findsNothing);
      expect(inside('local-new-folder'), findsOneWidget);
      // Rows of the dialog's own list (the panel behind shows the same
      // names).
      Finder inDialog(String key) => find.descendant(
        of: find.byKey(const ValueKey('local-directory-picker')),
        matching: find.byKey(ValueKey(key)),
      );
      // A file is no location: tapping it does nothing, and nothing is
      // selected by a long press.
      await tester.tapAt(
        rowPoint(tester, inDialog('local-file-notes.txt')),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('保存到：${backend.app.path}'), findsOneWidget);
      await longPressAt(
        tester,
        rowPoint(tester, inDialog('local-file-notes.txt')),
      );
      expect(inDialog('local-selection-bar'), findsNothing);
      expect(inDialog('local-toolbar'), findsOneWidget);
      // A folder is entered on tap; the bar names where the files go.
      await tester.tapAt(
        rowPoint(tester, inDialog('local-file-Documents')),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('保存到：${backend.app.path}/Documents'), findsOneWidget);
      // Another location through the same menu.
      await tester.tap(inDialog('local-roots'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('手机内部存储/Download').last);
      await tester.pumpAndSettle();
      expect(find.text('保存到：${backend.download.path}'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('local-picker-confirm')));
      await tester.pumpAndSettle();
      final result = await picked;
      expect(result?.root.name, '手机内部存储/Download');
      expect(result?.path, backend.download.path);
      // The main panel stayed where it was.
      expect(
        find.byKey(const ValueKey('local-directory-picker')),
        findsNothing,
      );
      expect(m.localStore.directory?.root.kind, LocalRootKind.app);
      // Cancel returns nothing.
      final cancelled = showLocalDirectoryPicker(
        tester.element(find.byType(LocalFilesPanel)),
        model: m,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('local-picker-cancel')));
      await tester.pumpAndSettle();
      expect(await cancelled, isNull);
      // A location the queue cannot write by path: the button stays off
      // and the bar says why.
      final plain = WorkbenchModel()..demo();
      await tester.pumpWidget(const SizedBox());
      await mount(tester, plain);
      final refused = showLocalDirectoryPicker(
        tester.element(find.byType(LocalFilesPanel)),
        model: plain,
      );
      await tester.pumpAndSettle();
      final confirm = find.byKey(const ValueKey('local-picker-confirm'));
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      expect(find.textContaining('此位置只能通过系统授权访问'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('local-picker-close')));
      await tester.pumpAndSettle();
      expect(await refused, isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      plain.dispose();
      m.dispose();
    }),
  );

  testWidgets(
    'Android 11+: a mounted U 盘 is a location by its volume name that browses like the phone\'s storage; pulled out, it leaves the menu and the panel returns to the app root; without the grant it leads to the authorization',
    (tester) => onAndroid(() async {
      androidSafOverride = true;
      addTearDown(() => androidSafOverride = null);
      final backend = _AllFilesMemory();
      addTearDown(() => backend.storage.deleteSync(recursive: true));
      // The drive: a real directory the channel would report as mounted.
      final usb = Directory.systemTemp.createTempSync('hspterm-usb-');
      addTearDown(() => usb.deleteSync(recursive: true));
      File('${usb.path}/notes.txt').writeAsStringSync('u');
      Directory('${usb.path}/DCIM').createSync();
      final volume = LocalRoot(
        id: 'volume:${usb.path}',
        name: 'U 盘 Kingston',
        kind: LocalRootKind.volume,
        path: usb.path,
      );
      backend.mountedVolumes = [volume];
      final m = WorkbenchModel()..demo();
      m.localStore = LocalFilesController(backend: backend);
      await mount(tester, m);
      expect(m.localStore.volumes.map((v) => v.name), ['U 盘 Kingston']);
      // Without the grant the drive is listed like the phone's storage —
      // with the USB icon and 未授权 — and leads to the authorization.
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      expect(find.text('U 盘 Kingston'), findsOneWidget);
      expect(find.text('未授权'), findsNWidgets(2));
      expect(
        find.descendant(
          of: find.byKey(ValueKey('local-location-${volume.id}')),
          matching: find.byIcon(Icons.usb),
        ),
        findsOneWidget,
      );
      await tester.tap(find.text('U 盘 Kingston'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local-storage-access-dialog')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const ValueKey('local-storage-access-cancel')),
      );
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.root.kind, LocalRootKind.app);
      // The user turned the permission on and came back: the phone's
      // storage opened; the drive is a browsable location now.
      backend.access = AllFilesAccess(
        supported: true,
        granted: true,
        root: backend.storage.path,
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.root.kind, LocalRootKind.storage);
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      expect(find.text('未授权'), findsNothing);
      await tester.tap(find.text('U 盘 Kingston'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local-storage-access-dialog')),
        findsNothing,
      );
      expect(m.localStore.directory?.root.kind, LocalRootKind.volume);
      expect(m.localStore.directory?.path, usb.path);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('local-current-root')))
            .data,
        'U 盘 Kingston',
      );
      expect(
        tester
            .widget<Text>(
              find.byKey(const ValueKey('local-breadcrumb-root-name')),
            )
            .data,
        '/U 盘 Kingston',
      );
      expect(row('notes.txt'), findsOneWidget);
      expect(row('DCIM'), findsOneWidget);
      // The drive's own folders open like any other.
      await tester.tapAt(
        rowPoint(tester, row('DCIM')),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(m.localStore.directory?.displayPath, '/U 盘 Kingston/DCIM');
      expect(m.localStore.directory?.path, '${usb.path}/DCIM');
      // The download-location picker offers the drive too, and returns it.
      final picked = showLocalDirectoryPicker(
        tester.element(find.byType(LocalFilesPanel)),
        model: m,
      );
      await tester.pumpAndSettle();
      Finder inDialog(String key) => find.descendant(
        of: find.byKey(const ValueKey('local-directory-picker')),
        matching: find.byKey(ValueKey(key)),
      );
      await tester.tap(inDialog('local-roots'));
      await tester.pumpAndSettle();
      // The drive is the dialog's start (the panel stood in its DCIM), so
      // its entry is the current one; the breadcrumb root goes to the
      // drive's top.
      await tester.tapAt(const Offset(380, 590), kind: PointerDeviceKind.touch);
      await tester.pumpAndSettle();
      await tester.tap(inDialog('local-breadcrumb-root'));
      await tester.pumpAndSettle();
      expect(find.text('保存到：${usb.path}'), findsOneWidget);
      expect(
        inDialog('local-file-notes.txt'),
        findsOneWidget,
        reason: "the dialog's own list at the drive's top",
      );
      await tester.tap(find.byKey(const ValueKey('local-picker-confirm')));
      await tester.pumpAndSettle();
      final result = await picked;
      expect(result?.root.kind, LocalRootKind.volume);
      expect(result?.path, usb.path);
      // Pulled out while the app was away: back in front, the drive is gone
      // from the menu and the panel is back in the app root, no error shown.
      backend.mountedVolumes = [];
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(m.localStore.volumes, isEmpty);
      expect(m.localStore.directory?.root.kind, LocalRootKind.app);
      expect(find.byKey(const ValueKey('local-files-error')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('local-roots')));
      await tester.pumpAndSettle();
      expect(find.text('U 盘 Kingston'), findsNothing);
      expect(find.text('手机内部存储'), findsOneWidget);
      await tester.tapAt(const Offset(380, 590), kind: PointerDeviceKind.touch);
      await tester.pumpAndSettle();
      expect(find.text('手机内部存储'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: column widths resize from the boundary zone or a handle, 列设置 adjusts them, and they are remembered under 本地',
    (tester) => onAndroid(() async {
      final m = _RecordingModel();
      await mount(tester, m, width: 400);
      Rect cell(String id) =>
          tester.getRect(find.byKey(ValueKey('local-column-cell-$id')));
      final name = cell('name');
      expect(name.width, 210);
      expect(
        find.byKey(const ValueKey('local-column-grip-name')),
        findsNothing,
        reason: 'no desktop grip on the touch shell',
      );
      // The trailing zone of the name column (6dp inside its right edge):
      // the slop move is consumed, then the real 40dp; the guide line runs
      // through the list meanwhile.
      final gesture = await tester.startGesture(
        Offset(name.right - 6, name.center.dy),
        kind: PointerDeviceKind.touch,
      );
      await gesture.moveBy(const Offset(20, 0));
      await tester.pump();
      final guide = find.byKey(const ValueKey('touch-column-guide'));
      expect(guide, findsOneWidget);
      await gesture.moveBy(const Offset(40, 0));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(guide, findsNothing);
      expect(cell('name').width, 250);
      expect(m.columns[localFilesColumnKey]!.widths['name'], 250);
      expect(cell('size').width, 90);
      // 更多 → 列设置: + on 大小, then 应用.
      await tester.tap(find.byKey(const ValueKey('local-view-options')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('local-menu-column-widths')));
      await tester.pumpAndSettle();
      expect(find.text('列设置'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('column-width-plus-size')));
      await tester.pump();
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('column-width-value-size')))
            .data,
        '110',
      );
      await tester.tap(find.byKey(const ValueKey('column-widths-apply')));
      await tester.pumpAndSettle();
      expect(cell('size').width, 110);
      expect(m.columns[localFilesColumnKey]!.widths['size'], 110);
      // Long press on a header: handles on every boundary; the 大小 handle
      // dragged left narrows 大小 to 90 again. The blank list area below
      // the rows leaves the mode.
      await longPressAt(tester, cell('size').center);
      expect(
        find.byKey(const ValueKey('local-column-handle-size')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('local-column-handle-name')),
        findsOneWidget,
      );
      final handle = await tester.startGesture(
        tester.getCenter(
          find.byKey(const ValueKey('local-column-handle-size')),
        ),
        kind: PointerDeviceKind.touch,
      );
      await handle.moveBy(const Offset(-20, 0));
      await tester.pump();
      expect(guide, findsOneWidget);
      await handle.moveBy(const Offset(-20, 0));
      await handle.up();
      await tester.pumpAndSettle();
      expect(cell('size').width, 90);
      expect(
        find.byKey(const ValueKey('local-column-handle-size')),
        findsOneWidget,
        reason: 'still adjusting',
      );
      await tester.tapAt(const Offset(200, 560), kind: PointerDeviceKind.touch);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local-column-handle-size')),
        findsNothing,
      );
      expect(cell('size').width, 90);
      // A fresh panel restores what 本地 remembered; SFTP hosts never see it.
      await mount(tester, m, width: 400);
      expect(cell('name').width, 250);
      expect(cell('size').width, 90);
      expect(m.columns.keys, [localFilesColumnKey]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );
  testWidgets(
    'Android: the header draws a divider line on every boundary between the columns; the resize zone through it and the handle over it still work',
    (tester) => onAndroid(() async {
      final m = _RecordingModel();
      await mount(tester, m, width: 400);
      Rect cell(String id) =>
          tester.getRect(find.byKey(ValueKey('local-column-cell-$id')));
      Finder divider(String id) =>
          find.byKey(ValueKey('local-column-divider-$id'));
      final header = tester.getRect(
        find.byKey(const ValueKey('local-column-cell-name')),
      );
      // A divider after every column but the last, on the boundary between
      // it and the next column, 1dp wide and through the header's height.
      const columns = ['name', 'size', 'modified', 'kind'];
      for (final id in columns) {
        expect(
          divider(id),
          id == columns.last ? findsNothing : findsOneWidget,
          reason: 'divider after $id',
        );
      }
      for (final id in columns.take(columns.length - 1)) {
        final line = tester.getRect(divider(id));
        expect(line.width, 1, reason: id);
        expect(line.right, closeTo(cell(id).right, .01), reason: id);
        expect(line.top, closeTo(header.top, .01), reason: '$id top');
        expect(line.bottom, closeTo(header.bottom, .01), reason: '$id bottom');
        expect(
          divider(id).hitTestable(),
          findsNothing,
          reason: '$id paints only',
        );
      }
      // The divider takes no touches: a press right on the line (the name
      // column's trailing zone) resizes as before, and the line follows.
      final name = cell('name');
      final gesture = await tester.startGesture(
        Offset(name.right - 1, name.center.dy),
        kind: PointerDeviceKind.touch,
      );
      await gesture.moveBy(const Offset(20, 0));
      await tester.pump();
      expect(find.byKey(const ValueKey('touch-column-guide')), findsOneWidget);
      await gesture.moveBy(const Offset(20, 0));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(cell('name').width, 230);
      expect(
        tester.getRect(divider('name')).right,
        closeTo(cell('name').right, .01),
      );
      // The adjust mode: its handle sits over the divider, on top, tappable.
      await longPressAt(tester, cell('size').center);
      final handle = find.byKey(const ValueKey('local-column-handle-size'));
      expect(handle, findsOneWidget);
      expect(handle.hitTestable(), findsOneWidget);
      expect(divider('size'), findsOneWidget, reason: 'the line stays');
      expect(
        tester.getRect(handle).center.dx,
        closeTo(tester.getRect(divider('size')).center.dx, 1),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );
}

/// A mock that keeps column layouts in memory like the live model's
/// device-local record, so remembered widths can be checked.
class _RecordingModel extends WorkbenchModel {
  final columns = <String, SftpColumnLayout>{};
  @override
  SftpColumnLayout? rememberedColumns(String hostId) => columns[hostId];
  @override
  void rememberColumns(String hostId, SftpColumnLayout layout) {
    columns[hostId] = layout;
  }
}

/// A phone whose "所有文件访问权限" the test flips; the shared-storage
/// root maps to a real host directory so the panel lists real files.
class _AllFilesMemory extends MemoryLocalStorage {
  final storage = Directory.systemTemp.createTempSync('hspterm-all-files-');
  AllFilesAccess access = const AllFilesAccess(supported: true, granted: false);
  int requested = 0, picked = 0;

  /// The folder the system picker hands back (Download under the storage).
  late final LocalRoot pickedTree = LocalRoot(
    id: 'content://t/tree/primary%3ADownload',
    name: '手机内部存储/Download',
    kind: LocalRootKind.tree,
    uri: 'content://t/tree/primary%3ADownload',
    path: '${storage.path}/Download',
  );
  LocalRoot? _granted;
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

  /// The SAF picker: the user authorized Download.
  @override
  Future<LocalRoot?> pickRoot() async {
    picked++;
    return _granted ??= pickedTree;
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
    ?_granted,
  ];

  /// Like the phone with the grant: the directories are read by path; the
  /// authorized folder lists through its document tree.
  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async {
    if (directory.root.id == pickedTree.id && directory.relative.isEmpty) {
      return [
        LocalEntry(
          name: 'notes.txt',
          directory: false,
          uri: 'content://t/tree/primary%3ADownload/document/primary%3ADownload%2Fnotes.txt',
          path: '${storage.path}/Download/notes.txt',
          mime: 'text/plain',
        ),
      ];
    }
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
      name: '手机内部存储/Download',
      kind: LocalRootKind.tree,
      path: download.path,
    ),
  ];
  @override
  LocalRoot get appRoot => _roots.first;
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
