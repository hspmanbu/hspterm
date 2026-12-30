import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/src/rust/transfers.dart' as jobs;
import 'package:hspterm/workbench/local_files_model.dart';

/// "下载至本地面板当前目录" of the SFTP list's desktop context menu: the
/// selection is queued (a folder as one recursive task, like 下载) into the
/// directory the 本地文件 panel shows, or — panel never opened — into the
/// default download directory, the notice saying which; the touch shell
/// keeps its 发送到本地文件 instead; and the store watches the queued tasks
/// for the completion notice with 打开所在位置.

/// A desktop's storage: the app's data directory as the one root, mapped to
/// a real host directory.
class _DesktopStore extends MemoryLocalStorage {
  _DesktopStore() {
    dir = Directory.systemTemp.createTempSync('hspterm-local-target-');
  }
  late final Directory dir;
  late final LocalRoot root = LocalRoot(
    id: 'app',
    name: '应用数据目录',
    kind: LocalRootKind.app,
    path: dir.path,
  );
  int lists = 0;
  @override
  LocalRoot get appRoot => root;
  @override
  Future<List<LocalRoot>> roots() async => [root];
  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async {
    lists++;
    return super.list(directory);
  }

  void cleanup() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }
}

/// Routing fixture (no bytes move): the submissions the panel hands to the
/// model, with the live model's shape (not the mock's demo queue).
class _Routing extends WorkbenchModel {
  final submitted =
      <
        ({
          TerminalSession source,
          List<LocalTransferRequest> requests,
          bool upload,
        })
      >[];
  @override
  bool get isMock => false;
  @override
  Future<List<String>> submitFileTransfers(
    TerminalSession source,
    List<LocalTransferRequest> requests, {
    required int generation,
    required bool upload,
    String? origin,
  }) async {
    submitted.add((
      source: source,
      requests: List.of(requests),
      upload: upload,
    ));
    return [
      for (var i = 0; i < requests.length; i++) 'task-${submitted.length}-$i',
    ];
  }
}

Future<void> mount(
  WidgetTester tester,
  WorkbenchModel m, {
  double width = 600,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: AnimatedBuilder(
        animation: m,
        builder: (_, _) => Scaffold(
          body: SizedBox(
            width: width,
            child: FilesPanel(model: m, pane: m.focus!),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Finder row(DemoFile f) => find.byKey(ValueKey('file-${f.name}'));

/// A point inside a row's name cell: the rows are wider than the viewport
/// (six columns), so their centre may lie under the scrollbar track.
Offset rowPoint(WidgetTester tester, Finder row) =>
    tester.getTopLeft(row) + const Offset(40, 16);

Future<void> rightClick(WidgetTester tester, Finder at) async {
  await tester.tapAt(
    rowPoint(tester, at),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await tester.pumpAndSettle();
}

/// Touch shell: a long press enters multi-select; 更多 opens the menu.
Future<void> longPressMenu(WidgetTester tester, Finder at) async {
  final press = await tester.startGesture(
    rowPoint(tester, at),
    kind: PointerDeviceKind.touch,
  );
  await tester.pump(kLongPressTimeout + kPressTimeout);
  await press.up();
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const ValueKey('sftp-action-more')));
  await tester.pumpAndSettle();
}

DemoFile firstFile(TerminalSession source) =>
    source.files.firstWhere((f) => !f.folder && !f.name.startsWith('.'));

DemoFile firstFolder(TerminalSession source) =>
    source.files.firstWhere((f) => f.folder && !f.name.startsWith('.'));

jobs.TransferTaskView task(
  String id,
  String directory,
  String state, {
  required bool busy,
}) => jobs.TransferTaskView(
  id: id,
  hostId: 'host',
  name: '$id.txt',
  local: '$directory/$id.txt',
  remote: '/remote/$id.txt',
  upload: false,
  folder: false,
  state: state,
  busy: busy,
  discovered: 1,
  files: 1,
  directories: 0,
  completed: busy ? 0 : 1,
  failed: 0,
  conflicts: 0,
  skipped: 0,
  createdFiles: 0,
  discarded: 0,
  acknowledged: busy ? 0 : 1,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() {
    touchShellOverride = null;
    quietNoticeNotifier.value = null;
  });

  testWidgets(
    'desktop: the menu offers 下载至本地面板当前目录 beside 下载 and queues the selection into the panel\'s directory',
    (tester) async {
      final store = _DesktopStore();
      addTearDown(store.cleanup);
      final m = _Routing()..demo();
      m.localStore = LocalFilesController(backend: store);
      m.focus!.disconnected = false;
      // The 本地文件 panel was opened this run: it stands in its data
      // directory.
      await m.localStore.start();
      expect(m.localStore.directory?.path, store.root.path);
      await mount(tester, m);
      final file = firstFile(m.focus!);
      await rightClick(tester, row(file));
      expect(
        find.byKey(const ValueKey('file-menu-download-local-current')),
        findsOneWidget,
      );
      expect(find.text('下载至本地面板当前目录'), findsOneWidget);
      expect(find.text('下载'), findsOneWidget);
      expect(find.text('发送到本地文件'), findsNothing);
      await tester.tap(find.text('下载至本地面板当前目录'));
      await tester.pumpAndSettle();
      // One download task: the local path is the panel's directory plus
      // the name, the remote path the row's.
      expect(m.submitted, hasLength(1));
      final submission = m.submitted.single;
      expect(submission.upload, isFalse);
      expect(submission.source, same(m.focus));
      expect(submission.requests.map((r) => r.local), [
        '${store.root.path}${Platform.pathSeparator}${file.name}',
      ]);
      expect(submission.requests.map((r) => r.remote), [file.id]);
      expect(
        quietNoticeNotifier.value?.message,
        '已加入 1 个下载任务 → 本地文件 › /应用数据目录',
      );
      // A folder is one task — the queue recurses it, like 下载 does —
      // and a multiple selection is one task each.
      final folder = firstFolder(m.focus!);
      await rightClick(tester, row(folder));
      await tester.tap(find.text('下载至本地面板当前目录'));
      await tester.pumpAndSettle();
      expect(m.submitted, hasLength(2));
      expect(
        m.submitted.last.requests.single.local,
        '${store.root.path}${Platform.pathSeparator}${folder.name}',
      );
      expect(
        m.submitted.last.requests.single.remote,
        folder.id,
        reason: 'the queue gets the folder, not a flattened listing',
      );
      // The directory the panel shows now is the target: after the panel
      // enters a sub-folder, the next download lands there.
      await m.localStore.openEntry(
        m.localStore.entries.firstWhere((e) => e.directory),
      );
      await rightClick(tester, row(file));
      await tester.tap(find.text('下载至本地面板当前目录'));
      await tester.pumpAndSettle();
      expect(
        m.submitted.last.requests.single.local,
        '${m.localStore.directory!.path}${Platform.pathSeparator}${file.name}',
      );
      expect(
        quietNoticeNotifier.value?.message,
        startsWith('已加入 1 个下载任务 → 本地文件 › /应用数据目录/'),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'desktop: a panel that never opened this run gets the default download directory, and the notice says so',
    (tester) async {
      final store = _DesktopStore();
      addTearDown(store.cleanup);
      final m = _Routing()..demo();
      m.localStore = LocalFilesController(backend: store);
      m.focus!.disconnected = false;
      expect(m.localStore.directory, isNull, reason: 'never opened');
      await mount(tester, m);
      final file = firstFile(m.focus!);
      await rightClick(tester, row(file));
      await tester.tap(find.text('下载至本地面板当前目录'));
      await tester.pumpAndSettle();
      expect(m.submitted, hasLength(1));
      // The default is the app root the existing 下载到本地文件 logic uses.
      expect(
        m.submitted.single.requests.single.local,
        '${store.root.path}${Platform.pathSeparator}${file.name}',
      );
      expect(
        quietNoticeNotifier.value?.message,
        '本地文件面板未打开；已加入 1 个下载任务 → 默认目录「应用数据目录」',
      );
      // Nothing navigated the panel on the way.
      expect(m.localStore.directory, isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'the prototype queues demo downloads and names the panel\'s directory, or the default when it never opened',
    (tester) async {
      final m = WorkbenchModel()..demo();
      m.focus!.disconnected = false;
      await mount(tester, m);
      final file = firstFile(m.focus!);
      m.transfers.clear();
      await rightClick(tester, row(file));
      await tester.tap(find.text('下载至本地面板当前目录'));
      await tester.pumpAndSettle();
      expect(m.transfers.map((t) => (t.name, t.upload)), [(file.name, false)]);
      expect(
        quietNoticeNotifier.value?.message,
        startsWith('本地文件面板未打开；已加入模拟下载队列 → 默认目录「应用内部存储」'),
      );
      // With the panel opened (the prototype's store), its directory is
      // the one named.
      await m.localStore.start();
      await rightClick(tester, row(file));
      await tester.tap(find.text('下载至本地面板当前目录'));
      await tester.pumpAndSettle();
      expect(m.transfers, hasLength(2));
      expect(quietNoticeNotifier.value?.message, '已加入模拟下载队列 → 本地文件 › /应用内部存储');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'Android touch shell: no 下载至本地面板当前目录 in the menu; 发送到本地文件 stays',
    (tester) async {
      touchShellOverride = true;
      final m = WorkbenchModel()..demo();
      m.focus!.disconnected = false;
      await mount(tester, m, width: 400);
      await longPressMenu(tester, row(firstFile(m.focus!)));
      expect(find.text('下载至本地面板当前目录'), findsNothing);
      expect(
        find.byKey(const ValueKey('file-menu-send-local')),
        findsOneWidget,
      );
      expect(find.text('发送到本地文件'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  test('the store watches the queued downloads: a settled batch announces 打开所在位置 and a panel standing there lists what arrived', () async {
    final store = LocalFilesController(backend: _DesktopStore());
    addTearDown((store.backend as _DesktopStore).cleanup);
    await store.start();
    final directory = store.directory!.path!;
    final tasks = <jobs.TransferTaskView>[];
    final model = ChangeNotifier();
    final opened = <Uri>[];
    final revealed = <String>[];
    store.watchDownloads(
      model,
      ids: const ['a', 'b'],
      directory: directory,
      label: '本地文件 › /应用数据目录',
      tasks: () => tasks,
      reveal: revealed.add,
      open: (uri, {directory}) async {
        opened.add(uri);
        return true;
      },
    );
    expect(store.pendingDownloadBatches, 1);
    // Listed and running: nothing yet; a task not listed yet waits too.
    tasks
      ..add(task('a', directory, 'Running', busy: true))
      ..add(task('b', directory, 'Waiting', busy: true));
    model.notifyListeners();
    expect(quietNoticeNotifier.value, isNull);
    // One finished, one paused (it waits for the user): still nothing.
    tasks[0] = task('a', directory, 'Complete', busy: false);
    tasks[1] = task('b', directory, 'Paused', busy: false);
    model.notifyListeners();
    expect(quietNoticeNotifier.value, isNull);
    expect(store.pendingDownloadBatches, 1);
    // Both ended: the notice names the outcome and offers 打开所在位置;
    // the panel standing in that very directory lists what arrived.
    final before = (store.backend as _DesktopStore).lists;
    tasks[1] = task('b', directory, 'Complete', busy: false);
    model.notifyListeners();
    // The listing the notice triggers is a future: let it run.
    await Future<void>.delayed(Duration.zero);
    final notice = quietNoticeNotifier.value!;
    expect(notice.message, '下载完成：2 项 → 本地文件 › /应用数据目录');
    expect(notice.level, AppNoticeLevel.success);
    expect(notice.action?.label, '打开所在位置');
    expect((store.backend as _DesktopStore).lists, greaterThan(before));
    expect(
      store.pendingDownloadBatches,
      0,
      reason: 'the watch ends with its batch',
    );
    // The action opens the directory with the system.
    notice.action!.onPressed();
    await Future<void>.delayed(Duration.zero);
    expect(opened.single.toFilePath(), '$directory/');
    expect(revealed, isEmpty);
    // The listener is gone: later model changes reach nothing.
    model.notifyListeners();
    expect(quietNoticeNotifier.value, same(notice));
    store.dispose();
  });

  test('a failed download warns with the action kept; all cancelled is silent; a launcher that opens nothing reveals the panel instead', () async {
    final store = LocalFilesController(backend: _DesktopStore());
    addTearDown((store.backend as _DesktopStore).cleanup);
    await store.start();
    final directory = store.directory!.path!;
    final tasks = <jobs.TransferTaskView>[];
    final model = ChangeNotifier();
    final revealed = <String>[];
    Future<void> watch(List<String> ids) async {
      store.watchDownloads(
        model,
        ids: ids,
        directory: directory,
        label: '本地文件 › /应用数据目录',
        tasks: () => tasks,
        reveal: revealed.add,
        open: (uri, {directory}) async => false,
      );
    }

    // Cancelled by the user: nothing to say.
    await watch(const ['c']);
    tasks.add(task('c', directory, 'Cancelled', busy: false));
    model.notifyListeners();
    expect(quietNoticeNotifier.value, isNull);
    expect(store.pendingDownloadBatches, 0);
    // One failed beside one finished: a warning, the action still there,
    // and the panel reveals the directory since the launcher opened
    // nothing.
    await watch(const ['d', 'e']);
    tasks
      ..add(task('d', directory, 'Complete', busy: false))
      ..add(task('e', directory, 'Failed', busy: false));
    model.notifyListeners();
    final notice = quietNoticeNotifier.value!;
    expect(notice.message, '下载未全部完成：1 项失败或部分完成，已完成 1 项（见传输队列）→ 本地文件 › /应用数据目录');
    expect(notice.level, AppNoticeLevel.warning);
    notice.action!.onPressed();
    await Future<void>.delayed(Duration.zero);
    expect(revealed, [directory]);
    // A single finished task is named.
    quietNoticeNotifier.value = null;
    await watch(const ['f']);
    tasks.add(task('f', directory, 'CompleteWithSkips', busy: false));
    model.notifyListeners();
    expect(quietNoticeNotifier.value?.message, '下载完成：f.txt → 本地文件 › /应用数据目录');
    store.dispose();
  });
}
