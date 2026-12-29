import 'dart:io';

import 'package:flutter/gestures.dart' show kSecondaryMouseButton;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/android_file.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/design.dart';
import 'package:hspterm/src/rust/transfers.dart';
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/queue.dart';
import 'package:hspterm/workbench/queue_groups.dart';
import 'package:hspterm/workbench/transfer_rate.dart';

TransferTaskView task(
  int n, {
  String state = 'Running',
  int conflicts = 0,
  int failed = 0,
  bool remoteMove = false,
  String? movePhase,
  bool relocate = false,
  int? sourceDeletionsConfirmed,
  int? sourceDeletionsTotal,
  List<TransferActiveFile>? activeFiles,
  bool explorer = false,
  bool upload = true,
  bool folder = false,
  String? local,
  int? terminalGeneration,
  int? sourceTerminalGeneration,
  int createdFiles = 0,
  int discarded = 0,
  int skipped = 0,
  int acknowledged = 100,
  int total = 1000,
  String? origin,
  String hostId = 'fixture',
  String? remote,
}) => TransferTaskView(
  id: 'task-$n',
  terminalId: 1,
  terminalGeneration: terminalGeneration,
  sourceTerminalGeneration: sourceTerminalGeneration,
  sourceTerminalId: remoteMove ? 2 : null,
  sourceHostId: remoteMove ? 'source-fixture' : null,
  sourceRemote: remoteMove ? '/source/item-$n.txt' : null,
  remoteOperation: remoteMove ? (relocate ? 'relocate' : 'move') : null,
  remoteTransport: explorer ? 'explorer_drag' : null,
  sourceDeletionsConfirmed: sourceDeletionsConfirmed,
  sourceDeletionsTotal: sourceDeletionsTotal,
  remoteMovePhase: movePhase,
  hostId: hostId,
  name: 'item-$n.txt',
  local: local ?? '/fixture/item-$n.txt',
  remote: remote ?? '/remote/item-$n.txt',
  upload: upload,
  folder: folder,
  state: state,
  busy: state == 'Running' || state == 'Waiting' || state == 'Scanning',
  discovered: 1,
  files: 1,
  directories: 0,
  completed: 0,
  failed: failed,
  conflicts: conflicts,
  skipped: skipped,
  createdFiles: createdFiles,
  discarded: discarded,
  origin: origin,
  acknowledged: remoteMove ? 0 : acknowledged,
  total: remoteMove ? 0 : total,
  current: 'item-$n.txt',
  activeFiles: activeFiles,
  error: null,
);

/// UI routing fixture only; real queue/SQLite/OpenSSH is tested separately.
class QueueFixture extends LiveWorkbenchModel {
  final actions = <String>[];
  @override
  Future<void> controlTransfer(
    TransferTaskView task,
    String action, {
    int? node,
    String? rename,
    TransferConnectionRef? sourceConnection,
    TransferConnectionRef? targetConnection,
  }) async {
    actions.add('${task.id}:$action');
  }

  @override
  Future<void> removeTransferTasks(Iterable<TransferTaskView> tasks) async {
    for (final t in tasks) {
      actions.add('${t.id}:remove');
    }
  }

  @override
  Future<String> restartTransfer(TransferTaskView task) async {
    actions.add('${task.id}:restart');
    return 'task-new';
  }
}

Finder row(int n) => find.byKey(ValueKey('live-transfer-task-$n'));

/// Opens the category's menu through the desktop's right-click.
Future<void> rightClick(WidgetTester tester, int n) async {
  await tester.tap(row(n), buttons: kSecondaryMouseButton);
  await tester.pumpAndSettle();
}

/// The long-press of the touch shell opens the same menu.
Future<void> longPress(WidgetTester tester, int n) async {
  await tester.longPress(row(n));
  await tester.pumpAndSettle();
}

Finder menuGroup(String title) => find.byWidgetPredicate(
  (widget) => widget is InkWell && widget.key == ValueKey('queue-group-$title'),
);

void main() {
  tearDown(() {
    touchShellOverride = null;
    androidSafOverride = null;
  });

  testWidgets('tasks land in the five categories with state text and icons', (
    tester,
  ) async {
    final model = QueueFixture()..allTasks = true;
    model.transferTasks = [
      task(0, state: 'Waiting', acknowledged: 0),
      task(1, state: 'Scanning'),
      task(2, state: 'Paused'),
      task(3, state: 'Partial', failed: 1),
      task(4, state: 'Cancelled', discarded: 2),
      task(5, state: 'Complete', upload: false),
      task(6, state: 'CompleteWithSkips', upload: false, skipped: 3),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: Desk.theme(false),
        home: Scaffold(
          body: SizedBox(
            width: 540,
            height: 700,
            child: LiveTransferQueue(model: model),
          ),
        ),
      ),
    );
    // Five categories in order; no 等待中 or 已结束 category any more.
    expect(QueueGroup.values.map((g) => groupLabel(g)).toList(), [
      '进行中',
      '已暂停',
      '失败',
      '已取消',
      '已完成',
    ]);
    expect(transferGroup(task(0, state: 'Waiting')), QueueGroup.active);
    expect(transferGroup(task(0, state: 'Stopping')), QueueGroup.active);
    expect(
      transferGroup(task(0, state: 'Waiting', explorer: true)),
      QueueGroup.active,
      reason: 'a shell-paced Explorer drag-out is in progress',
    );
    expect(
      transferGroup(task(0, state: 'CompleteWithSkips')),
      QueueGroup.completed,
    );
    expect(transferGroup(task(0, state: 'Cancelled')), QueueGroup.cancelled);
    expect(transferGroup(task(0, state: 'Partial')), QueueGroup.failed);
    expect(find.textContaining('活动与等待'), findsNothing);
    expect(find.textContaining('需要处理'), findsNothing);
    expect(find.textContaining('已结束'), findsNothing);
    // 进行中 is open while it holds tasks; the waiting task reads 等待中.
    expect(find.text('▾ 进行中 · 2'), findsOneWidget);
    expect(find.text('等待中'), findsOneWidget);
    expect(find.byTooltip('等待中'), findsOneWidget);
    expect(find.text('正在扫描'), findsOneWidget);
    // Collapsed by default: paused, failed and cancelled headers only.
    expect(find.text('▸ 已暂停 · 1'), findsOneWidget);
    expect(find.text('▸ 失败 · 1'), findsOneWidget);
    expect(find.text('▸ 已取消 · 1'), findsOneWidget);
    expect(row(2), findsNothing);
    expect(row(3), findsNothing);
    expect(row(4), findsNothing);
    // 已完成 starts open; both outcomes are 已完成, the skipped one carries
    // a badge and a tooltip naming the skipped count.
    expect(find.text('▾ 已完成 · 2'), findsOneWidget);
    expect(row(5), findsOneWidget);
    expect(row(6), findsOneWidget);
    expect(find.text('已完成'), findsNWidgets(2));
    expect(find.text('已结束 · 含跳过'), findsNothing);
    expect(find.byTooltip('已完成'), findsOneWidget);
    expect(find.byTooltip('已完成 · 跳过 3 项'), findsOneWidget);
    // Expanding the cancelled section shows the deletion summary.
    await tester.tap(menuGroup('cancelled'));
    await tester.pumpAndSettle();
    expect(find.text('已取消 · 已删除 2 个文件'), findsOneWidget);
    expect(find.byTooltip('已取消 · 已删除 2 个文件'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets(
    'a terminal paste task is an ordinary task marked 终端粘贴, never an image upload',
    (tester) async {
      final model = QueueFixture()..allTasks = true;
      model.transferTasks = [
        task(0, origin: 'terminal_paste'),
        task(1, state: 'Complete', upload: false, local: '/nonexistent/a.txt'),
      ];
      expect(terminalPaste(model.transferTasks[0]), isTrue);
      expect(terminalPaste(model.transferTasks[1]), isFalse);
      await tester.pumpWidget(
        MaterialApp(
          theme: Desk.theme(false),
          home: Scaffold(
            body: SizedBox(
              width: 540,
              height: 560,
              child: AnimatedBuilder(
                animation: model,
                builder: (_, _) => LiveTransferQueue(model: model),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Counted as ordinary activity in the five categories; the image
      // section does not exist for it.
      expect(find.text('▾ 进行中 · 1'), findsOneWidget);
      expect(find.text('▾ 已完成 · 1'), findsOneWidget);
      expect(find.text('1 活动 · 0 异常'), findsOneWidget);
      expect(find.textContaining('图片上传'), findsNothing);
      expect(find.byTooltip('终端粘贴 · 剪贴板文件上传到会话当前的SFTP目录'), findsOneWidget);
      // Its menu: 取消 only, no pause and no cross-session continue.
      await rightClick(tester, 0);
      expect(find.text('取消'), findsOneWidget);
      expect(find.text('暂停'), findsNothing);
      expect(find.text('选择连接继续此任务…'), findsNothing);
      await tester.tapAt(const Offset(760, 560));
      await tester.pumpAndSettle();
      // A panel task beside it keeps the ordinary menu and tools.
      model.transferTasks = [task(0, origin: 'terminal_paste'), task(2)];
      model.changed();
      await tester.pumpAndSettle();
      expect(find.text('▾ 进行中 · 2'), findsOneWidget);
      expect(find.text('2 活动 · 0 异常'), findsOneWidget);
      expect(find.byTooltip('暂停任务'), findsOneWidget);
      expect(find.byTooltip('取消上传'), findsNWidgets(2));
      await rightClick(tester, 2);
      expect(find.text('暂停'), findsOneWidget);
      expect(find.text('取消'), findsOneWidget);
      await tester.tapAt(const Offset(760, 560));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
    },
  );

  testWidgets('uploads expose per-item cancel in every open category', (
    tester,
  ) async {
    final model = QueueFixture()..allTasks = true;
    model.transferTasks = [
      task(0, state: 'Waiting', acknowledged: 0),
      task(1, folder: true, acknowledged: 0),
      task(2, state: 'Paused', acknowledged: 0),
      task(3, remoteMove: true, acknowledged: 0),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SizedBox(
            width: 540,
            height: 600,
            child: LiveTransferQueue(model: model),
          ),
        ),
      ),
    );
    expect(find.byTooltip('取消上传'), findsNWidgets(3));
    await tester.tap(menuGroup('paused'));
    await tester.pump();
    expect(find.byTooltip('取消上传'), findsNWidgets(4));
    Future<void> cancelUpload(int n) async {
      await tester.tap(
        find.descendant(of: row(n), matching: find.byTooltip('取消上传')),
      );
      // Running rows keep an indeterminate progress bar animating, so a
      // plain sequence of frames replaces pumpAndSettle here.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    // Nothing moved yet and every file is small: the three local tasks
    // cancel without a dialog, in row order (newest first).
    for (final n in [3, 1, 0, 2]) {
      await cancelUpload(n);
      // A server-to-server move can never take its source deletion back, so
      // it alone asks; confirming sends the cancel.
      if (n == 3) {
        expect(find.text('取消 1 个任务并删除已传输的文件？'), findsOneWidget);
        await tester.tap(find.text('取消并删除'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
      } else {
        expect(find.text('取消并删除'), findsNothing);
      }
    }
    expect(model.actions, [
      // The newest task renders first; the paused one joined after expanding.
      'task-3:cancel',
      'task-1:cancel',
      'task-0:cancel',
      'task-2:cancel',
    ]);
    expect(model.actions, hasLength(4));
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets('the task menu follows the category and acts on the selection', (
    tester,
  ) async {
    final model = QueueFixture()..allTasks = true;
    model.transferTasks = [
      task(0, state: 'Waiting', acknowledged: 0),
      task(1, state: 'Running'),
      task(2, state: 'Paused'),
      task(3, state: 'Partial', failed: 1),
      task(4, state: 'Complete', upload: false, local: '/nonexistent/a.txt'),
      task(5, state: 'Cancelled', upload: false),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: Desk.theme(false),
        home: Scaffold(
          body: SizedBox(
            width: 540,
            height: 560,
            child: AnimatedBuilder(
              animation: model,
              builder: (_, _) => LiveTransferQueue(model: model),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // 等待中 → 暂停/取消: a task still waiting for a slot pauses like a
    // running one (the pause removes its queue ticket).
    await rightClick(tester, 0);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('暂停'), findsOneWidget);
    expect(find.text('继续'), findsNothing);
    await tester.tapAt(const Offset(760, 560));
    await tester.pumpAndSettle();
    // 进行中 → 暂停/取消.
    await rightClick(tester, 1);
    expect(find.text('暂停'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    await tester.tap(find.text('暂停'));
    await tester.pumpAndSettle();
    expect(model.actions, ['task-1:pause']);
    // 已暂停 → 继续/取消.
    await tester.tap(menuGroup('paused'));
    await tester.pumpAndSettle();
    await rightClick(tester, 2);
    expect(find.text('继续'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('暂停'), findsNothing);
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    expect(model.actions.last, 'task-2:continue');
    // 失败 → 重试/取消并清理 (+ conflict handling when there are conflicts).
    await tester.tap(menuGroup('failed'));
    await tester.pumpAndSettle();
    await rightClick(tester, 3);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('取消并清理'), findsOneWidget);
    expect(find.text('暂停'), findsNothing);
    expect(find.text('取消'), findsNothing);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(model.actions.last, 'task-3:retry');
    // 已完成 → 打开文件/打开所在位置/移除记录; nothing to run.
    await rightClick(tester, 4);
    expect(find.text('打开文件'), findsOneWidget);
    expect(find.text('打开所在位置'), findsOneWidget);
    expect(find.text('移除记录'), findsOneWidget);
    expect(find.text('取消'), findsNothing);
    expect(find.text('暂停'), findsNothing);
    await tester.tap(find.text('移除记录'));
    await tester.pumpAndSettle();
    expect(model.actions.last, 'task-4:remove');
    // 已取消 → 移除记录/重新开始.
    await tester.tap(menuGroup('cancelled'));
    await tester.pumpAndSettle();
    await rightClick(tester, 5);
    expect(find.text('移除记录'), findsOneWidget);
    expect(find.text('重新开始'), findsOneWidget);
    await tester.tap(find.text('重新开始'));
    await tester.pumpAndSettle();
    expect(model.actions.last, 'task-5:restart');
    // A server-to-server task offers no single-session restart.
    model.transferTasks = [task(6, state: 'Cancelled', remoteMove: true)];
    model.changed();
    await tester.pumpAndSettle();
    await rightClick(tester, 6);
    expect(find.text('重新开始'), findsNothing);
    expect(find.text('移除记录'), findsOneWidget);
    await tester.tapAt(const Offset(760, 560));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets(
    'cancelling transferred bytes asks first and names the deletion',
    (tester) async {
      final model = QueueFixture()..allTasks = true;
      model.transferTasks = [
        task(0, createdFiles: 3),
        task(1, acknowledged: 0, total: 10),
        task(
          2,
          state: 'Paused',
          acknowledged: 0,
          total: 5 * 1024 * 1024 * 1024,
        ),
      ];
      await tester.pumpWidget(
        MaterialApp(
          theme: Desk.theme(false),
          home: Scaffold(
            body: SizedBox(
              width: 540,
              height: 600,
              child: LiveTransferQueue(model: model),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // Running with created files: the second confirmation spells out the
      // deletion of this task's own files; declining cancels nothing.
      await tester.tap(
        find.descendant(of: row(0), matching: find.byTooltip('取消上传')),
      );
      await tester.pumpAndSettle();
      expect(find.text('取消 1 个任务并删除已传输的文件？'), findsOneWidget);
      expect(find.textContaining('本任务已创建 3 个文件'), findsOneWidget);
      expect(find.textContaining('只删除本任务创建的文件'), findsOneWidget);
      expect(find.textContaining('改用“暂停”'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('取消 1 个任务并删除已传输的文件？'), findsNothing);
      expect(model.actions, isEmpty);
      // A big file that moved nothing yet still asks (big enough to hurt).
      await tester.tap(menuGroup('paused'));
      await tester.pumpAndSettle();
      await rightClick(tester, 2);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('取消 1 个任务并删除已传输的文件？'), findsOneWidget);
      await tester.tap(find.text('取消并删除'));
      await tester.pumpAndSettle();
      expect(model.actions, ['task-2:cancel']);
      // Accepting on the running task deletes through the core.
      await tester.tap(
        find.descendant(of: row(0), matching: find.byTooltip('取消上传')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消并删除'));
      await tester.pumpAndSettle();
      expect(model.actions, ['task-2:cancel', 'task-0:cancel']);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
    },
  );

  testWidgets('touch shell: a long-press on a task opens the same menu', (
    tester,
  ) async {
    touchShellOverride = true;
    final model = QueueFixture()..allTasks = true;
    model.transferTasks = [task(0, state: 'Paused')];
    await tester.pumpWidget(
      MaterialApp(
        theme: Desk.theme(false),
        home: Scaffold(
          body: SizedBox(
            width: 400,
            height: 600,
            child: LiveTransferQueue(model: model),
          ),
        ),
      ),
    );
    await tester.tap(menuGroup('paused'));
    await tester.pumpAndSettle();
    await longPress(tester, 0);
    expect(find.text('继续'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    expect(model.actions, ['task-0:continue']);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets(
    'category expansion: 已完成 opens first, toggles are remembered, 进行中 folds when empty',
    (tester) async {
      final model = QueueFixture()..allTasks = true;
      model.transferTasks = [
        task(0),
        task(1, state: 'Complete', upload: false),
        task(2, state: 'Paused'),
      ];
      Widget build() => MaterialApp(
        theme: Desk.theme(false),
        home: Scaffold(
          body: SizedBox(
            width: 540,
            height: 600,
            child: AnimatedBuilder(
              animation: model,
              builder: (_, _) =>
                  LiveTransferQueue(model: model, key: UniqueKey()),
            ),
          ),
        ),
      );
      await tester.pumpWidget(build());
      expect(find.text('▾ 进行中 · 1'), findsOneWidget);
      expect(row(0), findsOneWidget);
      expect(find.text('▾ 已完成 · 1'), findsOneWidget);
      expect(row(1), findsOneWidget);
      expect(find.text('▸ 已暂停 · 1'), findsOneWidget);
      // Collapse the open ones by hand, open the paused one.
      await tester.tap(menuGroup('completed'));
      await tester.pumpAndSettle();
      await tester.tap(menuGroup('active'));
      await tester.pumpAndSettle();
      await tester.tap(menuGroup('paused'));
      await tester.pumpAndSettle();
      expect(find.text('▸ 已完成 · 1'), findsOneWidget);
      expect(row(1), findsNothing);
      expect(find.text('▸ 进行中 · 1'), findsOneWidget);
      expect(row(0), findsNothing);
      expect(find.text('▾ 已暂停 · 1'), findsOneWidget);
      expect(row(2), findsOneWidget);
      // Re-entering the queue (a new widget state) keeps the hand toggles.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(build());
      expect(find.text('▸ 已完成 · 1'), findsOneWidget);
      expect(row(1), findsNothing);
      expect(find.text('▸ 进行中 · 1'), findsOneWidget);
      expect(find.text('▾ 已暂停 · 1'), findsOneWidget);
      expect(row(2), findsOneWidget);
      // 进行中 keeps showing, folded, once its last task leaves.
      model.transferTasks = [
        task(1, state: 'Complete', upload: false),
        task(2, state: 'Paused'),
      ];
      model.changed();
      await tester.pumpAndSettle();
      expect(find.text('▸ 进行中 · 0'), findsOneWidget);
      // A fresh session (no hand toggles): the active section folds itself
      // when it empties and opens again when the next task arrives.
      model.queueSectionsOpen.remove('active');
      model.changed();
      await tester.pumpAndSettle();
      expect(find.text('▸ 进行中 · 0'), findsOneWidget);
      model.transferTasks = [task(3, state: 'Waiting', acknowledged: 0)];
      model.changed();
      await tester.pumpAndSettle();
      expect(find.text('▾ 进行中 · 1'), findsOneWidget);
      expect(row(3), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
    },
  );

  testWidgets('已完成 and 已取消 headers clear their own records; 失败 offers 全部重试', (
    tester,
  ) async {
    final model = QueueFixture()..allTasks = true;
    model.transferTasks = [
      task(0, state: 'Complete', upload: false),
      task(1, state: 'Cancelled', upload: false),
      task(2, state: 'Partial', failed: 1),
      task(3, state: 'Failed'),
      task(4, state: 'Running'),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: Desk.theme(false),
        home: Scaffold(
          body: SizedBox(
            width: 540,
            height: 700,
            child: LiveTransferQueue(model: model),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('全部重试'));
    await tester.pumpAndSettle();
    expect(model.actions, ['task-3:retry', 'task-2:retry']);
    await tester.tap(menuGroup('cancelled'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('清理已取消记录'));
    await tester.pumpAndSettle();
    expect(model.actions.last, 'task-1:remove');
    expect(model.actions, isNot(contains('task-0:remove')));
    expect(find.byTooltip('清理已完成记录'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets(
    '进行中/已暂停/失败 headers pause, continue and cancel their own tasks; 全部取消 confirms once with the per-task rule',
    (tester) async {
      final model = QueueFixture()..allTasks = true;
      model.transferTasks = [
        task(0, state: 'Waiting', acknowledged: 0),
        task(1, state: 'Running'),
        task(2, state: 'Running', explorer: true),
        task(3, state: 'Running', origin: 'terminal_paste'),
        task(4, state: 'Paused'),
        task(5, state: 'Paused', remoteMove: true, movePhase: 'Intent'),
        task(6, state: 'Failed', failed: 1),
        task(7, state: 'Complete'),
        task(8, state: 'Cancelled'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          theme: Desk.theme(false),
          home: Scaffold(
            body: SizedBox(
              width: 540,
              height: 900,
              child: LiveTransferQueue(model: model),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Finder inHeader(String group, String tooltip) => find.descendant(
        of: menuGroup(group),
        matching: find.byTooltip(tooltip),
      );
      // One control per category that can use it; the ended categories and
      // the 失败 category (its 全部重试 stays) offer no pause or continue.
      expect(find.byTooltip('全部暂停'), findsOneWidget);
      expect(find.byTooltip('全部继续'), findsOneWidget);
      expect(inHeader('active', '全部取消'), findsOneWidget);
      expect(inHeader('paused', '全部取消'), findsOneWidget);
      expect(inHeader('failed', '全部取消'), findsOneWidget);
      expect(inHeader('completed', '全部取消'), findsNothing);
      expect(inHeader('cancelled', '全部取消'), findsNothing);
      expect(inHeader('completed', '全部暂停'), findsNothing);
      expect(find.byTooltip('全部重试'), findsOneWidget);
      // No selection: the selection toolbar keeps its refresh button only.
      expect(find.byTooltip('批量暂停'), findsNothing);
      expect(find.byTooltip('批量取消'), findsNothing);
      expect(find.byTooltip('刷新任务'), findsOneWidget);

      // 全部暂停: the waiting row is paused first, then the running rows in
      // queue order — a waiter paused only after the runners would be
      // started by the first slot they free. Explorer-paced and
      // terminal-paste rows keep the per-task rule and are not paused; the
      // selection stays empty.
      await tester.tap(find.byTooltip('全部暂停'));
      await tester.pumpAndSettle();
      expect(model.actions, ['task-0:pause', 'task-1:pause']);
      expect(find.byTooltip('批量暂停'), findsNothing);

      // 全部继续: an unconfirmed server-to-server move is never resent.
      await tester.tap(find.byTooltip('全部继续'));
      await tester.pumpAndSettle();
      expect(model.actions.sublist(2), ['task-4:continue']);
      expect(find.text('1 个移动结果未确认，请单独检查；未重发'), findsOneWidget);

      // 全部取消 of 已暂停: one paused task moved bytes, so the per-task
      // confirmation appears once, naming the count, and declines issue
      // nothing.
      await tester.tap(inHeader('paused', '全部取消'));
      await tester.pumpAndSettle();
      expect(find.text('取消 2 个任务并删除已传输的文件？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(model.actions.length, 3);

      // Accepted: every non-ended task of the category cancels, in queue
      // order, and the confirmation covers the whole set at once.
      await tester.tap(inHeader('paused', '全部取消'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消并删除'));
      await tester.pumpAndSettle();
      expect(model.actions.sublist(3), ['task-5:cancel', 'task-4:cancel']);

      // 进行中: the waiting row cancels first (nothing to delete yet), then
      // the Explorer drag-out and the paste cancel like any other task; a
      // single confirmation names all four.
      await tester.tap(inHeader('active', '全部取消'));
      await tester.pumpAndSettle();
      expect(find.text('取消 4 个任务并删除已传输的文件？'), findsOneWidget);
      await tester.tap(find.text('取消并删除'));
      await tester.pumpAndSettle();
      expect(model.actions.sublist(5), [
        'task-0:cancel',
        'task-3:cancel',
        'task-2:cancel',
        'task-1:cancel',
      ]);
      // The right-click menu is untouched: a paused row still offers 继续.
      await rightClick(tester, 4);
      expect(find.text('继续'), findsOneWidget);
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      // Let the unchecked-move notice's SnackBar timer run out.
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text('1 个移动结果未确认，请单独检查；未重发'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
    },
  );

  testWidgets(
    '全部暂停 reaches the waiting tasks before the running ones, uploads and downloads alike',
    (tester) async {
      final model = QueueFixture()..allTasks = true;
      // Queue order is newest first, so both running rows sit above the
      // waiting ones. Pausing the runners first would free a slot per stop
      // and start a waiter the same command has not reached yet.
      model.transferTasks = [
        task(0, state: 'Waiting', acknowledged: 0),
        task(1, state: 'Waiting', acknowledged: 0, upload: false),
        task(2, state: 'Running', upload: false),
        task(3, state: 'Running'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          theme: Desk.theme(false),
          home: Scaffold(
            body: SizedBox(
              width: 540,
              height: 560,
              child: LiveTransferQueue(model: model),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('▾ 进行中 · 4'), findsOneWidget);
      // A waiter offers the row pause tool and the menu's 暂停 like a runner.
      expect(find.byTooltip('暂停任务'), findsNWidgets(4));
      await rightClick(tester, 0);
      expect(find.text('暂停'), findsOneWidget);
      await tester.tap(find.text('暂停'));
      await tester.pumpAndSettle();
      expect(model.actions, ['task-0:pause']);
      // 全部暂停: both waiters first, then the runners in queue order.
      await tester.tap(find.byTooltip('全部暂停'));
      await tester.pumpAndSettle();
      expect(model.actions.sublist(1), [
        'task-0:pause',
        'task-1:pause',
        'task-3:pause',
        'task-2:pause',
      ]);
      // A paused waiter is 已暂停 like any paused task, never 进行中.
      expect(transferGroup(task(0, state: 'Paused')), QueueGroup.paused);
      expect(
        transferGroup(task(0, state: 'Paused', upload: false)),
        QueueGroup.paused,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
    },
  );

  testWidgets(
    'touch shell: the category headers offer the same batch controls',
    (tester) async {
      touchShellOverride = true;
      final model = QueueFixture()..allTasks = true;
      model.transferTasks = [
        task(0, state: 'Running'),
        task(1, state: 'Paused'),
        task(2, state: 'Failed', failed: 1),
      ];
      await tester.pumpWidget(
        MaterialApp(
          theme: Desk.theme(false),
          home: Scaffold(
            body: SizedBox(
              width: 360,
              height: 600,
              child: LiveTransferQueue(model: model),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('全部暂停'), findsOneWidget);
      expect(find.byTooltip('全部继续'), findsOneWidget);
      expect(find.byTooltip('全部取消'), findsNWidgets(3));
      // The 360dp touch panel lays the two 进行中 controls out without overflow.
      expect(tester.takeException(), isNull);
      await tester.tap(find.byTooltip('全部暂停'));
      await tester.pumpAndSettle();
      expect(model.actions, ['task-0:pause']);
      await tester.tap(find.byTooltip('全部继续'));
      await tester.pumpAndSettle();
      expect(model.actions.last, 'task-1:continue');
      await tester.tap(
        find.descendant(
          of: menuGroup('failed'),
          matching: find.byTooltip('全部取消'),
        ),
      );
      await tester.pumpAndSettle();
      // The failed task moved 100 bytes: the per-task confirmation applies.
      expect(find.text('取消 1 个任务并删除已传输的文件？'), findsOneWidget);
      await tester.tap(find.text('取消并删除'));
      await tester.pumpAndSettle();
      expect(model.actions.last, 'task-2:cancel');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
    },
  );

  testWidgets(
    'completed downloads open their own file or folder without SSH or a new transfer',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'hspterm-download-open-',
      );
      final file = File('${directory.path}/fixture.txt');
      file.writeAsStringSync('fixture');
      final model = QueueFixture()..allTasks = true;
      model.transferTasks = [
        task(0, state: 'Complete', upload: false, local: file.path),
        task(
          1,
          state: 'CompleteWithSkips',
          upload: false,
          folder: true,
          local: directory.path,
        ),
        task(2, upload: false, local: file.path),
      ];
      final opened = <Uri>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: Desk.theme(false),
          home: Scaffold(
            body: SizedBox(
              width: 540,
              height: 600,
              child: LiveTransferQueue(
                model: model,
                launchLocal: (uri) async {
                  opened.add(uri);
                  return true;
                },
              ),
            ),
          ),
        ),
      );
      // 已完成 is open on first entry; no toggle needed.
      expect(find.text('▾ 已完成 · 2'), findsOneWidget);
      final row = find.byKey(const ValueKey('live-transfer-task-0'));
      await tester.runAsync(() async {
        await tester.tap(
          find.descendant(of: row, matching: find.byTooltip('打开文件')),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
      await tester.pumpAndSettle();
      expect(opened.single, Uri.file(file.absolute.path));
      await tester.runAsync(() async {
        await tester.tap(
          find.descendant(of: row, matching: find.byTooltip('打开所在位置')),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
      await tester.pumpAndSettle();
      expect(opened.last, Uri.directory(directory.absolute.path));
      final folder = find.byKey(const ValueKey('live-transfer-task-1'));
      await tester.runAsync(() async {
        await tester.tap(
          find.descendant(of: folder, matching: find.byTooltip('打开目录')),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
      await tester.pumpAndSettle();
      expect(opened.last, Uri.directory(directory.absolute.path));
      expect(opened, hasLength(3));
      expect(model.actions, isEmpty);
      final active = find.byKey(const ValueKey('live-transfer-task-2'));
      expect(
        find.descendant(of: active, matching: find.byTooltip('打开文件')),
        findsNothing,
      );
      file.deleteSync();
      await tester.runAsync(() async {
        await tester.tap(
          find.descendant(of: row, matching: find.byTooltip('打开文件')),
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
      });
      await tester.pumpAndSettle();
      expect(opened, hasLength(3));
      expect(find.textContaining('已不存在'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
      directory.deleteSync(recursive: true);
    },
  );

  testWidgets('an unknown suffix opens as the chosen type on the touch shell', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('hspterm-open-as-');
    final file = File('${directory.path}/weird.qz9');
    file.writeAsStringSync('fixture');
    touchShellOverride = true;
    androidSafOverride = true;
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(
      () => messenger.setMockMethodCallHandler(androidFileChannel, null),
    );
    messenger.setMockMethodCallHandler(androidFileChannel, (call) async {
      calls.add(call);
      return null;
    });
    final model = QueueFixture()..allTasks = true;
    model.transferTasks = [
      task(0, state: 'Complete', upload: false, local: file.path),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: Desk.theme(false),
        home: Scaffold(
          body: SizedBox(
            width: 400,
            height: 600,
            child: LiveTransferQueue(model: model),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('打开文件'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pumpAndSettle();
    // Unknown suffix: the "打开为" chooser, never the system's guess.
    expect(calls, isEmpty);
    expect(find.text('打开为…'), findsOneWidget);
    expect(find.textContaining('weird.qz9'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('queue-open-as-text')));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pumpAndSettle();
    expect(calls.single.method, 'viewFile');
    expect(calls.single.arguments['mimes'], ['text/*']);
    expect(find.text('打开为…'), findsNothing);
    // Dismissing the chooser launches nothing.
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('打开文件'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(calls, hasLength(1));
    expect(unknownFileSuffix('weird.qz9'), isTrue);
    expect(unknownFileSuffix('archive.zip'), isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
    directory.deleteSync(recursive: true);
  });

  testWidgets('a known suffix still opens with the system on the touch shell', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('hspterm-open-txt-');
    final file = File('${directory.path}/notes.txt');
    file.writeAsStringSync('fixture');
    touchShellOverride = true;
    androidSafOverride = true;
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    addTearDown(
      () => messenger.setMockMethodCallHandler(androidFileChannel, null),
    );
    messenger.setMockMethodCallHandler(androidFileChannel, (call) async {
      calls.add(call);
      return null;
    });
    final model = QueueFixture()..allTasks = true;
    model.transferTasks = [
      task(0, state: 'Complete', upload: false, local: file.path),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: Desk.theme(false),
        home: Scaffold(
          body: SizedBox(
            width: 400,
            height: 600,
            child: LiveTransferQueue(model: model),
          ),
        ),
      ),
    );
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('打开文件'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pumpAndSettle();
    expect(find.text('打开为…'), findsNothing);
    expect(calls.single.method, 'viewFile');
    expect(calls.single.arguments['mimes'], isNull);
    // 打开所在位置 on the phone goes to the 本地文件 pane at the folder.
    expect(model.localFiles, isFalse);
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('打开所在位置'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pumpAndSettle();
    expect(model.localFiles, isTrue);
    expect(model.localFilesRequest, directory.absolute.path);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
    directory.deleteSync(recursive: true);
  });

  testWidgets(
    'Explorer drag-out waiting for the drop is in progress and offers no pause or resume',
    (tester) async {
      final model = QueueFixture()..allTasks = true;
      // A shell-paced drag-out: descriptors enumerated, waiting for the
      // user to drop it in Explorer. It belongs to 进行中 with its own
      // state label, and neither pause nor continue applies to it.
      model.transferTasks = [task(0, state: 'Waiting', explorer: true)];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 540,
              height: 420,
              child: LiveTransferQueue(model: model),
            ),
          ),
        ),
      );
      expect(find.text('▾ 进行中 · 1'), findsOneWidget);
      expect(find.text('描述符就绪 · 等待放置'), findsOneWidget);
      expect(find.text('等待中'), findsNothing);
      expect(find.byTooltip('继续任务'), findsNothing);
      expect(find.byTooltip('暂停任务'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
    },
  );
  testWidgets(
    'expanded folder task lists only bounded active files with individual acknowledged bytes',
    (tester) async {
      final m = QueueFixture()..allTasks = true;
      m.transferTasks = [
        task(
          0,
          activeFiles: const [
            TransferActiveFile(
              path: 'nested/first.bin',
              acknowledged: 1024,
              total: 4096,
            ),
            TransferActiveFile(
              path: '中文/second.bin',
              acknowledged: 2048,
              total: 8192,
            ),
          ],
        ),
      ];
      await tester.pumpWidget(
        MaterialApp(
          theme: Desk.theme(false),
          home: Scaffold(
            body: SizedBox(
              width: 380,
              height: 500,
              child: LiveTransferQueue(model: m),
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('展开任务详情'));
      await tester.pump();
      expect(find.text('当前文件：nested/first.bin'), findsOneWidget);
      expect(find.text('当前文件：中文/second.bin'), findsOneWidget);
      expect(find.text('1.0 KiB / 4.0 KiB'), findsOneWidget);
      expect(find.text('2.0 KiB / 8.0 KiB'), findsOneWidget);
      expect(find.text('当前文件：item-0.txt'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );
  testWidgets(
    'metadata move shows source and target without invented file-byte progress',
    (tester) async {
      final m = QueueFixture()..allTasks = true;
      m.transferTasks = [task(0, state: 'Complete', remoteMove: true)];
      await tester.pumpWidget(
        MaterialApp(
          theme: Desk.theme(false),
          home: Scaffold(
            body: SizedBox(
              width: 380,
              height: 400,
              child: LiveTransferQueue(model: m),
            ),
          ),
        ),
      );
      // 已完成 is open on first entry.
      final row = find.byKey(const ValueKey('live-transfer-task-0'));
      expect(row, findsOneWidget);
      await tester.tap(
        find.descendant(of: row, matching: find.byTooltip('展开任务详情')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('远端移动：/source/item-0.txt'), findsOneWidget);
      expect(find.text('服务器直接移动；未扫描内部目录，不统计传输字节'), findsOneWidget);
      expect(find.text('服务器直接移动 · 无正文中转'), findsOneWidget);
      expect(find.textContaining('0 B /'), findsNothing);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.descendant(
                of: row,
                matching: find.byType(LinearProgressIndicator),
              ),
            )
            .value,
        1,
      );
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );
  testWidgets(
    'batch conflict decision is explicit and scoped to the clicked task',
    (tester) async {
      final m = QueueFixture()..allTasks = true;
      m.transferTasks = [
        task(0, state: 'Partial', conflicts: 2, failed: 1),
        task(1, state: 'Paused'),
      ];
      await tester.pumpWidget(
        MaterialApp(
          theme: Desk.theme(false),
          home: Scaffold(
            body: SizedBox(
              width: 380,
              height: 400,
              child: LiveTransferQueue(model: m),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // The queue now prompts once on discovering conflicts; explicitly
      // decline before testing the manually reopened task menu.
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.tap(menuGroup('failed'));
      await tester.pumpAndSettle();
      await tester.tap(menuGroup('paused'));
      await tester.pumpAndSettle();
      await tester.tap(row(1));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tap(row(0));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      Future<void> open() async {
        await tester.tap(row(0), buttons: kSecondaryMouseButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('处理本任务同名冲突…'));
        await tester.pumpAndSettle();
      }

      await open();
      expect(find.text('处理 2 个同名冲突？'), findsOneWidget);
      expect(find.textContaining('已成功文件和其他失败项不受影响'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(m.actions, isEmpty);
      await open();
      await tester.tap(find.text('全部明确从头覆盖'));
      await tester.pumpAndSettle();
      expect(m.actions, ['task-0:overwrite_conflicts']);
      await open();
      await tester.tap(find.text('全部跳过'));
      await tester.pumpAndSettle();
      await open();
      await tester.tap(find.text('全部更名另存'));
      await tester.pumpAndSettle();
      expect(m.actions, [
        'task-0:overwrite_conflicts',
        'task-0:skip_conflicts',
        'task-0:rename_conflicts',
      ]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'large real queue builds only visible rows and routes Ctrl multiselect',
    (tester) async {
      final m = QueueFixture()..allTasks = true;
      m.transferTasks = List.generate(2000, task);
      await tester.pumpWidget(
        MaterialApp(
          theme: Desk.theme(false),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 380,
                height: 300,
                child: AnimatedBuilder(
                  animation: m,
                  builder: (_, _) => LiveTransferQueue(model: m),
                ),
              ),
            ),
          ),
        ),
      );
      // Newest task first: task-1999 (enqueued last) is the top visible row
      // and task-0 is far offscreen, so only the head of the queue builds.
      expect(find.text('item-0.txt'), findsNothing);
      expect(
        find.byKey(const ValueKey('live-transfer-task-1999')),
        findsOneWidget,
      );
      expect(find.byType(Text).evaluate().length, lessThan(100));
      await tester.tap(find.byKey(const ValueKey('live-transfer-task-1999')));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tap(find.byKey(const ValueKey('live-transfer-task-1998')));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.tap(find.byTooltip('批量暂停'));
      await tester.pumpAndSettle();
      expect(m.actions, ['task-1999:pause', 'task-1998:pause']);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'compact queue supports text scaling and shows the completed row it opens with',
    (tester) async {
      final m = QueueFixture()..allTasks = true;
      m.transferTasks = [task(0), task(1, state: 'Complete', upload: false)];
      m.transferRates['task-0'] = TransferRate()
        ..sample(
          acknowledged: 0,
          total: 1000,
          running: true,
          elapsed: Duration.zero,
        )
        ..sample(
          acknowledged: 100,
          total: 1000,
          running: true,
          elapsed: const Duration(milliseconds: 500),
        );
      for (final scale in [1.0, 1.5]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: Desk.theme(false),
            home: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: Scaffold(
                body: Align(
                  alignment: Alignment.topLeft,
                  child: SizedBox(
                    width: 260,
                    height: 260,
                    child: LiveTransferQueue(model: m),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        // 已完成 opens on the first visit; collapsing it folds the row away.
        expect(find.text('item-1.txt'), findsOneWidget);
        await tester.tap(menuGroup('completed'));
        await tester.pumpAndSettle();
        expect(find.text('item-1.txt'), findsNothing);
        m.queueSectionsOpen.clear();
        await tester.pump();
        expect(find.textContaining('200 B/s'), findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'text scale $scale');
      }
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );
}
