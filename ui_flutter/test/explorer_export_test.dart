import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/explorer_export.dart';
import 'package:hspterm/run_log.dart';
import 'package:hspterm/workbench/explorer_export.dart';

/// Records engine calls; streams are plain in-memory byte ranges.
class FakeBackend implements ExplorerExportBackend {
  final begins = <({String path, String name, bool folder})>[];
  final inventories = <String, List<ExplorerExportEntry>>{};
  final inventoryCalls = <String>[];
  final delivered = <String>[];
  final opened = <(String, int)>[];
  final reads = <(String, int, int)>[];
  final closed = <String>[];
  final finished = <(String, String, String?)>[];
  final cancelled = <String>[];
  final data = <String, Uint8List>{};
  int next = 0;
  Object? readFailure;

  @override
  Future<String> begin({
    required int id,
    required int generation,
    required String path,
    required String name,
    required bool folder,
  }) async {
    expect(id, 7);
    expect(generation, 3);
    begins.add((path: path, name: name, folder: folder));
    return 'task-${begins.length}';
  }

  @override
  Future<List<ExplorerExportEntry>> inventory(String task) async {
    inventoryCalls.add(task);
    return inventories[task] ??= [];
  }

  @override
  Future<void> deliver(String task) async => delivered.add(task);

  @override
  Future<String> open(String task, int node) async {
    opened.add((task, node));
    return 'rust-${++next}';
  }

  @override
  Future<Uint8List> read(String stream, int offset, int length) async {
    if (readFailure case final failure?) throw failure;
    // The engine bounds a chunk by the descriptor size.
    final bytes = data[stream]!;
    length = length.clamp(0, bytes.length - offset);
    reads.add((stream, offset, length));
    return Uint8List.sublistView(bytes, offset, offset + length);
  }

  @override
  Future<void> close(String stream) async => closed.add(stream);

  @override
  Future<void> finish(
    String task, {
    required String outcome,
    String? error,
  }) async {
    finished.add((task, outcome, error));
  }

  @override
  Future<void> cancel(String task) async => cancelled.add(task);
}

ExplorerExportEntry entry(
  int node,
  String name, {
  bool directory = false,
  int bytes = 0,
}) => ExplorerExportEntry(
  node: node,
  name: name,
  directory: directory,
  bytes: bytes,
);

void main() {
  test('Windows export names preserve Unicode and quoting, reject traversal, aliases and devices', () {
    for (final name in [
      '中文😀.bin',
      "a'b.txt",
      'report (1).json',
      'COM10.log',
    ]) {
      validateExplorerExportName(name);
    }
    for (final name in [
      '',
      '.',
      '..',
      '../file',
      'a\\file',
      'a:b',
      'file.',
      'file ',
      'nul.txt',
      'CON .txt',
      'LPT¹',
      'COM1',
      'CONIN\$',
      'CONOUT\$.log',
      'conın\$',
      'a\nfile',
      'x\x00',
      String.fromCharCode(0xd800),
      List.filled(128, '😀').join(),
    ]) {
      expect(
        () => validateExplorerExportName(name),
        throwsStateError,
        reason: name,
      );
    }
  });

  group('ExplorerExportDelivery', () {
    late FakeBackend backend;
    late List<ExplorerVirtualFile> offered;
    late ExplorerDragSource offeredSource;
    late Completer<ExplorerDragReport> report;
    late ExplorerExportDelivery delivery;
    setUp(() {
      backend = FakeBackend();
      offered = [];
      report = Completer<ExplorerDragReport>();
      delivery = ExplorerExportDelivery(
        backend,
        startDrag: ({required files, required source}) async {
          offered = files;
          offeredSource = source;
          return ExplorerDragSession(report.future);
        },
      );
    });

    Future<void> prepared() async {
      await delivery.add(
        id: 7,
        generation: 3,
        path: '/srv/dir',
        name: '目录',
        folder: true,
      );
      await delivery.add(
        id: 7,
        generation: 3,
        path: '/srv/a.bin',
        name: 'a.bin',
        folder: false,
      );
      backend.inventories['task-1'] = [
        entry(0, '目录', directory: true),
        entry(1, '目录\\空', directory: true),
        entry(2, '目录\\b.bin', bytes: 70000),
      ];
      backend.inventories['task-2'] = [entry(0, 'a.bin', bytes: 5)];
      backend.data['rust-1'] = Uint8List.fromList(
        List.generate(70000, (i) => i % 251),
      );
      backend.data['rust-2'] = Uint8List.fromList([1, 2, 3, 4, 5]);
      await delivery.prepare();
    }

    test(
      'one task per root, one flat descriptor inventory for the shell',
      () async {
        await prepared();
        expect(backend.begins.map((b) => b.name), ['目录', 'a.bin']);
        expect(
          offered.isEmpty,
          true,
          reason: 'nothing crosses to the shell before the drag starts',
        );
        final session = await delivery.start();
        expect(backend.delivered, ['task-1', 'task-2']);
        expect(offered.map((f) => (f.name, f.bytes, f.directory)), [
          ('目录', 0, true),
          ('目录\\空', 0, true),
          ('目录\\b.bin', 70000, false),
          ('a.bin', 5, false),
        ]);
        expect(identical(offeredSource, delivery), true);
        expect(session.finished, isA<Future<ExplorerDragReport>>());
        expect(delivery.start, throwsStateError, reason: 'one gesture only');
      },
    );

    test('shell reads map to engine streams in bounded chunks and close on release', () async {
      await prepared();
      await delivery.start();
      await offeredSource.open(2, 11);
      await offeredSource.open(3, 12);
      expect(backend.opened, [('task-1', 2), ('task-2', 0)]);
      // One IStream per shell request: the same descriptor opened again.
      await offeredSource.open(3, 13);
      expect(backend.opened.last, ('task-2', 0));

      final first = await offeredSource.read(11, 0, 1024 * 1024);
      expect(first.length, explorerExportChunk);
      expect(backend.reads.last, ('rust-1', 0, explorerExportChunk));
      final tail = await offeredSource.read(11, explorerExportChunk, 65536);
      expect(tail.length, 70000 - explorerExportChunk);
      expect(backend.reads.last, ('rust-1', explorerExportChunk, 4464));
      final whole = await offeredSource.read(12, 0, 65536);
      expect(whole, [1, 2, 3, 4, 5]);
      expect(backend.reads.last, ('rust-2', 0, 5));

      offeredSource.released(11, 2);
      offeredSource.released(11, 2);
      await Future<void>.delayed(Duration.zero);
      expect(backend.closed, ['rust-1']);
      // A released stream cannot be read again.
      await expectLater(offeredSource.read(11, 0, 1), throwsStateError);
      expect(() => offeredSource.read(12, 0, 0), throwsA(isA<StateError>()));
    });

    test('directories provide no stream and unknown indices fail', () async {
      await prepared();
      await delivery.start();
      await expectLater(offeredSource.open(0, 1), throwsStateError);
      await expectLater(offeredSource.open(99, 1), throwsStateError);
      expect(backend.opened, isEmpty);
    });

    test(
      'the end report records complete, cancelled or failed for every task',
      () async {
        await prepared();
        await delivery.start();
        await offeredSource.open(2, 1);
        await delivery.end(
          const ExplorerDragReport(
            dropped: true,
            effect: 1,
            errors: 0,
            delivered: [0, 0, 70000, 5],
          ),
        );
        expect(backend.finished.map((f) => (f.$1, f.$2, f.$3)), [
          ('task-1', 'complete', null),
          ('task-2', 'complete', null),
        ]);
        expect(backend.closed, [
          'rust-1',
        ], reason: 'live streams retire at the end');
        await expectLater(offeredSource.read(1, 0, 1), throwsStateError);
        await expectLater(offeredSource.open(2, 2), throwsStateError);
      },
    );

    test(
      'a failed shell read records a failed task, not a silent end',
      () async {
        await prepared();
        await delivery.start();
        backend.readFailure = StateError('controlled read failure');
        await offeredSource.open(2, 1);
        await expectLater(offeredSource.read(1, 0, 16), throwsStateError);
        await delivery.end(
          const ExplorerDragReport(
            dropped: true,
            effect: 1,
            errors: 1,
            delivered: [0, 0, 0, 0],
          ),
        );
        expect(backend.finished.map((f) => (f.$1, f.$2)), [
          ('task-1', 'failed'),
          ('task-2', 'failed'),
        ]);
        expect(backend.finished.first.$3, contains('1 次读取失败'));
        expect(
          backend.finished.every((f) => f.$3 == backend.finished.first.$3),
          true,
        );
      },
    );

    test('a drag nobody dropped ends every task cancelled', () async {
      await prepared();
      await delivery.start();
      await delivery.end(
        const ExplorerDragReport(
          dropped: false,
          effect: 0,
          errors: 0,
          delivered: [0, 0, 0, 0],
        ),
      );
      expect(backend.finished.map((f) => f.$2), ['cancelled', 'cancelled']);
      expect(backend.cancelled, isEmpty);
    });

    test(
      'the gesture reply is never the end: only the delivery report classifies',
      () async {
        await prepared();
        // Dropping (effect COPY) without any pull is what the old build
        // recorded as "cancelled, 0 B" right at mouse-up. The report now says
        // the shell never pulled; the outcome still lets the engine decide
        // from bytes (it will say Cancelled / "未请求数据流").
        final dropped = ExplorerExportDelivery(
          backend,
          startDrag: ({required files, required source}) async {
            offeredSource = source;
            return ExplorerDragSession(report.future);
          },
        );
        await dropped.add(
          id: 7,
          generation: 3,
          path: '/srv/a.bin',
          name: 'a.bin',
          folder: false,
        );
        // The fake engine numbers tasks by registration: this is the third.
        backend.inventories['task-3'] = [entry(0, 'a.bin', bytes: 5)];
        await dropped.prepare();
        final session = await dropped.start();
        // Reads after the gesture returned are served: the delivery is open.
        await offeredSource.open(0, 21);
        expect((await offeredSource.read(21, 0, 5)).length, 5);
        await dropped.end(
          const ExplorerDragReport(
            dropped: true,
            effect: 1,
            errors: 0,
            delivered: [5],
            end: ExplorerDragEnd.noPullTimeout,
            streams: 1,
            readCalls: 1,
          ),
        );
        expect(backend.finished.last.$2, 'complete');
        expect(session.finished, isA<Future<ExplorerDragReport>>());
        // A queue cancel is cancelled whatever the effect said.
        await delivery.start();
        await delivery.end(
          const ExplorerDragReport(
            dropped: true,
            effect: 1,
            errors: 0,
            delivered: [0, 0, 0, 0],
            end: ExplorerDragEnd.cancelled,
          ),
        );
        expect(backend.finished.last.$2, 'cancelled');
        // Explorer's own abort (EndOperation with a failing HRESULT) is still
        // classified by the effect; the engine's byte accounting says how
        // much arrived.
        final aborted = ExplorerExportDelivery(
          backend,
          startDrag: ({required files, required source}) async =>
              ExplorerDragSession(report.future),
        );
        await aborted.add(
          id: 7,
          generation: 3,
          path: '/srv/a.bin',
          name: 'a.bin',
          folder: false,
        );
        backend.inventories['task-4'] = [entry(0, 'a.bin', bytes: 5)];
        await aborted.prepare();
        await aborted.start();
        await aborted.end(
          const ExplorerDragReport(
            dropped: true,
            effect: 1,
            errors: 0,
            delivered: [0],
            end: ExplorerDragEnd.explorerDone,
            asyncMode: true,
            endHr: -2147467260, // E_ABORT
          ),
        );
        expect(backend.finished.last.$2, 'complete');
      },
    );

    test(
      'cancelling before the drag cancels every task and the native gesture',
      () async {
        await prepared();
        await delivery.cancel();
        expect(backend.cancelled, ['task-1', 'task-2']);
        expect(backend.finished, isEmpty);
        await delivery.abandon();
        expect(backend.cancelled, hasLength(4));
      },
    );

    test(
      'changed inventory, duplicate names and directory bytes refuse the drag',
      () async {
        // The selection said folder but the engine now reports a file.
        backend.inventories['task-1'] = [entry(0, '目录', bytes: 1)];
        await delivery.add(
          id: 7,
          generation: 3,
          path: '/srv/dir',
          name: '目录',
          folder: true,
        );
        await expectLater(delivery.prepare(), throwsStateError);
        expect(backend.delivered, isEmpty);
        // A directory descriptor never carries bytes.
        backend.inventories['task-1'] = [
          entry(0, '目录', directory: true, bytes: 1),
        ];
        final typed = ExplorerExportDelivery(
          backend,
          startDrag: ({required files, required source}) =>
              throw StateError('never started'),
        );
        await typed.add(
          id: 7,
          generation: 3,
          path: '/srv/dir',
          name: '目录',
          folder: true,
        );
        await expectLater(typed.prepare(), throwsStateError);
        // Two roots cannot publish the same Windows name.
        backend.inventories['task-1'] = [entry(0, '目录', directory: true)];
        backend.inventories['task-2'] = [entry(0, '目录', directory: true)];
        final twins = ExplorerExportDelivery(
          backend,
          startDrag: ({required files, required source}) =>
              throw StateError('never started'),
        );
        await twins.add(
          id: 7,
          generation: 3,
          path: '/srv/a',
          name: '目录',
          folder: true,
        );
        await twins.add(
          id: 7,
          generation: 3,
          path: '/srv/b',
          name: '目录',
          folder: true,
        );
        await expectLater(twins.prepare(), throwsStateError);
        expect(twins.files, isEmpty);
        expect(backend.reads, isEmpty);
      },
    );

    test('prepare rejects type changes and oversized selections', () async {
      backend.inventories['task-1'] = [entry(0, '目录')];
      await delivery.add(
        id: 7,
        generation: 3,
        path: '/srv/dir',
        name: '目录',
        folder: true,
      );
      await expectLater(delivery.prepare(), throwsStateError);
      final wide = ExplorerExportDelivery(
        backend,
        startDrag: ({required files, required source}) =>
            throw StateError('never started'),
      );
      await wide.add(
        id: 7,
        generation: 3,
        path: '/srv/many',
        name: 'many',
        folder: true,
      );
      backend.inventories['task-2'] = [
        for (var i = 0; i <= explorerExportMaxEntries; i++)
          entry(i, 'f$i', bytes: 1),
      ];
      await expectLater(wide.prepare(), throwsStateError);
      expect(() => wide.start(), throwsStateError);
    });
  });

  group('fast hand-off (plain files with a known size)', () {
    late FakeBackend backend;
    late List<ExplorerVirtualFile> offered;
    late ExplorerDragSource offeredSource;
    late Completer<ExplorerDragReport> report;
    late List<String> log;
    late ExplorerExportDelivery delivery;

    /// One plain file, known size: the gesture must be able to start before
    /// the engine answered anything beyond `begin`.
    Future<void> prepared({int bytes = 5, bool inventoryReady = true}) async {
      backend = FakeBackend();
      offered = [];
      report = Completer();
      log = [];
      delivery = ExplorerExportDelivery(
        backend,
        startDrag: ({required files, required source}) async {
          offered = files;
          offeredSource = source;
          log.add('startDrag');
          return ExplorerDragSession(report.future);
        },
      );
      backend.data['rust-1'] = Uint8List.fromList([1, 2, 3, 4, 5]);
      await delivery.add(
        id: 7,
        generation: 3,
        path: '/srv/a.bin',
        name: 'a.bin',
        folder: false,
        bytes: 5,
      );
      // The scan is still running on the engine: nobody has told it to wait.
      if (inventoryReady) {
        backend.inventories['task-1'] = [entry(0, 'a.bin', bytes: bytes)];
      }
      await delivery.prepare();
    }

    test('the gesture starts without the remote scan; inventory, delivery and open happen on the first pull', () async {
      await prepared();
      expect(delivery.lazy, true);
      expect(
        backend.inventoryCalls,
        isEmpty,
        reason: 'prepare did not ask the engine',
      );
      expect(
        backend.delivered,
        isEmpty,
        reason: 'no delivery phase before the pull',
      );
      expect(offered, isEmpty);
      final session = await delivery.start();
      expect(log, ['startDrag'], reason: 'DoDragDrop could run right away');
      expect(offered.map((f) => (f.name, f.bytes, f.directory)), [
        ('a.bin', 5, false),
      ]);
      expect(backend.delivered, isEmpty);
      // Explorer's copy thread pulls only now: one bounded native Read.
      await offeredSource.open(0, 31);
      expect(backend.inventoryCalls, ['task-1']);
      expect(backend.delivered, ['task-1']);
      expect(backend.opened, [
        ('task-1', 0),
      ], reason: 'the plan node comes from the engine');
      expect((await offeredSource.read(31, 0, 5)).length, 5);
      report.complete(
        const ExplorerDragReport(
          dropped: true,
          effect: 1,
          errors: 0,
          delivered: [5],
          end: ExplorerDragEnd.explorerDone,
          streams: 1,
          readCalls: 1,
        ),
      );
      await session.finished;
      await delivery.end(
        const ExplorerDragReport(
          dropped: true,
          effect: 1,
          errors: 0,
          delivered: [5],
          end: ExplorerDragEnd.explorerDone,
        ),
      );
      expect(backend.finished.map((f) => f.$2), ['complete']);
      expect(backend.delivered, ['task-1'], reason: 'delivered once');
    });

    test('a concurrent second pull of the same file shares the resolution and opens its own stream', () async {
      await prepared();
      await delivery.start();
      final results = await Future.wait([
        offeredSource.open(0, 1),
        offeredSource.open(0, 2),
      ]);
      expect(results, [null, null]);
      expect(backend.opened, [('task-1', 0), ('task-1', 0)]);
      expect(backend.delivered, ['task-1']);
    });

    test('a file that changed since the listing is refused at the pull, never served truncated', () async {
      await prepared(bytes: 9);
      await delivery.start();
      await expectLater(offeredSource.open(0, 1), throwsStateError);
      expect(backend.opened, isEmpty);
      expect(
        backend.delivered,
        isEmpty,
        reason: 'the delivery phase never began',
      );
      await delivery.end(
        const ExplorerDragReport(
          dropped: true,
          effect: 1,
          errors: 1,
          delivered: [0],
          end: ExplorerDragEnd.explorerDone,
        ),
      );
      expect(backend.finished.single.$2, 'failed');
    });

    test('a type change at the pull is refused', () async {
      await prepared();
      backend.inventories['task-1'] = [entry(0, 'a.bin', directory: true)];
      await delivery.start();
      await expectLater(offeredSource.open(0, 1), throwsStateError);
      expect(backend.opened, isEmpty);
    });

    test('dropped but never pulled: the task is registered before finishing so the engine records it unread', () async {
      await prepared();
      await delivery.start();
      await delivery.end(
        const ExplorerDragReport(
          dropped: true,
          effect: 1,
          errors: 0,
          delivered: [0],
          end: ExplorerDragEnd.noPullTimeout,
        ),
      );
      expect(backend.delivered, [
        'task-1',
      ], reason: 'the engine saw a delivery phase');
      expect(
        backend.finished.single.$2,
        'complete',
        reason: 'the engine downgrades it to Cancelled/未请求数据流 from bytes',
      );
      expect(backend.cancelled, isEmpty);
    });

    test('a gesture the user cancelled never registers the delivery', () async {
      await prepared();
      await delivery.start();
      await delivery.end(
        const ExplorerDragReport(
          dropped: false,
          effect: 0,
          errors: 0,
          delivered: [0],
          end: ExplorerDragEnd.notYet,
        ),
      );
      expect(backend.delivered, isEmpty);
      expect(backend.finished.single.$2, 'cancelled');
    });

    test('an unknown size or a folder keeps the scanned hand-off', () async {
      await prepared();
      final unknown = ExplorerExportDelivery(
        backend,
        startDrag: ({required files, required source}) async =>
            ExplorerDragSession(report.future),
      );
      await unknown.add(
        id: 7,
        generation: 3,
        path: '/srv/b.bin',
        name: 'b.bin',
        folder: false,
      );
      backend.inventories['task-2'] = [entry(0, 'b.bin', bytes: 7)];
      final scanned = unknown.prepare();
      expect(unknown.lazy, false);
      await scanned;
      expect(unknown.files.single.bytes, 7);
      expect(backend.delivered, isEmpty);
      await unknown.start();
      expect(backend.delivered, [
        'task-2',
      ], reason: 'scanned trees deliver before the gesture');
    });

    test('the end stage names what the shell did and what the app did', () {
      ExplorerDragReport end(
        ExplorerDragEnd kind, {
        bool dropped = true,
        int errors = 0,
      }) => ExplorerDragReport(
        dropped: dropped,
        effect: 1,
        errors: errors,
        delivered: const [],
        end: kind,
      );
      expect(
        ExplorerExportDelivery.endStage(end(ExplorerDragEnd.explorerDone)),
        (stage: 'end_explorer_done', failed: false),
      );
      expect(
        ExplorerExportDelivery.endStage(end(ExplorerDragEnd.explorerReleased)),
        (stage: 'end_released', failed: false),
      );
      expect(
        ExplorerExportDelivery.endStage(end(ExplorerDragEnd.explorerAborted)),
        (stage: 'end_aborted', failed: true),
      );
      expect(
        ExplorerExportDelivery.endStage(end(ExplorerDragEnd.noPullTimeout)),
        (stage: 'end_no_pull', failed: true),
      );
      expect(
        ExplorerExportDelivery.endStage(end(ExplorerDragEnd.idleTimeout)),
        (stage: 'end_idle', failed: true),
      );
      expect(
        ExplorerExportDelivery.endStage(
          end(ExplorerDragEnd.cancelled, dropped: false),
        ),
        (stage: 'end_not_dropped', failed: false),
      );
      expect(ExplorerExportDelivery.endStage(end(ExplorerDragEnd.cancelled)), (
        stage: 'end_cancelled',
        failed: false,
      ));
      expect(
        ExplorerExportDelivery.endStage(
          end(ExplorerDragEnd.explorerDone, errors: 2),
        ),
        (stage: 'end_read_failed', failed: true),
      );
      expect(
        ExplorerDragEnd.parse('ExplorerAborted'),
        ExplorerDragEnd.explorerAborted,
      );
      expect(ExplorerDragEnd.parse('ExplorerAborted').timedOut, false);
    });
  });

  group('ExplorerDragHost', () {
    const channel = ExplorerDragHost.channel;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late List<MethodCall> sent;
    late ExplorerDragSource source;
    late Completer<Map<Object?, Object?>?> reply;
    var failStart = false;
    Future<Object?> native(MethodCall call) async {
      final response = Completer<Object?>();
      await messenger.handlePlatformMessage(
        channel.name,
        const StandardMethodCodec().encodeMethodCall(call),
        (data) {
          try {
            response.complete(
              data == null
                  ? null
                  : const StandardMethodCodec().decodeEnvelope(data),
            );
          } catch (error, stack) {
            response.completeError(error, stack);
          }
        },
      );
      return response.future;
    }

    setUp(() {
      sent = [];
      reply = Completer();
      // Dart stages are not mirrored to the runner here: the mock would
      // record them as channel calls and the tests count exact call lists.
      ExplorerDragHost.mirrorToRunner = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        sent.add(call);
        if (call.method != 'startDrag') return null;
        // A native DoDragDrop failure reaches Dart as a PlatformException.
        if (failStart) throw PlatformException(code: 'drag_failed');
        return reply.future;
      });
    });
    tearDown(() async {
      // Release whatever drag a test left so the static host is idle again.
      try {
        await native(
          const MethodCall('finished', {
            'dropped': false,
            'effect': 0,
            'errors': 0,
            'delivered': [],
          }),
        );
      } catch (_) {}
      messenger.setMockMethodCallHandler(channel, null);
      ExplorerDragHost.mirrorToRunner = false;
    });

    test(
      'shell requests reach the source and replies carry the bytes',
      () async {
        source = _Source();
        final start = ExplorerDragHost.start(
          files: const [ExplorerVirtualFile(name: 'a.bin', bytes: 3)],
          source: source,
        );
        await Future<void>.delayed(Duration.zero);
        expect(sent.single.method, 'startDrag');
        expect(sent.single.arguments, {
          'files': [
            {'name': 'a.bin', 'bytes': 3, 'directory': false},
          ],
        });
        await expectLater(
          ExplorerDragHost.start(files: const [], source: source),
          throwsStateError,
          reason: 'one native drag at a time',
        );
        expect(
          await native(
            const MethodCall('openStream', {'index': 0, 'stream': 4}),
          ),
          null,
        );
        expect((source as _Source).opened, [(0, 4)]);
        expect(
          await native(
            const MethodCall('readStream', {
              'stream': 4,
              'offset': 1,
              'length': 2,
            }),
          ),
          [2, 3],
        );
        expect((source as _Source).reads, [(4, 1, 2)]);
        await native(
          const MethodCall('closeStream', {'stream': 4, 'index': 0}),
        );
        expect((source as _Source).releasedStreams, [(4, 0)]);
        reply.complete({'dropped': true, 'copied': true});
        final session = await start;
        await native(
          const MethodCall('finished', {
            'dropped': true,
            'effect': 1,
            'errors': 0,
            'delivered': [3],
          }),
        );
        final report = await session.finished;
        expect(report.dropped, true);
        expect(report.copied, true);
        expect(report.delivered, [3]);
        // The drag is over: a new one may start.
        final next = Completer<Map<Object?, Object?>>();
        final again = ExplorerDragHost.start(
          files: const [
            ExplorerVirtualFile(name: 'b', bytes: 0, directory: true),
          ],
          source: source,
        );
        await Future<void>.delayed(Duration.zero);
        next.complete({'dropped': false, 'copied': false});
        await again;
      },
    );

    test(
      'source failures become platform errors so the native read fails',
      () async {
        source = _Source(fail: true);
        final start = ExplorerDragHost.start(
          files: const [ExplorerVirtualFile(name: 'a', bytes: 1)],
          source: source,
        );
        await Future<void>.delayed(Duration.zero);
        await expectLater(
          native(const MethodCall('openStream', {'index': 0, 'stream': 1})),
          throwsA(
            isA<PlatformException>().having(
              (e) => e.code,
              'code',
              'open_failed',
            ),
          ),
        );
        await expectLater(
          native(
            const MethodCall('readStream', {
              'stream': 1,
              'offset': 0,
              'length': 1,
            }),
          ),
          throwsA(
            isA<PlatformException>().having(
              (e) => e.code,
              'code',
              'read_failed',
            ),
          ),
        );
        await expectLater(
          native(
            const MethodCall('readStream', {
              'stream': 1,
              'offset': 0,
              'length': 0,
            }),
          ),
          throwsA(
            isA<PlatformException>().having(
              (e) => e.code,
              'code',
              'bad_request',
            ),
          ),
        );
        reply.complete({'dropped': false, 'copied': false});
        await start;
      },
    );

    test(
      'a native drag that cannot start releases the host for the next one',
      () async {
        source = _Source();
        failStart = true;
        final failed = ExplorerDragHost.start(
          files: const [ExplorerVirtualFile(name: 'a', bytes: 1)],
          source: source,
        );
        await expectLater(failed, throwsA(isA<PlatformException>()));
        failStart = false;
        // The mock answers synchronously inside start(), so arm it first.
        reply = Completer()..complete({'dropped': false, 'copied': false});
        final ok = ExplorerDragHost.start(
          files: const [ExplorerVirtualFile(name: 'a', bytes: 1)],
          source: source,
        );
        await ok;
        // Only the shell's release ends a drag; until then reads are served.
        expect(
          await native(
            const MethodCall('readStream', {
              'stream': 1,
              'offset': 1,
              'length': 2,
            }),
          ),
          [2, 3],
        );
        await native(
          const MethodCall('finished', {
            'dropped': false,
            'effect': 0,
            'errors': 0,
            'delivered': [],
          }),
        );
        // The shell released it: the host is free for the next drag.
        reply = Completer()..complete({'dropped': false, 'copied': false});
        final third = ExplorerDragHost.start(
          files: const [ExplorerVirtualFile(name: 'c', bytes: 0)],
          source: source,
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          await native(
            const MethodCall('openStream', {'index': 0, 'stream': 9}),
          ),
          null,
        );
        await third;
      },
    );

    test('the drop reply ends only the gesture; Explorer pulls afterwards and'
        ' `finished` is the only end', () async {
      source = _Source();
      final start = ExplorerDragHost.start(
        files: const [ExplorerVirtualFile(name: 'a', bytes: 3)],
        source: source,
      );
      await Future<void>.delayed(Duration.zero);
      // Mouse-up: DoDragDrop returned DRAGDROP_S_DROP/COPY.
      reply.complete({'dropped': true, 'copied': true});
      final session = await start;
      var ended = false;
      unawaited(session.finished.then((_) => ended = true));
      // Explorer's copy thread asks for the stream only now.
      expect(
        await native(const MethodCall('openStream', {'index': 0, 'stream': 7})),
        null,
      );
      expect(
        await native(
          const MethodCall('readStream', {
            'stream': 7,
            'offset': 0,
            'length': 2,
          }),
        ),
        [1, 2],
      );
      await Future<void>.delayed(Duration.zero);
      expect(ended, false, reason: 'a drop effect alone never finalizes');
      // ... and the shell's own word ends it with the timings attached.
      await native(
        const MethodCall('finished', {
          'dropped': true,
          'effect': 1,
          'errors': 0,
          'delivered': [3],
          'end': 'ExplorerDone',
          'allDelivered': true,
          'asyncMode': true,
          'endHr': 0,
          'endEffects': 1,
          'streams': 1,
          'readCalls': 2,
          'gestureMs': 1200,
          'firstAcceptMs': 1300,
          'firstReadMs': 1400,
          'totalMs': 9000,
        }),
      );
      final report = await session.finished;
      expect(report.end, ExplorerDragEnd.explorerDone);
      expect(report.allDelivered, true);
      expect(report.asyncMode, true);
      expect(report.streams, 1);
      expect(report.firstAcceptMs, 1300, reason: 'hover → "copy" delay');
      expect(report.firstReadMs, 1400, reason: 'drop → first pull');
      expect(report.totalMs, 9000);
      expect(report.timedOut, false);
      expect(ExplorerDragEnd.parse('NoPullTimeout').timedOut, true);
      expect(ExplorerDragEnd.parse('something-else'), ExplorerDragEnd.notYet);
    });

    test(
      'the gesture reply is traced: duration, dropped and copy effect',
      () async {
        final traces = <ExplorerDragTrace>[];
        ExplorerDragHost.onTrace = traces.add;
        addTearDown(
          () =>
              ExplorerDragHost.onTrace = (trace) =>
                  ExplorerDragHost.logTraceToRunLog(AppRunLog.instance, trace),
        );
        source = _Source();
        final start = ExplorerDragHost.start(
          files: const [ExplorerVirtualFile(name: 'a', bytes: 3)],
          source: source,
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          traces.where((t) => t.stage == 'gesture_returned'),
          isEmpty,
          reason: 'nothing before DoDragDrop returned',
        );
        reply.complete({'dropped': true, 'copied': true});
        await start;
        final returned = traces.singleWhere(
          (t) => t.stage == 'gesture_returned',
        );
        expect(returned.count, 1);
        expect(returned.bytes, 1, reason: 'dropped');
        expect(returned.effect, 1, reason: 'copied');
        expect(returned.failed, false);
        // The shell lets go; a start that fails before the gesture is a traced
        // failure.
        await native(
          const MethodCall('finished', {
            'dropped': true,
            'effect': 1,
            'errors': 0,
            'delivered': [3],
          }),
        );
        failStart = true;
        await expectLater(
          ExplorerDragHost.start(
            files: const [ExplorerVirtualFile(name: 'a', bytes: 3)],
            source: source,
          ),
          throwsA(isA<PlatformException>()),
        );
        expect(traces.last.stage, 'gesture_failed');
        expect(traces.last.failed, true);
        final log = AppRunLog();
        for (final trace in traces) {
          ExplorerDragHost.logTraceToRunLog(log, trace);
        }
        expect(
          log.export(''),
          contains(
            'ui.transferEnqueued kind=explorer_export result=gesture_returned',
          ),
        );
        expect(
          log.export(''),
          contains(
            'ui.transferStateFailed kind=explorer_export result=gesture_failed',
          ),
        );
      },
    );

    test(
      'Dart stages are mirrored to the runner as a `trace` call when enabled',
      () async {
        ExplorerDragHost.mirrorToRunner = true;
        ExplorerDragHost.trace(
          const ExplorerDragTrace(stage: 'handoff', count: 3, bytes: 1),
        );
        await Future<void>.delayed(Duration.zero);
        final mirrored = sent.where((call) => call.method == 'trace');
        expect(mirrored, hasLength(1));
        expect(mirrored.single.arguments, {
          'stage': 'handoff',
          'index': -1,
          'stream': 0,
          'hr': 0,
          'ms': 0,
          'durationMs': 0,
          'bytes': 1,
          'count': 3,
          'effect': 0,
        });
      },
    );

    test('native diagnostics reach the trace sink as numbers and the run log as'
        ' one allowlisted line each', () async {
      final traces = <ExplorerDragTrace>[];
      ExplorerDragHost.onTrace = traces.add;
      addTearDown(
        () =>
            ExplorerDragHost.onTrace = (trace) =>
                ExplorerDragHost.logTraceToRunLog(AppRunLog.instance, trace),
      );
      source = _Source();
      final start = ExplorerDragHost.start(
        files: const [ExplorerVirtualFile(name: 'a', bytes: 3)],
        source: source,
      );
      await Future<void>.delayed(Duration.zero);
      await native(
        const MethodCall('diagnostic', {
          'stage': 'stream_opened',
          'index': 0,
          'stream': 4,
          'hr': 0,
          'ms': 1530,
          'durationMs': 410,
          'bytes': 0,
          'count': 0,
          'effect': 0,
        }),
      );
      await native(
        const MethodCall('diagnostic', {
          'stage': 'read_failed',
          'index': 0,
          'stream': 4,
          'hr': -2147467259, // E_FAIL as int32
          'ms': 2000,
          'durationMs': 5,
          'bytes': 65536,
          'count': 1,
        }),
      );
      expect(traces.map((t) => t.stage), ['stream_opened', 'read_failed']);
      expect(traces.first.durationMs, 410);
      expect(traces.first.failed, false);
      expect(traces.last.failed, true);
      expect(ExplorerDragTrace.hex(traces.last.hr), '0x80004005');
      final log = AppRunLog();
      for (final trace in traces) {
        ExplorerDragHost.logTraceToRunLog(log, trace);
      }
      final text = log.export('');
      expect(
        text,
        contains(
          'ui.transferEnqueued kind=explorer_export result=stream_opened '
          'durationMs=410 bytes=0 count=0',
        ),
      );
      expect(
        text,
        contains(
          'ui.transferStateFailed kind=explorer_export result=read_failed '
          'durationMs=5 bytes=65536 count=0 errorCode=0x80004005',
        ),
      );
      reply.complete({'dropped': false, 'copied': false});
      await start;
    });
  });
}

class _Source implements ExplorerDragSource {
  _Source({this.fail = false});
  final bool fail;
  final opened = <(int, int)>[];
  final reads = <(int, int, int)>[];
  final releasedStreams = <(int, int)>[];
  @override
  Future<void> open(int index, int stream) async {
    if (fail) throw StateError('no source');
    opened.add((index, stream));
  }

  @override
  Future<Uint8List> read(int stream, int offset, int length) async {
    if (fail) throw StateError('no data');
    reads.add((stream, offset, length));
    return Uint8List.sublistView(
      Uint8List.fromList([1, 2, 3]),
      offset,
      offset + length,
    );
  }

  @override
  void released(int stream, int index) => releasedStreams.add((stream, index));
}
