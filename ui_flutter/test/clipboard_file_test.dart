import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/design.dart';
import 'package:hspterm/src/rust/transfers.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/view.dart';
import 'package:hspterm/workbench/clipboard_file.dart';
import 'package:hspterm/workbench/image_upload_task.dart';
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/queue.dart';
import 'package:hspterm/workbench/queue_groups.dart';

import 'support/fake_backend.dart';
import 'support/terminal_cleanup.dart';
import 'transfer_connection_selection_test.dart' show session;
import 'transfer_queue_test.dart' show menuGroup, rightClick, row, task;

/// One submission as the paste made it.
typedef Submission = (
  TerminalSession,
  List<LocalTransferRequest>,
  int,
  bool,
  String?,
);

/// Paste-side fixture: the submission is recorded and the queue shows
/// [outcome] right away, as the real refresh would after the enqueue.
class PasteModel extends LiveWorkbenchModel {
  PasteModel(this.items);
  final List<LiveTerminalSession> items;
  LiveTerminalSession? selected;
  @override
  List<TerminalSession> get sessions => List.unmodifiable(items);
  @override
  LiveTerminalSession? get focus => selected;
  final submissions = <Submission>[];
  List<TransferTaskView> outcome = const [];
  @override
  Future<List<String>> submitFileTransfers(
    TerminalSession source,
    List<LocalTransferRequest> requests, {
    required int generation,
    required bool upload,
    String? origin,
  }) async {
    submissions.add((source, List.of(requests), generation, upload, origin));
    transferTasks = List.of(outcome);
    return [for (var n = 0; n < requests.length; n++) 'task-$n'];
  }

  @override
  Future<void> refreshTransfers() async {}
}

/// Queue-side fixture: every operation is recorded, nothing reaches the core.
class PasteQueueModel extends LiveWorkbenchModel {
  PasteQueueModel(this.items);
  final List<LiveTerminalSession> items;
  LiveTerminalSession? selected;
  @override
  List<TerminalSession> get sessions => List.unmodifiable(items);
  @override
  LiveTerminalSession? get focus => selected;
  final actions = <String>[];
  final locates = <String>[];
  final deletes = <(String, List<String>)>[];

  /// Paths the server refuses, by path.
  Set<String> refused = {};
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

  @override
  Future<void> locateTerminalPath(TerminalSession session, String text) async {
    locates.add('${(session as LiveTerminalSession).id}:$text');
  }

  @override
  Future<RemoteDeleteResult> deleteRemotePaths(
    TerminalSession session,
    List<String> paths,
  ) async {
    deletes.add(((session as LiveTerminalSession).id, List.of(paths)));
    return RemoteDeleteResult(
      succeeded: [
        for (final p in paths)
          if (!refused.contains(p)) p,
      ],
      failed: [
        for (final p in paths)
          if (refused.contains(p)) RemoteDeleteFailure(p, 'Failure', '拒绝'),
      ],
    );
  }

  @override
  Future<void> refreshTransfers() async {}
}

TransferTaskView pasteTask(
  int n, {
  String state = 'Running',
  String? remote,
  int acknowledged = 100,
  int skipped = 0,
  int failed = 0,
  int createdFiles = 0,
}) => task(
  n,
  state: state,
  origin: terminalPasteOrigin,
  hostId: 'host-fixture',
  terminalGeneration: 4,
  remote: remote ?? '/data/current/item-$n.txt',
  acknowledged: acknowledged,
  skipped: skipped,
  failed: failed,
  createdFiles: createdFiles,
);

Future<void> pumpQueue(WidgetTester tester, PasteQueueModel model) =>
    tester.pumpWidget(
      MaterialApp(
        theme: Desk.theme(false),
        home: Scaffold(
          body: SizedBox(
            width: 540,
            height: 700,
            child: AnimatedBuilder(
              animation: model,
              builder: (_, _) => LiveTransferQueue(model: model),
            ),
          ),
        ),
      ),
    );

/// A context the paste can show its notices in.
Future<BuildContext> pumpHost(WidgetTester tester) async {
  late BuildContext context;
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (c) {
            context = c;
            return const SizedBox();
          },
        ),
      ),
    ),
  );
  return context;
}

const twoUris = ['/tmp/one.txt', '/tmp/two.txt'];

/// Runs [work] in the widget clock — the controller's input chain completes
/// through fake microtasks, so a plain `runAsync` would wait forever — and
/// returns its error, or null when it completed.
Future<Object?> pumpOutcome(WidgetTester tester, Future<void> work) async {
  Object? failure;
  var done = false;
  unawaited(
    work.then(
      (_) => done = true,
      onError: (Object error) {
        done = true;
        failure = error;
      },
    ),
  );
  for (var n = 0; n < 10 && !done; n++) {
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  }
  expect(done, true, reason: 'the paste did not complete');
  return failure;
}

void main() {
  test('clipboard file names keep their basename and reject unsafe input', () {
    expect(clipboardFileName(Uri.file('/tmp/报告 final.txt')), '报告 final.txt');
    expect(clipboardFileName(Uri.parse('file:///home/u/a%20b.txt')), 'a b.txt');
    for (final bad in [
      Uri.parse('file:///home/u/'),
      Uri.parse('file:///home/u/..'),
      Uri.parse('file:///home/u/.'),
      Uri.parse('file:///home/u/a\u0000b'),
      Uri.parse('file:///home/u/${'x' * 256}'),
    ]) {
      expect(() => clipboardFileName(bad), throwsStateError);
    }
    expect(remoteTarget('/', 'a.txt'), '/a.txt');
    expect(remoteTarget('/data', 'a.txt'), '/data/a.txt');
    expect(typedRemotePath('/data/a.txt'), isTrue);
    expect(typedRemotePath('data/a.txt'), isFalse);
    expect(typedRemotePath('/data/a\u0007b.txt'), isFalse);
  });

  test('clipboard files are read from their original path; a vanished file is refused by name', () async {
    final directory = await Directory.systemTemp.createTemp('clipboard-read-');
    try {
      final file = File('${directory.path}/report.txt')
        ..writeAsBytesSync([1, 2, 3]);
      final kept = await readClipboardFiles([file.uri], () => true);
      expect(kept.single.name, 'report.txt');
      // The user's own file is the task's local source: no private copy.
      expect(kept.single.local.path, file.path);
      expect(
        () => readClipboardFiles([file.uri], () => false),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('原终端已改变'),
          ),
        ),
      );
      expect(
        () => readClipboardFiles([
          file.uri,
          Uri.file('${directory.path}/missing.txt'),
        ], () => true),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('missing.txt'),
          ),
        ),
      );
      expect(
        () => readClipboardFiles([
          for (var n = 0; n <= maxClipboardFileCount; n++) file.uri,
        ], () => true),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('128'),
          ),
        ),
      );
    } finally {
      await directory.delete(recursive: true);
    }
  });

  testWidgets(
    'settleTransfers ends on paused, vanished and never-listed records, and on request',
    (tester) async {
      final source = session('Files', 1, 4);
      final model = PasteModel([source])..selected = source;
      // A paused task never ends by itself: it settles. A busy record that
      // leaves the queue settles with its last snapshot.
      model.transferTasks = [
        pasteTask(0, state: 'Paused'),
        pasteTask(1, state: 'Running'),
      ];
      var polls = 0;
      var settled = await settleTransfers(
        model,
        ['task-0', 'task-1'],
        stop: () => false,
        wait: () async {
          polls++;
          model.transferTasks = [pasteTask(0, state: 'Paused')];
        },
      );
      expect(polls, 1);
      expect(settled.map((t) => t.id), ['task-0', 'task-1']);
      expect(settled.last.busy, isTrue);
      // An ID a fresh read never lists is given up after that one read.
      model.transferTasks = [];
      polls = 0;
      settled = await settleTransfers(
        model,
        ['task-7'],
        stop: () => false,
        wait: () async => polls++,
      );
      expect(polls, 1);
      expect(settled, isEmpty);
      // The caller's stop ends the wait at once, snapshots in hand.
      model.transferTasks = [pasteTask(2, state: 'Running')];
      settled = await settleTransfers(
        model,
        ['task-2'],
        stop: () => true,
        wait: () async => polls++,
      );
      expect(settled.single.id, 'task-2');
      expect(polls, 1);
      await tester.pumpWidget(const SizedBox());
      await drainAsync(tester, model.shutdown());
      model.dispose();
    },
  );

  testWidgets(
    'multi-file paste submits ordinary upload tasks into the current SFTP directory and types only the successful paths',
    (tester) async {
      final source = session('Files', 1, 4)..path = '/data/current';
      final model = PasteModel([source])..selected = source;
      model.outcome = [
        pasteTask(0, state: 'Complete', remote: '/data/current/one.txt'),
        pasteTask(
          1,
          state: 'Failed',
          remote: '/data/current/two.txt',
          failed: 1,
        ),
      ];
      final context = await pumpHost(tester);
      final pasted = <(int, int, List<String>)>[];
      var handled = false;
      await drainAsync(
        tester,
        pasteClipboardFiles(
          context,
          model,
          source,
          uris: () async => [for (final p in twoUris) Uri.file(p)],
          read: (uris, current) async => [
            ClipboardFileEntry(
              local: File(uris[0].toFilePath()),
              name: 'one.txt',
            ),
            ClipboardFileEntry(
              local: File(uris[1].toFilePath()),
              name: 'two.txt',
            ),
          ],
          paste: (id, generation, paths) async {
            pasted.add((id, generation, List.of(paths)));
          },
        ).then((value) => handled = value),
      );
      await tester.pumpAndSettle();
      expect(handled, true);
      // One submission, exactly like the file panels': the clipboard files
      // themselves as local sources, the session's current SFTP directory
      // plus each file name as the destinations, marked as a terminal paste.
      final (who, requests, generation, upload, origin) =
          model.submissions.single;
      expect(who, same(source));
      expect(generation, 4);
      expect(upload, true);
      expect(origin, 'terminal_paste');
      expect(requests.map((r) => (r.local, r.remote)), [
        ('/tmp/one.txt', '/data/current/one.txt'),
        ('/tmp/two.txt', '/data/current/two.txt'),
      ]);
      // Regular transfer tasks, never image tiles.
      expect(model.imageUploads, isEmpty);
      expect(
        model.transferTasks.map((t) => t.origin),
        everyElement('terminal_paste'),
      );
      // Only the finished upload reaches the terminal input, once.
      expect(pasted, hasLength(1));
      expect((pasted.single.$1, pasted.single.$2), (1, 4));
      expect(pasted.single.$3, ['/data/current/one.txt']);
      expect(find.textContaining('已填入 1 个文件路径，1 个未成功'), findsOneWidget);
      // The one-paste gate is released.
      expect(model.beginImagePaste(source.id), true);
      model.endImagePaste(source.id);
      await tester.pumpWidget(const SizedBox());
      await drainAsync(tester, model.shutdown());
      model.dispose();
    },
  );

  testWidgets('the paste waits for running uploads, then types once', (
    tester,
  ) async {
    final source = session('Files', 1, 4)..path = '/data/current';
    final model = PasteModel([source])..selected = source;
    model.outcome = [pasteTask(0, state: 'Running')];
    final context = await pumpHost(tester);
    final pasted = <List<String>>[];
    var polls = 0;
    await drainAsync(
      tester,
      pasteClipboardFiles(
        context,
        model,
        source,
        uris: () async => [Uri.file(twoUris[0])],
        read: (uris, current) async => [
          ClipboardFileEntry(
            local: File(uris[0].toFilePath()),
            name: 'one.txt',
          ),
        ],
        wait: () async {
          polls++;
          // The queue's next snapshot: the upload finished.
          model.transferTasks = [
            pasteTask(0, state: 'Complete', remote: '/data/current/one.txt'),
          ];
        },
        paste: (id, generation, paths) async => pasted.add(List.of(paths)),
      ),
    );
    await tester.pumpAndSettle();
    expect(polls, 1);
    expect(pasted, [
      ['/data/current/one.txt'],
    ]);
    expect(quietNoticeNotifier.value?.message, '文件已上传并填入路径，未执行');
    expect(quietNoticeNotifier.value?.level, AppNoticeLevel.success);
    await tester.pumpWidget(const SizedBox());
    await drainAsync(tester, model.shutdown());
    model.dispose();
  });

  testWidgets('no files on the clipboard is a quiet fallback, not a paste', (
    tester,
  ) async {
    final source = session('Files', 1, 4);
    final model = PasteModel([source])..selected = source;
    final context = await pumpHost(tester);
    var handled = true;
    await drainAsync(
      tester,
      pasteClipboardFiles(
        context,
        model,
        source,
        uris: () async => const [],
        read: (uris, current) async {
          throw StateError('must not collect anything without file URIs');
        },
      ).then((value) => handled = value),
    );
    await tester.pumpAndSettle();
    expect(handled, false);
    expect(model.submissions, isEmpty);
    expect(model.imageUploads, isEmpty);
    expect(model.beginImagePaste(source.id), true);
    model.endImagePaste(source.id);
    await tester.pumpWidget(const SizedBox());
    await drainAsync(tester, model.shutdown());
    model.dispose();
  });

  testWidgets(
    'an injected probe failure stays observable for the collector chain',
    (tester) async {
      final source = session('Files', 1, 4);
      final model = PasteModel([source])..selected = source;
      final context = await pumpHost(tester);
      // The production probe swallows an unreadable system clipboard (text
      // paste must keep working); an injected collector keeps its errors.
      expect(
        await pumpOutcome(
          tester,
          pasteClipboardFiles(
            context,
            model,
            source,
            uris: () async => throw StateError('clipboard unavailable'),
            read: (uris, current) async {
              throw StateError('must not collect after a failed probe');
            },
          ),
        ),
        isA<StateError>().having(
          (error) => error.message,
          'message',
          'clipboard unavailable',
        ),
      );
      await tester.pumpAndSettle();
      expect(model.submissions, isEmpty);
      expect(model.imageUploads, isEmpty);
      await tester.pumpWidget(const SizedBox());
      await drainAsync(tester, model.shutdown());
      model.dispose();
    },
  );

  testWidgets(
    'switching the terminal mid-upload finishes the tasks but types nothing',
    (tester) async {
      final original = session('Original', 1, 4)..path = '/data',
          other = session('Other', 2, 7);
      final model = PasteModel([original, other])..selected = original;
      model.outcome = [pasteTask(0, state: 'Running')];
      final context = await pumpHost(tester);
      final pasted = <List<String>>[];
      final copied = <String>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copied.add((call.arguments as Map)['text'] as String);
          }
          return null;
        },
      );
      try {
        await drainAsync(
          tester,
          pasteClipboardFiles(
            context,
            model,
            original,
            uris: () async => [Uri.file(twoUris[0])],
            read: (uris, current) async => [
              ClipboardFileEntry(
                local: File(uris[0].toFilePath()),
                name: 'one.txt',
              ),
            ],
            wait: () async {
              // Focus leaves while the upload runs; the upload itself is
              // pinned to the original session and finishes.
              model.selected = other;
              model.transferTasks = [
                pasteTask(0, state: 'Complete', remote: '/data/one.txt'),
              ];
            },
            paste: (id, generation, paths) async => pasted.add(List.of(paths)),
          ),
        );
        await tester.pumpAndSettle();
        expect(pasted, isEmpty);
        expect(model.submissions.single.$1, same(original));
        expect(find.textContaining('未输入路径'), findsOneWidget);
        await tester.tap(find.text('复制文件路径'));
        await tester.pumpAndSettle();
        expect(copied, ['/data/one.txt']);
      } finally {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
        await tester.pumpWidget(const SizedBox());
        await drainAsync(tester, model.shutdown());
        model.dispose();
      }
    },
  );

  testWidgets(
    'cancelled, failed and paused uploads type nothing; a vanished session stops the wait',
    (tester) async {
      final source = session('Files', 1, 4)..path = '/data/current';
      final model = PasteModel([source])..selected = source;
      model.outcome = [
        pasteTask(0, state: 'Cancelled', remote: '/data/current/one.txt'),
        pasteTask(1, state: 'Cancelled', remote: '/data/current/two.txt'),
      ];
      // The quiet notice stream is process-wide: start from silence.
      quietNoticeNotifier.value = null;
      final context = await pumpHost(tester);
      final pasted = <List<String>>[];
      await drainAsync(
        tester,
        pasteClipboardFiles(
          context,
          model,
          source,
          uris: () async => [for (final p in twoUris) Uri.file(p)],
          read: (uris, current) async => [
            for (final uri in uris)
              ClipboardFileEntry(
                local: File(uri.toFilePath()),
                name: uri.pathSegments.last,
              ),
          ],
          wait: () async {
            throw StateError('cancelled tasks need no poll');
          },
          paste: (id, generation, paths) async => pasted.add(List.of(paths)),
        ),
      );
      await tester.pumpAndSettle();
      expect(pasted, isEmpty);
      // Cancelling was the user's own doing: no failure notice.
      expect(find.textContaining('文件上传未成功'), findsNothing);
      expect(quietNoticeNotifier.value, isNull);
      // A failed upload points at the queue instead.
      model
        ..outcome = [
          pasteTask(
            0,
            state: 'Failed',
            remote: '/data/current/one.txt',
            failed: 1,
          ),
        ]
        ..transferTasks = [];
      await drainAsync(
        tester,
        pasteClipboardFiles(
          context,
          model,
          source,
          uris: () async => [Uri.file(twoUris[0])],
          read: (uris, current) async => [
            ClipboardFileEntry(
              local: File(uris[0].toFilePath()),
              name: 'one.txt',
            ),
          ],
          paste: (id, generation, paths) async => pasted.add(List.of(paths)),
        ),
      );
      await tester.pumpAndSettle();
      expect(pasted, isEmpty);
      expect(find.textContaining('文件上传未成功'), findsOneWidget);
      // The session disconnects while the upload runs: the wait ends, nothing
      // is typed and no notice claims a failure (the earlier notice is
      // cleared first so it cannot be mistaken for one).
      ScaffoldMessenger.of(context).clearSnackBars();
      await tester.pumpAndSettle();
      expect(find.textContaining('文件上传未成功'), findsNothing);
      model
        ..outcome = [pasteTask(0, state: 'Running')]
        ..transferTasks = [];
      var polls = 0;
      await drainAsync(
        tester,
        pasteClipboardFiles(
          context,
          model,
          source,
          uris: () async => [Uri.file(twoUris[0])],
          read: (uris, current) async => [
            ClipboardFileEntry(
              local: File(uris[0].toFilePath()),
              name: 'one.txt',
            ),
          ],
          wait: () async {
            polls++;
            source.controller.phase = 'Disconnected';
          },
          paste: (id, generation, paths) async => pasted.add(List.of(paths)),
        ),
      );
      await tester.pumpAndSettle();
      expect(polls, 1);
      expect(pasted, isEmpty);
      expect(find.textContaining('文件上传未成功'), findsNothing);
      expect(model.beginImagePaste(source.id), true);
      model.endImagePaste(source.id);
      await tester.pumpWidget(const SizedBox());
      await drainAsync(tester, model.shutdown());
      model.dispose();
    },
  );

  testWidgets(
    'terminal paste tasks sit in the five categories like any task, never under 图片上传, and carry their marker',
    (tester) async {
      final source = session('Files', 1, 4);
      final model = PasteQueueModel([source])
        ..selected = source
        ..allTasks = true;
      final tasks = [
        pasteTask(0),
        pasteTask(1, state: 'Paused'),
        pasteTask(2, state: 'Failed', failed: 1),
        pasteTask(3, state: 'Complete'),
        pasteTask(4, state: 'Cancelled'),
      ];
      expect(terminalPaste(tasks.first), isTrue);
      expect(terminalPaste(task(9)), isFalse);
      expect(transferGroup(tasks[0]), QueueGroup.active);
      expect(transferGroup(tasks[1]), QueueGroup.paused);
      expect(transferGroup(tasks[2]), QueueGroup.failed);
      expect(transferGroup(tasks[3]), QueueGroup.completed);
      expect(transferGroup(tasks[4]), QueueGroup.cancelled);
      model.transferTasks = tasks;
      await pumpQueue(tester, model);
      await tester.pumpAndSettle();
      // Grouped by state with the ordinary headers; no image section at all.
      expect(find.text('▾ 进行中 · 1'), findsOneWidget);
      expect(find.text('▾ 已完成 · 1'), findsOneWidget);
      expect(find.text('▸ 已暂停 · 1'), findsOneWidget);
      expect(find.text('▸ 失败 · 1'), findsOneWidget);
      expect(find.text('▸ 已取消 · 1'), findsOneWidget);
      expect(find.textContaining('图片上传'), findsNothing);
      // The marker rides on every visible row; expanding the rest shows all.
      const marker = '终端粘贴 · 剪贴板文件上传到会话当前的SFTP目录';
      expect(find.byTooltip(marker), findsNWidgets(2));
      for (final group in ['paused', 'failed', 'cancelled']) {
        await tester.tap(menuGroup(group));
        await tester.pumpAndSettle();
      }
      expect(find.byTooltip(marker), findsNWidgets(5));
      // The details name the source and where the files went.
      await tester.tap(
        find.descendant(of: row(3), matching: find.byTooltip('展开任务详情')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('来源：终端粘贴'), findsOneWidget);
      expect(find.textContaining('item-3.txt'), findsWidgets);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
    },
  );

  testWidgets('the terminal paste menu follows the state: 进行中 → 取消 only', (
    tester,
  ) async {
    final source = session('Files', 1, 4);
    final model = PasteQueueModel([source])
      ..selected = source
      ..allTasks = true;
    model.transferTasks = [pasteTask(0, acknowledged: 0)];
    await pumpQueue(tester, model);
    await tester.pumpAndSettle();
    // No pause tool or menu entry: the paste waits for the upload.
    expect(find.byTooltip('暂停任务'), findsNothing);
    expect(find.byTooltip('取消上传'), findsOneWidget);
    await rightClick(tester, 0);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('暂停'), findsNothing);
    expect(find.text('选择连接继续此任务…'), findsNothing);
    expect(find.text('定位文件'), findsNothing);
    // Nothing moved yet: the cancel goes straight through cancelTasks.
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('取消并删除'), findsNothing);
    expect(model.actions, ['task-0:cancel']);
    // Bytes already uploaded: the second confirmation names the deletion,
    // exactly like any upload's cancel.
    model.transferTasks = [pasteTask(1, createdFiles: 1)];
    model.changed();
    await tester.pumpAndSettle();
    await rightClick(tester, 1);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('取消 1 个任务并删除已传输的文件？'), findsOneWidget);
    expect(find.textContaining('本任务已创建 1 个文件'), findsOneWidget);
    await tester.tap(find.text('取消并删除'));
    await tester.pumpAndSettle();
    expect(model.actions, ['task-0:cancel', 'task-1:cancel']);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets('失败 → 重试/移除记录; 已取消 → 移除记录/重新开始; 已暂停 → 继续/取消', (tester) async {
    final source = session('Files', 1, 4);
    final model = PasteQueueModel([source])
      ..selected = source
      ..allTasks = true;
    model.transferTasks = [
      pasteTask(2, state: 'Failed', failed: 1),
      pasteTask(4, state: 'Cancelled'),
      pasteTask(1, state: 'Paused'),
    ];
    await pumpQueue(tester, model);
    await tester.pumpAndSettle();
    await tester.tap(menuGroup('failed'));
    await tester.pumpAndSettle();
    // The failed row offers retry and record removal, not a plain cancel.
    expect(
      find.descendant(of: row(2), matching: find.byTooltip('取消上传')),
      findsNothing,
    );
    expect(
      find.descendant(of: row(2), matching: find.byTooltip('重试')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row(2), matching: find.byTooltip('移除记录')),
      findsOneWidget,
    );
    await rightClick(tester, 2);
    expect(find.text('重试'), findsOneWidget);
    expect(find.text('移除记录'), findsOneWidget);
    expect(find.text('取消并清理'), findsNothing);
    expect(find.text('暂停'), findsNothing);
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(model.actions, ['task-2:retry']);
    // Removing a failed record cancels it first (its checkpoint and created
    // files go with the cancel, after the confirmation), then drops it.
    await rightClick(tester, 2);
    await tester.tap(find.text('移除记录'));
    await tester.pumpAndSettle();
    expect(find.text('取消 1 个任务并删除已传输的文件？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(model.actions, ['task-2:retry']);
    await rightClick(tester, 2);
    await tester.tap(find.text('移除记录'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消并删除'));
    await tester.pumpAndSettle();
    expect(model.actions, ['task-2:retry', 'task-2:cancel', 'task-2:remove']);
    // A failed task that moved nothing needs no confirmation.
    model.transferTasks = [
      pasteTask(5, state: 'Failed', failed: 1, acknowledged: 0),
    ];
    model.changed();
    await tester.pumpAndSettle();
    await rightClick(tester, 5);
    await tester.tap(find.text('移除记录'));
    await tester.pumpAndSettle();
    expect(find.text('取消并删除'), findsNothing);
    expect(model.actions.last, 'task-5:remove');
    // 已取消 keeps the ordinary record/restart pair.
    model.transferTasks = [pasteTask(4, state: 'Cancelled')];
    model.changed();
    await tester.pumpAndSettle();
    await tester.tap(menuGroup('cancelled'));
    await tester.pumpAndSettle();
    await rightClick(tester, 4);
    expect(find.text('移除记录'), findsOneWidget);
    expect(find.text('重新开始'), findsOneWidget);
    await tester.tap(find.text('重新开始'));
    await tester.pumpAndSettle();
    expect(model.actions.last, 'task-4:restart');
    // 已暂停 (after a disconnect): continue or cancel, no cross-session pick.
    model.transferTasks = [pasteTask(1, state: 'Paused')];
    model.changed();
    await tester.pumpAndSettle();
    await tester.tap(menuGroup('paused'));
    await tester.pumpAndSettle();
    await rightClick(tester, 1);
    expect(find.text('继续'), findsOneWidget);
    expect(find.text('取消'), findsOneWidget);
    expect(find.text('选择连接继续此任务…'), findsNothing);
    expect(find.text('暂停'), findsNothing);
    await tester.tap(find.text('继续'));
    await tester.pumpAndSettle();
    expect(model.actions.last, 'task-1:continue');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets('已完成 → 定位文件 / 删除已上传文件 (确认后经原会话删除并移除记录) / 移除记录', (tester) async {
    final source = session('Files', 1, 4);
    final model = PasteQueueModel([source])
      ..selected = source
      ..allTasks = true;
    model.transferTasks = [
      pasteTask(3, state: 'Complete', remote: '/data/current/one.txt'),
      // A skipped item means a same-named file was left alone: locate yes,
      // delete no.
      pasteTask(6, state: 'CompleteWithSkips', skipped: 1),
    ];
    await pumpQueue(tester, model);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: row(3), matching: find.byTooltip('定位文件')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row(3), matching: find.byTooltip('删除已上传文件')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row(6), matching: find.byTooltip('删除已上传文件')),
      findsNothing,
    );
    // 打开文件 is a download's action: an upload has none.
    expect(find.text('打开文件'), findsNothing);
    await rightClick(tester, 3);
    expect(find.text('定位文件'), findsOneWidget);
    expect(find.text('删除已上传文件'), findsOneWidget);
    expect(find.text('移除记录'), findsOneWidget);
    expect(find.text('打开所在位置'), findsNothing);
    await tester.tap(find.text('定位文件'));
    await tester.pumpAndSettle();
    expect(model.locates, ['Files:/data/current/one.txt']);
    expect(model.deletes, isEmpty);
    // Declining the confirmation deletes nothing.
    await rightClick(tester, 3);
    await tester.tap(find.text('删除已上传文件'));
    await tester.pumpAndSettle();
    expect(find.text('删除已上传的“item-3.txt”？'), findsOneWidget);
    expect(find.textContaining('/data/current/one.txt'), findsWidgets);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(model.deletes, isEmpty);
    expect(model.actions, isEmpty);
    // Accepting: the task's own session deletes the destination through the
    // SFTP panel's path, then the record goes.
    await rightClick(tester, 3);
    await tester.tap(find.text('删除已上传文件'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('删除并移除记录'));
    await tester.pumpAndSettle();
    expect(model.deletes, hasLength(1));
    expect(model.deletes.single.$1, 'Files');
    expect(model.deletes.single.$2, ['/data/current/one.txt']);
    expect(model.actions, ['task-3:remove']);
    expect(quietNoticeNotifier.value?.message, '已删除 1 个已上传文件并移除记录');
    expect(quietNoticeNotifier.value?.level, AppNoticeLevel.success);
    // A completed-with-skips task locates but offers no deletion.
    await rightClick(tester, 6);
    expect(find.text('定位文件'), findsOneWidget);
    expect(find.text('删除已上传文件'), findsNothing);
    expect(find.text('移除记录'), findsOneWidget);
    await tester.tapAt(const Offset(760, 760));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets(
    '图片上传完成 → 定位文件 goes through the task session\'s SFTP panel; the local copy is a separate tool',
    (tester) async {
      final source = session('Files', 1, 4),
          other = session('Other', 2, 7, host: 'host-other');
      final model = PasteQueueModel([source, other])
        ..selected = source
        ..allTasks = true;
      final task = ImageUploadTask('Files', 'Files', hostId: 'host-fixture')
        ..path = '/tmp/private/clipboard.png'
        ..localPath = '/nonexistent/hspterm-clipboard-image-x/clipboard.png'
        ..ended = true;
      model.imageUploads.add(task);
      model.imageUploadRevision.value++;
      await pumpQueue(tester, model);
      await tester.pumpAndSettle();
      // "定位文件" is the SFTP locate of the uploaded remote file; the kept
      // local copy has its own reveal tool.
      expect(find.byTooltip('定位文件'), findsOneWidget);
      expect(find.byTooltip('打开本地位置'), findsOneWidget);
      await tester.tap(find.byTooltip('定位文件'));
      await tester.pumpAndSettle();
      expect(model.locates, ['Files:/tmp/private/clipboard.png']);
      // The original tab is gone: the same saved host's other connected tab
      // locates it; a tab of another host is never used.
      model.locates.clear();
      final twin = session('Twin', 3, 1, host: 'host-fixture');
      final reconnected = PasteQueueModel([twin, other])
        ..selected = other
        ..allTasks = true;
      reconnected.imageUploads.add(task);
      reconnected.imageUploadRevision.value++;
      await pumpQueue(tester, reconnected);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('定位文件'));
      await tester.pumpAndSettle();
      expect(reconnected.locates, ['Twin:/tmp/private/clipboard.png']);
      // No connected tab of that host: nothing is located, nothing connects.
      reconnected.locates.clear();
      final offline = PasteQueueModel([other])
        ..selected = other
        ..allTasks = true;
      offline.imageUploads.add(task);
      offline.imageUploadRevision.value++;
      await pumpQueue(tester, offline);
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('定位文件'));
      await tester.pumpAndSettle();
      expect(offline.locates, isEmpty);
      // The error notice names the reason; nothing was located or connected.
      expect(find.textContaining('请先手动连接原主机，再定位已上传的图片'), findsOneWidget);
      // A task still uploading has nothing to locate.
      final running = ImageUploadTask(
        source.id,
        'Files',
        hostId: 'host-fixture',
      )..path = '/tmp/private/partial.png';
      final active = PasteQueueModel([source])
        ..selected = source
        ..allTasks = true;
      active.imageUploads.add(running);
      active.imageUploadRevision.value++;
      await pumpQueue(tester, active);
      // The running tile animates its progress bar; a settle would never end.
      await tester.pump();
      expect(find.byTooltip('定位文件'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
      reconnected.dispose();
      offline.dispose();
      active.dispose();
    },
  );

  testWidgets(
    '删除已上传文件 works on a selection; a refused destination keeps its record',
    (tester) async {
      final source = session('Files', 1, 4);
      final model = PasteQueueModel([source])
        ..selected = source
        ..allTasks = true;
      model
        ..refused = {'/data/current/two.txt'}
        ..transferTasks = [
          pasteTask(3, state: 'Complete', remote: '/data/current/one.txt'),
          pasteTask(4, state: 'Complete', remote: '/data/current/two.txt'),
        ];
      await pumpQueue(tester, model);
      await tester.pumpAndSettle();
      // Both selected (Ctrl+click), then the menu acts on the selection.
      await tester.tap(row(3));
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tap(row(4));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await rightClick(tester, 4);
      expect(find.text('删除已上传文件（2 个）'), findsOneWidget);
      expect(find.text('移除记录（2 个）'), findsOneWidget);
      await tester.tap(find.text('删除已上传文件（2 个）'));
      await tester.pumpAndSettle();
      expect(find.text('删除 2 个任务已上传的文件？'), findsOneWidget);
      expect(find.textContaining('/data/current/one.txt'), findsWidgets);
      expect(find.textContaining('/data/current/two.txt'), findsWidgets);
      await tester.tap(find.text('删除并移除记录'));
      await tester.pumpAndSettle();
      // One batched delete per session (selection order: newest first); only
      // the record whose file went drops.
      expect(model.deletes, hasLength(1));
      expect(model.deletes.single.$1, 'Files');
      expect(model.deletes.single.$2.toSet(), {
        '/data/current/one.txt',
        '/data/current/two.txt',
      });
      expect(model.actions, ['task-3:remove']);
      expect(
        find.textContaining('删除了 1 个已上传文件，1 项未能删除（记录已保留）'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
    },
  );

  testWidgets(
    'right-click paste routes files before text and falls back cleanly',
    (tester) async {
      final backend = FakeBackend();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      c.generation = 1;
      var files = 0;
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TerminalView(
                controller: c,
                onPasteFiles: () async {
                  files++;
                  return files == 1;
                },
                onPasteImage: () async {
                  throw StateError('the image fallback stays behind files');
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byType(TerminalView));
        await tester.pump();
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async => call.method == 'Clipboard.getData'
              ? {'text': 'plain text paste'}
              : null,
        );
        // First paste: files handled it, the text never pastes.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(files, 1);
        expect(backend.pastes, isEmpty);
        // Second paste: the file handler reports no files, so the ordinary
        // text paste continues unchanged.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(files, 2);
        expect(backend.pastes, [('plain text paste', false)]);
      } finally {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );
}
