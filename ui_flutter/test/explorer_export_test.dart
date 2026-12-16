import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/explorer_export.dart';
import 'package:hspterm/workbench/explorer_export.dart';

/// Records engine calls; streams are plain in-memory byte ranges.
class FakeBackend implements ExplorerExportBackend {
  final begins = <({String path, String name, bool folder})>[];
  final inventories = <String, List<ExplorerExportEntry>>{};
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
  Future<List<ExplorerExportEntry>> inventory(String task) async =>
      inventories[task] ??= [];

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
