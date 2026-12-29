import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/backend.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/workbench/model.dart';

import 'native_bridge_test.dart' show waitFor;
import 'support/local_sshd.dart';

// Real-sshd regression for the remove-tree stack order: children must be
// deleted before their parent's RMDIR, at every nesting depth. Run with
// HSPTERM_LIBRARY pointing at the freshly built bridge library (see
// references/verification.md); no account, server config or credentials
// outside this private root are read.
void main() {
  test(
    'recursive delete empties nested trees: children first, RMDIR last',
    () async {
      await initializeRust();
      final server = await LocalSshd.start();
      final c = TerminalController(const NativeTerminalBackend());
      try {
        await rust.unlockVault(
          path: '${server.directory.path}/metadata.vault',
          password: 'test-only-metadata-master',
        );
        final host = await rust.saveProfile(
          profile: rust.Profile(
            id: '',
            name: 'remove tree order fixture',
            address: '127.0.0.1',
            port: server.port,
            username: server.username,
            privateKey: true,
          ),
          secret: server.privateKey,
          passphrase: 'test-only-passphrase',
        );
        c.confirmHostKey = (_) async => true;
        await c.start();
        await c.connect(host.id);
        await waitFor(() => c.connected, 'remove tree SSH');
        final id = c.id!, generation = c.generation;
        final root = server.directory.path;
        // Three directory levels below the selected root: the deepest RMDIR
        // must still run before its ancestors', or every level above it
        // answers ENOTEMPTY and the selected folder survives "confirmed but
        // nothing happened".
        final tree = Directory('$root/tree/nested/deeper');
        await tree.create(recursive: true);
        await File('$root/tree/top.txt').writeAsString('top');
        await File('$root/tree/nested/mid.txt').writeAsString('mid');
        await File('$root/tree/nested/deeper/leaf.txt').writeAsString('leaf');

        await rust.sftpRemove(
          id: id,
          path: '$root/tree',
          recursive: true,
          expectedGeneration: generation,
        );

        expect(
          await Directory('$root/tree').exists(),
          false,
          reason: '整个 tree/ 子树（含 nested/deeper/leaf）必须被清空',
        );
      } finally {
        await c.shutdown();
        c.dispose();
        await server.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: !Platform.isLinux,
  );

  test(
    'batched mixed selection deletes files and Chinese-named subtrees fully',
    () async {
      await initializeRust();
      final server = await LocalSshd.start();
      final c = TerminalController(const NativeTerminalBackend());
      try {
        await rust.unlockVault(
          path: '${server.directory.path}/metadata.vault',
          password: 'test-only-metadata-master',
        );
        final host = await rust.saveProfile(
          profile: rust.Profile(
            id: '',
            name: 'remove batch mixed fixture',
            address: '127.0.0.1',
            port: server.port,
            username: server.username,
            privateKey: true,
          ),
          secret: server.privateKey,
          passphrase: 'test-only-passphrase',
        );
        c.confirmHostKey = (_) async => true;
        await c.start();
        await c.connect(host.id);
        await waitFor(() => c.connected, 'remove batch SSH');
        final id = c.id!, generation = c.generation;
        final root = server.directory.path;
        final loose = '$root/松散文件.txt';
        await File(loose).writeAsString('standalone');
        await Directory('$root/mixed/中文目录').create(recursive: true);
        await File('$root/mixed/说明.txt').writeAsString('说明内容');
        await File('$root/mixed/中文目录/文件.txt').writeAsString('中文内容');

        final outcome = await rust.sftpRemoveBatch(
          id: id,
          paths: [loose, '$root/mixed'],
          expectedGeneration: generation,
        );

        expect(outcome.failed, isEmpty, reason: '混合选择删除不应有失败项');
        // One server-side `rm -rf` over the batch: the outcome names the
        // selected roots (verified absent afterwards), not the flattened
        // tree the old per-entry walk reported, and says which engine ran.
        expect(
          outcome.method,
          'exec',
          reason: 'a shell-capable server deletes via rm -rf',
        );
        expect(
          outcome.succeeded,
          unorderedEquals([loose, '$root/mixed']),
          reason: '文件与含中文子文件的文件夹必须整树删除成功',
        );
        expect(await File(loose).exists(), false);
        expect(await Directory('$root/mixed').exists(), false);
        expect(
          await File('$root/mixed/中文目录/文件.txt').exists(),
          false,
          reason: 'the nested content went with the folder',
        );
      } finally {
        await c.shutdown();
        c.dispose();
        await server.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: !Platform.isLinux,
  );

  // Live model: the listings a deleted directory leaves behind. Browsing
  // /a/b and /a caches both; deleting /a from its parent must retire the
  // directory's own listing and every cached descendant with it, or a later
  // navigation back to /a or /a/b shows the deleted content as still present.
  test(
    'deleting a browsed directory retires its cached listing and every cached descendant',
    () async {
      await initializeRust();
      final server = await LocalSshd.start();
      final m = LiveWorkbenchModel();
      try {
        await rust.unlockVault(
          path: '${server.directory.path}/retire-cache.vault',
          password: 'test-only-retire-cache-master',
        );
        await rust.saveProfile(
          profile: rust.Profile(
            id: '',
            name: 'retire cache fixture',
            address: '127.0.0.1',
            port: server.port,
            username: server.username,
            privateKey: true,
          ),
          secret: server.privateKey,
          passphrase: 'test-only-passphrase',
        );
        await m.load();
        m.confirmHostKey = (_, _) async => true;
        m.openHost(m.hosts.single);
        final a = m.sessions[0] as LiveTerminalSession;
        await waitFor(() => a.controller.connected, 'retire cache SSH');
        final root = server.directory.path;
        await Directory('$root/a/b').create(recursive: true);
        await File('$root/a/b/leaf.txt').writeAsString('leaf');
        await File('$root/a/sibling.txt').writeAsString('sibling');

        // Into a/b, back to a, up to the parent: three listings cached.
        await m.loadDirectory(a, '$root/a/b');
        await m.loadDirectory(a, '$root/a');
        await m.loadDirectory(a, root);
        expect(
          a.directoryCache.files.keys,
          containsAll(['$root/a/b', '$root/a', root]),
        );
        expect(a.files.map((f) => f.name), contains('a'));
        final before = a.directoryPublishVersion;

        final outcome = await m.deleteRemotePaths(a, ['$root/a']);

        expect(outcome.failed, isEmpty);
        expect(outcome.succeeded, contains('$root/a'));
        expect(await Directory('$root/a').exists(), false);
        expect(a.path, root);
        final cached = a.directoryCache.files.keys.toList();
        expect(
          cached,
          isNot(contains('$root/a')),
          reason: "the deleted directory's own listing must leave the cache",
        );
        expect(
          cached.where((key) => key.startsWith('$root/a/')),
          isEmpty,
          reason: 'every cached descendant of it goes with it',
        );
        expect(cached, contains(root), reason: 'the parent listing stays');
        expect(
          a.directoryPublishVersion,
          greaterThan(before),
          reason: 'the parent is reloaded from the server, not the cache',
        );
        expect(
          a.files.map((f) => f.name),
          isNot(contains('a')),
          reason: 'the refreshed parent no longer lists the deleted entry',
        );
        // Back to the deleted path: nothing cached to show, so the server is
        // asked and refuses instead of the stale listing being served.
        await expectLater(
          m.loadDirectory(a, '$root/a'),
          throwsA(anything),
          reason: 'a deleted directory cannot be listed',
        );
        expect(a.directoryCache.files.keys, isNot(contains('$root/a')));
      } finally {
        await m.shutdown();
        m.dispose();
        await server.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
    skip: !Platform.isLinux,
  );
}
