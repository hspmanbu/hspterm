import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/src/rust/diagnostics.dart';
import 'package:hspterm/terminal/backend.dart';
import 'package:hspterm/workbench/model.dart';

import 'native_bridge_test.dart' show waitFor;
import 'support/local_sshd.dart';

/// Runs `action` and returns the public error text; fails when it succeeds.
Future<String> refusal(Future<void> Function() action) async {
  try {
    await action();
  } catch (error) {
    return error.toString();
  }
  fail('the connection must be refused');
}

void main() {
  test('reinstalled target behind a trusted jump: the stored route pin blocks until an explicit changed-key confirmation replaces it; direct and forget match', () async {
    await initializeRust();
    final jump = await LocalSshd.start();
    final target = await LocalSshd.start();
    final model = LiveWorkbenchModel();
    final events = <rust.BridgeEvent>[];
    var answer = true;
    try {
      final path = '${target.directory.path}/changed.vault';
      await rust.unlockVault(path: path, password: 'synthetic-changed-master');
      await model.load();
      model.confirmHostKey = (_, event) async {
        events.add(event);
        return answer;
      };
      final savedJump = await model.persistHost(
        DemoHost(
          model.nextId(),
          'Jump fixture',
          '127.0.0.1',
          '未分组',
          port: jump.port,
          user: jump.username,
          auth: '私钥',
          openSftp: false,
        ),
        secret: jump.privateKey,
        passphrase: 'test-only-passphrase',
      );
      var host = DemoHost(
        model.nextId(),
        'Target through jump',
        '127.0.0.1',
        '未分组',
        port: target.port,
        user: target.username,
        auth: '私钥',
        openSftp: false,
      )..jumpHostId = savedJump.id;
      host = await model.persistHost(
        host,
        secret: target.privateKey,
        passphrase: 'test-only-passphrase',
      );
      final oldFingerprint = await target.fingerprint();
      // 1. First trust through the jump: the route gets its own record.
      await model.testSavedHost(host);
      expect(events.map((e) => e.kind).toList(), ['jumpHostKey', 'hostKey']);
      expect(events[1].previousFingerprint, isNull);
      expect(events[1].text, oldFingerprint);
      var records = await rust.hostTrustRecords(hostId: host.id);
      expect(records.direct, false);
      expect(records.routes, 1);
      events.clear();
      // 2. The target is reinstalled: same endpoint, new host key.
      expect(await target.rotateHostKey(), oldFingerprint);
      final newFingerprint = await target.fingerprint();
      // 3. The same route is now a changed key: the event carries BOTH
      //    fingerprints. Declining keeps the stored pin and blocks; the next
      //    attempt asks again instead of trusting the change.
      answer = false;
      expect(
        await refusal(() => model.testSavedHost(host)),
        contains('主机密钥已变化'),
      );
      expect(events.single.kind, 'hostKeyChanged');
      expect(events.single.previousFingerprint, oldFingerprint);
      expect(events.single.text, newFingerprint);
      expect(events.single.detail, contains('127.0.0.1:${target.port}'));
      events.clear();
      expect(
        await refusal(() => model.testSavedHost(host)),
        contains('主机密钥已变化'),
      );
      expect(events.single.kind, 'hostKeyChanged');
      expect(events.single.previousFingerprint, oldFingerprint);
      // 4. Explicit confirmation replaces the route record; the test passes
      //    and the next attempt connects without any prompt.
      answer = true;
      events.clear();
      await model.testSavedHost(host);
      expect(events.single.kind, 'hostKeyChanged');
      expect(events.single.previousFingerprint, oldFingerprint);
      events.clear();
      await model.testSavedHost(host);
      expect(events, isEmpty);
      // 5. A real login through the jump needs no further confirmation.
      await model.load();
      host = model.hosts.firstWhere((h) => h.id == host.id);
      model.openHost(host);
      final session = model.focus! as LiveTerminalSession;
      await waitFor(
        () => session.controller.connected || session.controller.error != null,
        'login after the changed key was confirmed',
      );
      expect(
        session.controller.connected,
        true,
        reason: session.controller.error,
      );
      expect(events, isEmpty);
      // 6. "Forget this host's trust" removes the route record only; the
      //    jump keeps its own pin, so the next login asks for the target as
      //    a first trust (no previous fingerprint).
      final removed = await model.forgetHostTrust(host);
      expect(removed.direct, false);
      expect(removed.routes, 1);
      records = await rust.hostTrustRecords(hostId: host.id);
      expect(records.direct, false);
      expect(records.routes, 0);
      await rust.disconnectTerminal(id: session.controller.id!);
      await waitFor(() => !session.controller.connected, 'disconnect');
      events.clear();
      await session.controller.reconnect();
      await waitFor(
        () => session.controller.connected || session.controller.error != null,
        'reconnect after forgetting the route trust',
      );
      expect(
        session.controller.connected,
        true,
        reason: session.controller.error,
      );
      expect(events.map((e) => e.kind).toList(), ['hostKey']);
      expect(events.single.previousFingerprint, isNull);
      expect(events.single.text, newFingerprint);
      // 7. A direct connection to the reinstalled target follows the same
      //    changed-key flow, and forgetting covers the direct record too.
      final direct = await model.persistHost(
        DemoHost(
          model.nextId(),
          'Direct target',
          '127.0.0.1',
          '未分组',
          port: target.port,
          user: target.username,
          auth: '私钥',
          openSftp: false,
        ),
        secret: target.privateKey,
        passphrase: 'test-only-passphrase',
      );
      events.clear();
      await model.testSavedHost(direct);
      expect(events.single.kind, 'hostKey');
      expect(await target.rotateHostKey(), newFingerprint);
      final newest = await target.fingerprint();
      events.clear();
      answer = false;
      expect(
        await refusal(() => model.testSavedHost(direct)),
        contains('主机密钥已变化'),
      );
      expect(events.single.kind, 'hostKeyChanged');
      expect(events.single.previousFingerprint, newFingerprint);
      expect(events.single.text, newest);
      answer = true;
      events.clear();
      await model.testSavedHost(direct);
      expect(events.single.kind, 'hostKeyChanged');
      final forgotten = await model.forgetHostTrust(direct);
      expect(forgotten.direct, true);
      expect(forgotten.routes, 1);
      events.clear();
      await model.testSavedHost(direct);
      expect(events.single.kind, 'hostKey');
      // 8. The audit trail distinguishes changed-key decisions from first
      //    trusts and records the forgotten trust.
      final snapshot = await rust.diagnosticSnapshot();
      final codes = snapshot.events.map((e) => e.code).toSet();
      expect(
        codes,
        containsAll([
          DiagnosticCode.hostKeyChangedRejected,
          DiagnosticCode.hostKeyChangedAccepted,
          DiagnosticCode.hostTrustForgotten,
        ]),
      );
    } finally {
      await model.shutdown();
      model.dispose();
      await target.close();
      await jump.close();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
