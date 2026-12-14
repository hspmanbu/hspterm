import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/backend.dart';

/// Real FRB/core round trip of the forgotten-master-password path: plaintext
/// export while unlocked, reset (vault deleted, core closed), a new vault,
/// then the plaintext restore re-encrypted under the new master password.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(initializeRust);
  test(
    'plaintext export → reset → new vault → plaintext restore round trip',
    () async {
      final dir = await Directory.systemTemp.createTemp('hspterm-plain-');
      final path = '${dir.path}/config.vault',
          plain = '${dir.path}/plain.hspplain',
          key = '${dir.path}/identity';
      const master = 'synthetic-plain-master',
          next = 'synthetic-plain-new-master';
      try {
        final generated = await Process.run('ssh-keygen', [
          '-q',
          '-t',
          'ed25519',
          '-N',
          '',
          '-f',
          key,
        ]);
        expect(generated.exitCode, 0, reason: '${generated.stderr}');
        final privateKey = await File(key).readAsString();
        await rust.unlockVault(path: path, password: master);
        await rust.saveProfile(
          profile: rust.Profile(
            id: '',
            name: 'Password host',
            address: 'password.example.test',
            port: 22,
            username: 'fixture',
            privateKey: false,
          ),
          secret: 'synthetic-password-secret',
          passphrase: null,
        );
        await rust.saveProfile(
          profile: rust.Profile(
            id: '',
            name: 'Key host',
            address: 'key.example.test',
            port: 2222,
            username: 'fixture',
            privateKey: true,
          ),
          secret: privateKey,
          passphrase: null,
        );
        expect((await rust.listHosts()).length, 2);
        final summary = jsonDecode(
          await rust.configurationBackupSummary(),
        ) as Map<String, dynamic>;
        final scope = summary['vault_scope'] as String,
            revision = summary['revision'] as String;
        // The unlocked, unchanged configuration exports an unprotected file.
        await expectLater(
          rust.exportPlaintextBackup(
            vaultScope: scope,
            revision: 'synthetic-stale-revision',
            path: plain,
          ),
          throwsA(anything),
        );
        expect(await File(plain).exists(), false);
        await rust.exportPlaintextBackup(
          vaultScope: scope,
          revision: revision,
          path: plain,
        );
        final bytes = await File(plain).readAsBytes();
        expect(
          utf8.decode(bytes.sublist(0, 8), allowMalformed: true),
          'HSPPBK01',
        );
        // Plaintext by design: the address and the private key are readable.
        final text = utf8.decode(bytes, allowMalformed: true);
        expect(text, contains('key.example.test'));
        expect(text, contains('BEGIN OPENSSH PRIVATE KEY'));
        final counts = jsonDecode(
          await rust.plaintextBackupSummary(path: plain),
        ) as Map<String, dynamic>;
        expect(counts['hosts'], 2);
        expect(counts['private_keys'], 1);
        expect(counts['passwords'], 1);
        expect(counts['sync_settings'], false);
        expect(counts.toString(), isNot(contains('example.test')));
        // A corrupted copy fails loudly before any preview exists.
        final bad = '${dir.path}/bad.hspplain';
        final corrupted = List<int>.of(bytes)..[bytes.length - 1] ^= 0x80;
        await File(bad).writeAsBytes(corrupted);
        await expectLater(
          rust.plaintextBackupSummary(path: bad),
          throwsA(anything),
        );
        await expectLater(
          rust.preparePlaintextRestore(path: bad, mode: 'replace'),
          throwsA(anything),
        );
        // Reset: the open vault is closed and its file (plus a stale SQLite
        // sidecar) is removed; nothing is left to unlock.
        await File('$path-journal').writeAsString('synthetic stale journal');
        await rust.resetConfigurationVault(path: path);
        expect(await File(path).exists(), false);
        expect(await File('$path-journal').exists(), false);
        await expectLater(rust.listHosts(), throwsA(anything));
        await rust.createConfigurationVault(path: path, password: next);
        expect(await rust.listHosts(), isEmpty);
        // Restore everything from the plaintext file under the new master.
        final restore = jsonDecode(
          await rust.preparePlaintextRestore(path: plain, mode: 'replace'),
        ) as Map<String, dynamic>;
        final ticket = restore['ticket'] as String;
        final preview = restore['preview'] as Map<String, dynamic>;
        expect(preview['incoming_hosts'], 2);
        final useIncoming = (preview['items'] as List)
            .where(
              (i) =>
                  (i as Map<String, dynamic>)['incoming_present'] == true &&
                  i['default_incoming'] == true,
            )
            .map((i) => (i as Map<String, dynamic>)['id'] as String)
            .toList();
        await expectLater(
          rust.applyConfigurationRestore(
            ticket: ticket,
            useIncoming: useIncoming,
            password: 'synthetic-wrong-master',
          ),
          throwsA(anything),
        );
        final ack = jsonDecode(
          await rust.applyConfigurationRestore(
            ticket: ticket,
            useIncoming: useIncoming,
            password: next,
          ),
        ) as Map<String, dynamic>;
        expect(ack['committed'], true);
        expect(ack['changed_hosts'], 2);
        final hosts = await rust.listHosts();
        expect(hosts.map((h) => h.name).toSet(), {'Password host', 'Key host'});
        expect(hosts.every((h) => h.id.startsWith('host-')), true);
        expect(
          (await rust.listProfiles()).where((p) => p.privateKey).length,
          1,
        );
        // A retired ticket cannot be replayed.
        await expectLater(
          rust.applyConfigurationRestore(
            ticket: ticket,
            useIncoming: useIncoming,
            password: next,
          ),
          throwsA(anything),
        );
        // Only regular files are deleted: a directory at the path is refused.
        final directory = Directory('${dir.path}/not-a-vault')..createSync();
        await expectLater(
          rust.resetConfigurationVault(path: directory.path),
          throwsA(anything),
        );
        expect(directory.existsSync(), true);
        // The open vault survives a refused reset.
        expect((await rust.listHosts()).length, 2);
      } finally {
        // Leave no open vault behind for later bridge tests in this isolate.
        try {
          await rust.resetConfigurationVault(path: path);
        } catch (_) {}
        await Directory(dir.path).delete(recursive: true);
      }
    },
    skip: !Platform.isLinux,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
