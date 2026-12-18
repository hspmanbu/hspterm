import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/src/rust/transfers/explorer.dart' show ExportDescriptor;
import 'package:hspterm/terminal/backend.dart';
import 'package:hspterm/terminal/controller.dart';

import 'native_bridge_test.dart' show waitFor;
import 'support/local_sshd.dart';
import 'transfer_bridge_test.dart' show waitTask;

/// Registers one drag task and waits for its descriptor enumeration.
Future<({String task, List<ExportDescriptor> inventory})> drag(
  TerminalController terminal,
  String path,
  String name, {
  bool folder = true,
}) async {
  final task = await rust.beginExplorerExport(
    id: terminal.id!,
    generation: terminal.generation,
    path: path,
    name: name,
    folder: folder,
  );
  return (
    task: task,
    inventory: await rust.explorerExportInventory(task: task),
  );
}

Future<List<int>> drain(String stream, int size) async {
  final bytes = <int>[];
  var offset = 0;
  while (offset < size) {
    final chunk = await rust.readExplorerStream(
      stream: stream,
      offset: offset,
      length: 65536,
    );
    expect(chunk.length <= 65536, true);
    if (chunk.isEmpty) break;
    bytes.addAll(chunk);
    offset += chunk.length;
  }
  expect(
    await rust.readExplorerStream(stream: stream, offset: offset, length: 1),
    isEmpty,
    reason: 'EOF is an empty chunk, not an error',
  );
  return bytes;
}

void main() {
  test(
    'virtual drag-out enumerates only, then streams 64 KiB chunks on demand with no local copy',
    () async {
      await initializeRust();
      final server = await LocalSshd.start();
      final terminal = TerminalController(const NativeTerminalBackend());
      try {
        await rust.unlockVault(
          path: '${server.directory.path}/export.vault',
          password: 'test-only-export-master',
        );
        final host = await rust.saveProfile(
          profile: rust.Profile(
            id: '',
            name: 'Export fixture',
            address: '127.0.0.1',
            port: server.port,
            username: server.username,
            privateKey: true,
          ),
          secret: server.privateKey,
          passphrase: 'test-only-passphrase',
        );
        terminal.confirmHostKey = (_) async => true;
        await terminal.start();
        await terminal.connect(host.id);
        await waitFor(() => terminal.connected, 'export SSH');
        final source = await Directory('${server.directory.path}/source')
            .create();
        await Directory('${source.path}/空目录').create();
        final bytes = List.generate(130000, (i) => i % 251);
        await File('${source.path}/中文😀.bin').writeAsBytes(bytes);
        await File('${source.path}/empty').writeAsBytes([]);

        final root = await drag(terminal, source.path, '导出 根');
        final task = root.task, inventory = root.inventory;
        expect(inventory.first.name, '导出 根');
        expect(inventory.first.directory, true);
        expect(
          inventory.any((d) => d.name == '导出 根\\空目录' && d.directory),
          true,
        );
        final row = await waitTask(task, (t) => !t.busy);
        expect(row.remoteTransport, 'explorer_drag');
        expect(row.name, '导出 根');
        expect(row.state, 'Waiting');
        expect(row.folder, true);
        expect(row.local, isEmpty, reason: 'no local copy exists');
        expect(row.total, 130000);
        expect(row.files, 2);
        expect(row.directories, 2);
        // Enumeration downloaded nothing: no byte was acknowledged, and the
        // source tree is untouched.
        expect(row.acknowledged, 0);
        expect(
          (await rust.listTransferTasks()).where((t) => t.id == task),
          hasLength(1),
        );
        // The shell controls pacing; pausing is refused before and during.
        await expectLater(
          rust.stopTransfer(taskId: task, cancel: false),
          throwsA(anything),
        );
        expect(
          (await waitTask(task, (t) => t.state == 'Waiting')).state,
          'Waiting',
        );

        rust.beginExplorerDelivery(task: task);
        expect((await waitTask(task, (t) => t.busy)).state, 'Running');
        final file = inventory.singleWhere((d) => d.name.endsWith('中文😀.bin'));
        final stream = await rust.openExplorerStream(
          task: task,
          node: file.node,
        );
        expect(await drain(stream, bytes.length), bytes);
        expect(
          (await waitTask(task, (t) => t.acknowledged == 130000)).acknowledged,
          130000,
        );
        await expectLater(
          rust.readExplorerStream(stream: stream, offset: 0, length: 65537),
          throwsA(anything),
          reason: 'a chunk never exceeds the bounded read size',
        );
        // A second native stream for the same descriptor re-reads from zero
        // without double counting progress.
        final again = await rust.openExplorerStream(
          task: task,
          node: file.node,
        );
        expect(
          (await rust.readExplorerStream(
            stream: again,
            offset: 0,
            length: 10,
          )).length,
          10,
        );
        await rust.closeExplorerStream(stream: again);
        final empty = inventory.singleWhere((d) => d.name.endsWith('\\empty'));
        final emptyStream = await rust.openExplorerStream(
          task: task,
          node: empty.node,
        );
        expect(await drain(emptyStream, 0), isEmpty);
        await rust.closeExplorerStream(stream: stream);
        await rust.closeExplorerStream(stream: emptyStream);
        await rust.finishExplorerExport(
          task: task,
          outcome: 'complete',
          error: null,
        );
        final done = await waitTask(task, (t) => t.state == 'Complete');
        expect(done.error, isNull);
        expect(done.acknowledged, 130000);
        expect(done.completed, 2);
        expect(
          (await rust.listTransferTasks()).where((t) => t.id == task),
          hasLength(1),
          reason: 'the record stays until cleared',
        );
        await rust.clearEndedTransfers();
        expect(
          (await rust.listTransferTasks()).where((t) => t.id == task),
          isEmpty,
        );
      } finally {
        await terminal.shutdown();
        terminal.dispose();
        await server.close();
      }
    },
    skip: !Platform.isLinux,
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'an incomplete delivery is cancelled or failed, never silently complete',
    () async {
      await initializeRust();
      final server = await LocalSshd.start();
      final terminal = TerminalController(const NativeTerminalBackend());
      try {
        await rust.unlockVault(
          path: '${server.directory.path}/cancel.vault',
          password: 'test-only-export-master',
        );
        final host = await rust.saveProfile(
          profile: rust.Profile(
            id: '',
            name: 'Cancel fixture',
            address: '127.0.0.1',
            port: server.port,
            username: server.username,
            privateKey: true,
          ),
          secret: server.privateKey,
          passphrase: 'test-only-passphrase',
        );
        terminal.confirmHostKey = (_) async => true;
        await terminal.start();
        await terminal.connect(host.id);
        await waitFor(() => terminal.connected, 'export SSH');
        final source = await Directory('${server.directory.path}/source')
            .create();
        final bytes = List.generate(200000, (i) => i % 97);
        await File('${source.path}/big.bin').writeAsBytes(bytes);

        // "Complete" is derived from delivered bytes, not from the shell's word.
        final first = await drag(
          terminal,
          '${source.path}/big.bin',
          'big.bin',
          folder: false,
        );
        final complete = first.task;
        expect(first.inventory.single.name, 'big.bin');
        expect(first.inventory.single.bytes, 200000);
        rust.beginExplorerDelivery(task: complete);
        final stream = await rust.openExplorerStream(task: complete, node: 0);
        await rust.readExplorerStream(stream: stream, offset: 0, length: 100);
        await rust.finishExplorerExport(
          task: complete,
          outcome: 'complete',
          error: null,
        );
        final partial = await waitTask(complete, (t) => t.state != 'Running');
        expect(partial.state, 'Cancelled');
        expect(partial.error, contains('未取完全部数据'));
        await expectLater(
          rust.readExplorerStream(stream: stream, offset: 100, length: 1),
          throwsA(anything),
          reason: 'streams retire with the delivery',
        );

        // Explorer reporting read failures records Failed for every task.
        final failed = (await drag(
          terminal,
          '${source.path}/big.bin',
          'big.bin',
          folder: false,
        )).task;
        rust.beginExplorerDelivery(task: failed);
        await rust.finishExplorerExport(
          task: failed,
          outcome: 'failed',
          error: null,
        );
        final failedRow = await waitTask(failed, (t) => t.state == 'Failed');
        expect(failedRow.error, contains('资源管理器未能读取'));

        // An explicit cancel while the shell is pulling ends the task now.
        final cancelled = (await drag(
          terminal,
          '${source.path}/big.bin',
          'big.bin',
          folder: false,
        )).task;
        rust.beginExplorerDelivery(task: cancelled);
        final live = await rust.openExplorerStream(task: cancelled, node: 0);
        await rust.readExplorerStream(stream: live, offset: 0, length: 100);
        await rust.cancelExplorerExport(task: cancelled);
        final cancelledRow = await waitTask(
          cancelled,
          (t) => t.state == 'Cancelled' && !t.busy,
        );
        expect(cancelledRow.error, contains('已在队列结束交付'));
        await expectLater(
          rust.readExplorerStream(stream: live, offset: 100, length: 1),
          throwsA(anything),
        );
        await rust.finishExplorerExport(
          task: cancelled,
          outcome: 'complete',
          error: null,
        );
        expect(
          (await rust.listTransferTasks())
              .singleWhere((t) => t.id == cancelled)
              .state,
          'Cancelled',
          reason: 'a late shell release changes nothing',
        );

        // A drag that never reached the shell leaves no record.
        final never = (await drag(
          terminal,
          '${source.path}/big.bin',
          'big.bin',
          folder: false,
        )).task;
        await rust.cancelExplorerExport(task: never);
        expect(
          (await rust.listTransferTasks()).where((t) => t.id == never),
          isEmpty,
        );

        // The gesture ended with effect COPY but Explorer never asked for a
        // stream (the native side gave up after its bound): Cancelled, and
        // the message names "never pulled" rather than "unread".
        final unpulled = (await drag(
          terminal,
          '${source.path}/big.bin',
          'big.bin',
          folder: false,
        )).task;
        rust.beginExplorerDelivery(task: unpulled);
        await rust.finishExplorerExport(
          task: unpulled,
          outcome: 'complete',
          error: null,
        );
        final unpulledRow = await waitTask(
          unpulled,
          (t) => t.state != 'Running',
        );
        expect(unpulledRow.state, 'Cancelled');
        expect(unpulledRow.error, contains('未请求数据流'));

        // The gesture (drop effect) having returned does not close anything:
        // streams open and read afterwards, and only EOF makes it Complete.
        final late = (await drag(
          terminal,
          '${source.path}/big.bin',
          'big.bin',
          folder: false,
        )).task;
        rust.beginExplorerDelivery(task: late);
        final lateStream = await rust.openExplorerStream(task: late, node: 0);
        expect(
          (await rust.listTransferTasks())
              .singleWhere((t) => t.id == late)
              .state,
          'Running',
          reason: 'the delivery outlives the gesture until the shell is done',
        );
        expect(await drain(lateStream, 200000), bytes);
        await rust.closeExplorerStream(stream: lateStream);
        await rust.finishExplorerExport(
          task: late,
          outcome: 'complete',
          error: null,
        );
        final lateRow = await waitTask(late, (t) => t.state != 'Running');
        expect(lateRow.state, 'Complete');
        expect(lateRow.acknowledged, 200000);

        // A stream opened after the gesture but never read: Cancelled with
        // the "opened, not read" wording.
        final idle = (await drag(
          terminal,
          '${source.path}/big.bin',
          'big.bin',
          folder: false,
        )).task;
        rust.beginExplorerDelivery(task: idle);
        await rust.openExplorerStream(task: idle, node: 0);
        await rust.finishExplorerExport(
          task: idle,
          outcome: 'complete',
          error: null,
        );
        final idleRow = await waitTask(idle, (t) => t.state != 'Running');
        expect(idleRow.state, 'Cancelled');
        expect(idleRow.error, contains('打开数据流后未读取'));

        // The session going away fails the delivery instead of hanging reads.
        final disconnected = (await drag(
          terminal,
          '${source.path}/big.bin',
          'big.bin',
          folder: false,
        )).task;
        rust.beginExplorerDelivery(task: disconnected);
        final cut = await rust.openExplorerStream(task: disconnected, node: 0);
        await rust.readExplorerStream(stream: cut, offset: 0, length: 100);
        await terminal.shutdown();
        await expectLater(
          rust.readExplorerStream(stream: cut, offset: 100, length: 1),
          throwsA(anything),
        );
        final gone = await waitTask(disconnected, (t) => t.state == 'Failed');
        expect(gone.error, contains('断开'));
        expect(await File('${source.path}/big.bin').readAsBytes(), bytes);
      } finally {
        await terminal.shutdown();
        terminal.dispose();
        await server.close();
      }
    },
    skip: !Platform.isLinux,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
