//! Post-transfer directory refreshes are coalesced: a batch of uploads that
//! finish in a row (a dropped selection of files) asks the session's SFTP
//! transport for ONE listing after the burst, not one per task and not one
//! that the next completion immediately cancels. The 2026-12-28 Windows log
//! showed nine uploads finishing onto one transport producing a burst of
//! listings that superseded each other and then failed on the saturated
//! transport.
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/src/rust/shortcut_settings.dart';
import 'package:hspterm/src/rust/transfers.dart';
import 'package:hspterm/workbench/directory_reader.dart';
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/store.dart';

import 'support/fake_backend.dart';

class _Catalog extends Fake implements HostStore {
  @override
  Future<List<rust.HostConfig>> hosts() async => [
    rust.HostConfig(
      id: 'host-00000000000000000000000000000001',
      name: 'Refresh fixture',
      address: '127.0.0.1',
      port: 22,
      username: 'fixture',
      privateKey: true,
      groupId: 'group-default',
      favorite: false,
      note: '',
      credentialSet: true,
      timeoutSeconds: 30,
      keepaliveSeconds: 30,
      keepaliveFailures: 3,
      openSftp: false,
    ),
  ];
  @override
  Future<List<rust.HostGroupConfig>> groups() async => [
    rust.HostGroupConfig(id: 'group-default', name: '未分组'),
  ];
  @override
  Future<List<rust.HostConfig>> drafts() async => [];
}

TransferTaskView upload(int n, {required bool busy}) => TransferTaskView(
  id: 'task-$n',
  terminalId: 1,
  terminalGeneration: 3,
  sourceTerminalGeneration: null,
  sourceTerminalId: null,
  sourceHostId: null,
  sourceRemote: null,
  remoteOperation: null,
  remoteTransport: null,
  sourceDeletionsConfirmed: null,
  sourceDeletionsTotal: null,
  remoteMovePhase: null,
  hostId: 'host-00000000000000000000000000000001',
  name: 'item-$n.txt',
  local: '/local/item-$n.txt',
  remote: '/remote/item-$n.txt',
  upload: true,
  folder: false,
  state: busy ? 'Running' : 'Complete',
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
  origin: null,
  acknowledged: busy ? 100 : 1000,
  total: 1000,
  current: 'item-$n.txt',
  activeFiles: null,
  error: null,
);

/// The coalescing window of LiveWorkbenchModel, kept in step by the test.
const _window = Duration(milliseconds: 600);

void main() {
  testWidgets(
    'finished uploads share one listing per session inside the window',
    (tester) async {
      final backend = FakeBackend();
      var snapshot = [
        upload(0, busy: true),
        upload(1, busy: true),
        upload(2, busy: true),
      ];
      var opens = 0;
      final opened = <int>[];
      final model = LiveWorkbenchModel(
        store: _Catalog(),
        backendFactory: () => backend,
        transferLister: () async => snapshot,
        directoryReader: PagedDirectoryReader(
          open:
              ({
                required id,
                required generation,
                required request,
                required path,
              }) async {
                opens++;
                opened.add(request);
                return path;
              },
          page: ({
            required id,
            required generation,
            required request,
            required limit,
          }) async => const rust.RemoteDirectoryPage(files: [], done: true),
          close: ({
            required id,
            required generation,
            required request,
          }) async {},
        ),
        paletteLoader: () async => const PaletteShortcutView(
          vaultScope: 'fake-scope',
          revision: 'fake-revision',
          enabled: true,
          key: 'KeyP',
          modifiers: 5,
          applicationInTerminal: false,
        ),
      );
      await model.load();
      model.openHost(model.hosts.single);
      // FakeAsync: let the controller's start (create, watch, connect) settle.
      await tester.pump();
      await tester.pump();
      final session = model.focus! as LiveTerminalSession;
      expect(session.controller.id, 1);
      session.controller.phase = 'Connected';
      session.controller.generation = 3;
      session.sftpEnabled = true;
      session.path = '/remote';
      model.transferTasks = List.of(snapshot);

      // Three uploads finish in one snapshot while a fourth keeps running: the
      // cache invalidation is immediate, the listing waits for the window.
      snapshot = [
        upload(0, busy: false),
        upload(1, busy: false),
        upload(2, busy: false),
        upload(3, busy: true),
      ];
      await model.refreshTransfers();
      await tester.pump(const Duration(milliseconds: 300));
      expect(opens, 0, reason: 'the listing is not issued between completions');

      // A fourth upload finishes inside the window: it joins the same pending
      // listing instead of starting (and superseding) another one.
      snapshot = [
        upload(0, busy: false),
        upload(1, busy: false),
        upload(2, busy: false),
        upload(3, busy: false),
        upload(4, busy: true),
      ];
      await model.refreshTransfers();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump();
      expect(opens, 1, reason: 'one listing for the whole burst');
      expect(opened, hasLength(1));
      expect(session.path, '/remote');
      expect(session.directoryCache.files.containsKey('/remote'), isTrue);

      // A completion after the window is a new burst with its own listing.
      snapshot = [
        upload(0, busy: false),
        upload(1, busy: false),
        upload(2, busy: false),
        upload(3, busy: false),
        upload(4, busy: false),
      ];
      await model.refreshTransfers();
      await tester.pump(_window - const Duration(milliseconds: 100));
      expect(opens, 1);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump();
      expect(opens, 2);

      // Nothing busy remains, so the queue poll timer is not rearmed; shutdown
      // cancels the deferred last-directory flush of the listing above.
      expect(model.transferTasks.every((t) => !t.busy), isTrue);
      await model.shutdown();
      model.dispose();
      await tester.pump();
    },
  );

  testWidgets('a session that reconnected inside the window is not listed', (
    tester,
  ) async {
    final backend = FakeBackend();
    var snapshot = [upload(0, busy: true)];
    var opens = 0;
    final model = LiveWorkbenchModel(
      store: _Catalog(),
      backendFactory: () => backend,
      transferLister: () async => snapshot,
      directoryReader: PagedDirectoryReader(
        open:
            ({
              required id,
              required generation,
              required request,
              required path,
            }) async {
              opens++;
              return path;
            },
        page: ({
          required id,
          required generation,
          required request,
          required limit,
        }) async => const rust.RemoteDirectoryPage(files: [], done: true),
        close: ({required id, required generation, required request}) async {},
      ),
      paletteLoader: () async => const PaletteShortcutView(
        vaultScope: 'fake-scope',
        revision: 'fake-revision',
        enabled: true,
        key: 'KeyP',
        modifiers: 5,
        applicationInTerminal: false,
      ),
    );
    await model.load();
    model.openHost(model.hosts.single);
    // FakeAsync: let the controller's start (create, watch, connect) settle.
    await tester.pump();
    await tester.pump();
    final session = model.focus! as LiveTerminalSession;
    expect(session.controller.id, 1);
    session.controller.phase = 'Connected';
    session.controller.generation = 3;
    session.sftpEnabled = true;
    model.transferTasks = List.of(snapshot);
    snapshot = [upload(0, busy: false)];
    await model.refreshTransfers();
    // The transport changes under the pending listing: its cache was reset
    // by the reconnect, and the stale request must not touch the new one.
    session.controller.generation = 4;
    await tester.pump(_window);
    await tester.pump();
    expect(opens, 0);
    await model.shutdown();
    model.dispose();
    await tester.pump();
  });
}
