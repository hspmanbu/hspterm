import 'support/terminal_cleanup.dart';

import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:hspterm/workbench/configuration_sync_reference_model.dart';
import 'package:hspterm/workbench/configuration_sync_references.dart';
import 'package:hspterm/workbench/configuration_sync.dart';
import 'package:hspterm/workbench/configuration_sync_panel.dart';

Map<String, dynamic> referenceOption() => {
  'id': 'host-${'a' * 32}',
  'label': '主机引用夹具',
  'local_available': true,
  'remote_available': true,
  'local_deleted': false,
  'remote_deleted': false,
  'winner': 'local',
  'local_group': 'group-default',
  'remote_group': 'group-default',
  'local_jump': null,
  'remote_jump': 'host-${'b' * 32}',
};

class _Gateway implements ConfigurationSyncGateway {
  final stream = StreamController<String>.broadcast(sync: true);
  int sequence = 0,
      reserves = 0,
      prepares = 0,
      confirms = 0,
      cancels = 0,
      closes = 0,
      commits = 0,
      updates = 0,
      intervalLoads = 0,
      intervalSaves = 0;
  String phase = 'idle', operation = '', review = 'review-1';
  int networkFailures = 0;
  int sourceChangedFailures = 0;
  int remoteChangedFailures = 0;
  int newerDatasetFailures = 0;
  int replaces = 0, replaceFailures = 0, replaceReviews = 0;
  Map<String, dynamic>? failureDetail;
  String? error;
  bool risky = false,
      eligible = true,
      retry = false,
      references = false,
      writeUnknown = false;
  int checkInterval = 0;
  final List<String> diverged = [], directions = [], savedIntervals = [];
  int referenceReads = 0, resolutions = 0;
  final referenceWrites = <List<Map<String, String>>>[];
  Completer<void>? prepareGate, reserveGate;
  String snapshot() => jsonEncode({
    'owner': 'owner-fixture',
    'vault_scope': 'scope-fixture',
    'sequence': sequence,
    'eligible': eligible,
    'operation': operation.isEmpty ? null : operation,
    'phase': phase,
    'error': phase == 'cancelled' ? 'cancelled' : error,
    // The native status keeps the structured reason with a failed state only.
    if (phase == 'failed' && failureDetail != null) 'detail': failureDetail,
    'commits': commits,
    'configuration_updates': updates,
    'remote_published': false,
    'write_unknown': writeUnknown,
    'review': {'review', 'references'}.contains(phase)
        ? {
            'token': review,
            'endpoint': 'https://fixture.invalid/object',
            'collection': '0123456789abcdef0123456789abcdef',
            'uploads': phase != 'references',
            'references': phase == 'references',
            'summary': {
              'conflicts': risky ? 1 : 0,
              'incoming_winners': risky ? 1 : 0,
              'deleted': 0,
              'sensitive_changes': risky ? 1 : 0,
              'incoming_deletions': 0,
              'credential_changes': risky ? 1 : 0,
              'diverged': diverged,
            },
          }
        : null,
  });
  void publish(String next) {
    phase = next;
    sequence++;
    stream.add(jsonEncode({'kind': 'state', 'value': jsonDecode(snapshot())}));
  }

  void edit({String scope = 'scope-fixture'}) => stream.add(
    jsonEncode({
      'kind': 'configurationEdited',
      'owner': 'owner-fixture',
      'vault_scope': scope,
    }),
  );
  @override
  Future<String> open() async => 'owner-fixture';
  @override
  Stream<String> events(String owner) => stream.stream;
  @override
  Future<String> status(String owner) async => snapshot();
  @override
  Future<String> reserve(String owner) async {
    reserves++;
    operation = 'operation-$reserves';
    // Mirrors the native gate: a fresh reservation clears the sticky
    // unconfirmed-write marker until a new failure sets it again.
    writeUnknown = false;
    publish('reserved');
    await reserveGate?.future;
    return operation;
  }

  @override
  Future<String> prepare(String owner, String operation) async {
    prepares++;
    if (networkFailures > 0) {
      networkFailures--;
      error = 'network';
      publish('failed');
      throw StateError('synthetic network failure');
    }
    if (sourceChangedFailures > 0) {
      sourceChangedFailures--;
      error = 'source_changed';
      publish('failed');
      throw StateError('synthetic source change');
    }
    if (remoteChangedFailures > 0) {
      remoteChangedFailures--;
      error = 'remote_changed';
      publish('failed');
      throw StateError('synthetic remote race');
    }
    if (newerDatasetFailures > 0) {
      newerDatasetFailures--;
      error = 'newer_dataset';
      publish('failed');
      throw StateError('synthetic newer dataset');
    }
    error = null;
    publish('reading');
    await prepareGate?.future;
    if (phase != 'cancelled') publish(references ? 'references' : 'review');
    return snapshot();
  }

  /// Mirrors the native `replace_configuration_sync_cloud`: a typed failure
  /// ends the operation failed (with its structured detail) and the RPC
  /// carries the public summary; a readable object hands back the ordinary
  /// review instead of replacing anything.
  @override
  Future<String> replaceCloud(String owner, String operation) async {
    replaces++;
    if (replaceFailures > 0) {
      replaceFailures--;
      error = 'data';
      failureDetail = {
        'stage': 'replace.accept',
        'reason': 'envelope.header',
        'error': 'SyncError::Invalid',
        'object_bytes': 118,
        'object_kind': 'html',
      };
      publish('failed');
      throw const ConfigurationSyncPublicFailure(
        '云端地址上的内容不是 HSPTerm 同步对象（已损坏或被其他内容替换），未修改本机配置；可用本机配置覆盖云端',
      );
    }
    if (replaceReviews > 0) {
      replaceReviews--;
      error = null;
      publish(references ? 'references' : 'review');
      return snapshot();
    }
    error = null;
    commits++;
    publish('committed');
    return snapshot();
  }

  @override
  Future<String> confirm(String owner, String operation, String review) async {
    // Mirrors the native gate: unresolved both-modified units cannot be
    // published or applied before an explicit whole-direction choice.
    if (diverged.isNotEmpty) return snapshot();
    confirms++;
    if (retry) {
      retry = false;
      this.review = 'review-2';
      publish('review');
    } else {
      commits++;
      publish('committed');
    }
    return snapshot();
  }

  @override
  Future<String> referenceChoices(
    String owner,
    String operation,
    String review,
  ) async {
    referenceReads++;
    return jsonEncode([referenceOption()]);
  }

  @override
  Future<String> resolveReferences(
    String owner,
    String operation,
    String review,
    List<Map<String, String>> choices,
  ) async {
    resolutions++;
    referenceWrites.add([for (final choice in choices) Map.from(choice)]);
    references = false;
    this.review = 'resolved-review-$resolutions';
    risky = true;
    publish('review');
    return snapshot();
  }

  @override
  Future<void> cancel(String owner, String operation) async {
    cancels++;
    publish('cancelled');
  }

  @override
  Future<String> resolveDirection(
    String owner,
    String operation,
    String review,
    String direction,
  ) async {
    directions.add(direction);
    references = false;
    diverged.clear();
    risky = direction == 'remote';
    this.review = 'direction-review-${directions.length}';
    publish('review');
    return snapshot();
  }

  @override
  Future<int> loadCheckInterval() async {
    intervalLoads++;
    return checkInterval;
  }

  @override
  Future<void> saveCheckInterval(int minutes) async {
    intervalSaves++;
    savedIntervals.add('$minutes');
    checkInterval = minutes;
  }

  @override
  Future<void> close(String owner) async {
    closes++;
    await stream.close();
  }
}

class _OpenFailureGateway extends _Gateway {
  bool fail = true;
  int opens = 0;
  @override
  Future<String> open() async {
    opens++;
    if (fail) throw StateError('synthetic local metadata failure');
    return super.open();
  }
}

void main() {
  test('reference metadata rejects duplicate units and cannot carry credential payloads', () {
    expect(parseSyncReferences(jsonEncode([referenceOption()])), hasLength(1));
    expect(
      () => parseSyncReferences(
        jsonEncode([referenceOption(), referenceOption()]),
      ),
      throwsFormatException,
    );
    final secret = referenceOption()
      ..['credential'] = 'synthetic-must-not-cross-ffi';
    expect(
      () => parseSyncReferences(jsonEncode([secret])),
      throwsFormatException,
    );
  });
  test('reference repair cannot confirm directly, publishes nothing, and requires a new review', () async {
    final gateway = _Gateway()..references = true;
    final controller = ConfigurationSyncController(gateway: gateway);
    await controller.start();
    await controller.synchronize();
    final original = controller.state!;
    expect(original.phase, 'references');
    expect(original.review!.needsConsent, isTrue);
    await controller.confirm(original);
    expect(gateway.confirms, 0);
    final choices = await controller.loadReferenceChoices(original);
    expect(gateway.referenceReads, 1);
    expect(gateway.confirms, 0);
    await controller.resolveReferences(original, {choices.single.id: 'remote'});
    expect(gateway.resolutions, 1);
    expect(gateway.commits, 0);
    expect(controller.state!.phase, 'review');
    expect(controller.state!.review!.token, isNot(original.review!.token));
    await controller.confirm(original);
    expect(gateway.confirms, 0);
    await controller.confirm(controller.state!);
    expect(gateway.confirms, 1);
    await controller.shutdown();
    controller.dispose();
  });
  testWidgets(
    'reference choices are real controls and stale source disables submission',
    (tester) async {
      final gateway = _Gateway()..references = true;
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      await controller.synchronize();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ConfigurationSyncReferencesDialog(
              controller: controller,
              original: controller.state!,
            ),
          ),
        ),
      );
      await tester.pump();
      // The real compute isolate and fake widget clock must both advance.
      for (var step = 0; step < 500 && controller.busy; step++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(controller.busy, false);
      await tester.pumpAndSettle();
      expect(find.text('主机引用夹具'), findsOneWidget);
      expect(find.byType(DropdownButton<String>), findsOneWidget);
      expect(gateway.resolutions, 0);
      expect(gateway.confirms, 0);
      gateway.review = 'new-review';
      gateway.publish('references');
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FilledButton>(
              find.widgetWithText(FilledButton, '校验选择并重新审阅'),
            )
            .onPressed,
        isNull,
      );
      await tester.pumpWidget(const SizedBox.shrink());
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );

  testWidgets(
    'fixed local target can retry failed metadata startup without network or duplicate owners',
    (tester) async {
      final gateway = _OpenFailureGateway();
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      expect(controller.available, false);
      expect(controller.canRetryStart, true);
      gateway.fail = false;
      await controller.retryStart();
      await controller.retryStart();
      expect(controller.available, true);
      expect(gateway.opens, 2);
      expect(gateway.reserves, 0);
      expect(gateway.prepares, 0);
      await tester.pump(const Duration(minutes: 10));
      expect(gateway.reserves, 0);
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  test('an uncertain OAuth refresh is not reported as a completed configuration write', () {
    final gateway = _Gateway();
    final value = jsonDecode(gateway.snapshot()) as Map<String, dynamic>;
    value['phase'] = 'cancelled';
    value['error'] = 'cancelled';
    value['authorization_unknown'] = true;
    final state = ConfigurationSyncState(value);
    expect(state.authorizationUnknown, true);
    expect(state.writeUnknown, false);
    expect(syncFailureLabel(state), contains('令牌刷新结果未确认'));
    expect(state.commits, 0);
  });
  test(
    'a typed data mismatch explains the sync password, not a collection id',
    () {
      final gateway = _Gateway()..error = 'data';
      final value = jsonDecode(gateway.snapshot()) as Map<String, dynamic>;
      value['phase'] = 'failed';
      final state = ConfigurationSyncState(value);
      expect(state.error, 'data');
      expect(syncFailureLabel(state), contains('同步密码或数据版本不匹配'));
      expect(syncFailureLabel(state), contains('与创建该数据集时一致的同步密码'));
      expect(syncFailureLabel(state), isNot(contains('集合标识')));
    },
  );
  test(
    'first-read failures distinguish a wrong password from a legacy dataset id',
    () {
      final gateway = _Gateway()..error = 'first_read_decrypt';
      final value = jsonDecode(gateway.snapshot()) as Map<String, dynamic>;
      value['phase'] = 'failed';
      final password = ConfigurationSyncState(value);
      expect(password.error, 'first_read_decrypt');
      expect(syncFailureLabel(password), contains('无法读取云端配置'));
      expect(syncFailureLabel(password), isNot(contains('旧版标识')));
      gateway.error = 'first_read_legacy_collection';
      final legacy = ConfigurationSyncState(
        jsonDecode(gateway.snapshot()) as Map<String, dynamic>,
      );
      expect(legacy.error, 'first_read_legacy_collection');
      expect(syncFailureLabel(legacy), contains('旧版标识'));
      expect(syncFailureLabel(legacy), contains('原创建设备'));
      expect(syncFailureLabel(legacy), isNot(contains('同步密码不一致')));
    },
  );
  test('a newer dataset is named as an upgrade, never as a password mismatch or a generic failure', () {
    final gateway = _Gateway()..error = 'newer_dataset';
    final value = jsonDecode(gateway.snapshot()) as Map<String, dynamic>;
    value['phase'] = 'failed';
    final state = ConfigurationSyncState(value);
    expect(state.error, 'newer_dataset');
    expect(syncFailureLabel(state), '云端数据由更新版本的 HSPTerm 写入；请升级本机后再同步');
    expect(syncFailureLabel(state), isNot(contains('同步未完成')));
    expect(syncFailureLabel(state), isNot(contains('同步密码')));
    expect(syncFailureLabel(state), isNot(contains('无法读取云端配置')));
  });
  testWidgets(
    'startup and an idle clock never synchronize persisted state without a check interval',
    (tester) async {
      final gateway = _Gateway();
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      await tester.pump(const Duration(minutes: 10));
      expect(gateway.prepares, 0);
      expect(gateway.reserves, 0);
      expect(gateway.intervalLoads, 1);
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'a configured check interval fires automatic sync and a pending review stops it',
    (tester) async {
      final gateway = _Gateway()..checkInterval = 1;
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      // The device-local interval loads after `start()` returns (unawaited in
      // its finally); one pump flushes that microtask before the timer is
      // asserted and the fake clock starts advancing.
      await tester.pump();
      expect(controller.checkIntervalMinutes, 1);
      await tester.pump(const Duration(minutes: 1));
      expect(gateway.reserves, 1);
      expect(gateway.confirms, 1);
      expect(controller.state?.phase, 'committed');
      // A both-modified unit stops the automatic loop at the review; the tick
      // must not cancel the pending candidate while the user decides.
      gateway.diverged.add('host-${'a' * 32}');
      gateway.risky = true;
      await tester.pump(const Duration(minutes: 1));
      expect(gateway.reserves, 2);
      expect(gateway.confirms, 1);
      expect(controller.state?.phase, 'review');
      expect(controller.state?.review!.needsDirection, isTrue);
      await tester.pump(const Duration(minutes: 3));
      expect(gateway.reserves, 2);
      // Saving a new interval restarts the timer from the confirmed value.
      await controller.setCheckIntervalMinutes(0);
      expect(gateway.savedIntervals, ['0']);
      gateway.risky = false;
      gateway.diverged.clear();
      await tester.pump(const Duration(minutes: 10));
      expect(gateway.reserves, 2);
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets('divergence direction finishes without a second review', (
    tester,
  ) async {
    final gateway = _Gateway()..risky = true;
    gateway.diverged.add('host-${'a' * 32}');
    final controller = ConfigurationSyncController(gateway: gateway);
    await controller.start();
    await controller.synchronize();
    final original = controller.state!;
    expect(original.review!.needsDirection, isTrue);
    await controller.confirm(original);
    expect(gateway.confirms, 0);
    await controller.resolveDirection(original, 'local');
    expect(gateway.directions, ['local']);
    expect(controller.state?.review, isNull);
    expect(gateway.confirms, 1);
    expect(controller.state?.phase, 'committed');
    await drainAsync(tester, controller.shutdown());
    controller.dispose();
  });
  testWidgets(
    'edits only mark the device dirty; the exchange waits for the check interval or a manual sync',
    (tester) async {
      final gateway = _Gateway()..checkInterval = 10;
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      gateway.edit(scope: 'foreign-scope');
      await tester.pump(const Duration(seconds: 2));
      expect(gateway.prepares, 0);
      expect(controller.pendingEdits, isFalse);
      for (var i = 0; i < 20; i++) {
        gateway.edit();
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(controller.pendingEdits, isTrue);
      // No 750ms debounce chain anymore: minutes of idle edits never start an
      // exchange by themselves.
      await tester.pump(const Duration(minutes: 2));
      expect(gateway.prepares, 0);
      expect(gateway.reserves, 0);
      expect(controller.pendingEdits, isTrue);
      // The next periodic check picks the dirty state up and completes it.
      await tester.pump(const Duration(minutes: 8));
      await tester.pump();
      expect(gateway.prepares, 1);
      expect(gateway.confirms, 1);
      expect(controller.state?.phase, 'committed');
      expect(controller.pendingEdits, isFalse);
      await tester.pump(const Duration(minutes: 5));
      expect(gateway.prepares, 1);
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'an unconfirmed cloud write re-reads automatically instead of waiting for a manual retry',
    (tester) async {
      final gateway = _Gateway();
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      // Finish marks the failed state with write_unknown set.
      gateway.writeUnknown = true;
      gateway.error = 'write_unknown';
      gateway.publish('failed');
      await tester.pump();
      expect(controller.state?.writeUnknown, isTrue);
      expect(
        controller.state == null ? '' : syncFailureLabel(controller.state),
        contains('自动重新读取'),
      );
      // Before the short backoff elapses nothing is re-sent.
      await tester.pump(const Duration(seconds: 29));
      expect(gateway.reserves, 0);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(gateway.reserves, 1);
      expect(gateway.confirms, 1);
      expect(controller.state?.phase, 'committed');
      expect(controller.state?.writeUnknown, isFalse);
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'credential-only incoming updates are silent; real divergence needs one direction',
    (tester) async {
      final gateway = _Gateway()..risky = true;
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      await controller.synchronize();
      expect(gateway.confirms, 1);
      expect(controller.state?.phase, 'committed');
      gateway.diverged.add('host-${'a' * 32}');
      await controller.synchronize();
      expect(controller.state?.review?.needsConsent, true);
      expect(gateway.confirms, 1);
      await controller.resolveDirection(controller.state!, 'remote');
      expect(gateway.directions, ['remote']);
      expect(gateway.confirms, 2);
      expect(controller.state?.phase, 'committed');
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets('a stale direction cannot overwrite a newer candidate', (
    tester,
  ) async {
    final gateway = _Gateway()..diverged.add('host-${'a' * 32}');
    final controller = ConfigurationSyncController(gateway: gateway);
    await controller.start();
    await controller.synchronize();
    final old = controller.state!;
    gateway.review = 'new-candidate';
    gateway.publish('review');
    await controller.resolveDirection(old, 'local');
    expect(gateway.directions, isEmpty);
    await controller.resolveDirection(controller.state!, 'local');
    expect(gateway.directions, ['local']);
    expect(controller.state?.phase, 'committed');
    await drainAsync(tester, controller.shutdown());
    controller.dispose();
  });
  testWidgets('network failures retry from fresh reads at most three times', (
    tester,
  ) async {
    final gateway = _Gateway()..networkFailures = 2;
    final controller = ConfigurationSyncController(gateway: gateway);
    await controller.start();
    final work = controller.synchronize();
    await tester.pump();
    expect(controller.retrying, true);
    expect(gateway.prepares, 1);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(gateway.prepares, 2);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    await work;
    expect(gateway.prepares, 3);
    expect(controller.state?.phase, 'committed');
    expect(controller.retrying, false);
    gateway.networkFailures = 3;
    final failing = controller.synchronize();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    await failing;
    expect(gateway.prepares, 6);
    expect(controller.state?.phase, 'failed');
    expect(controller.retrying, false);
    await tester.pump(const Duration(seconds: 10));
    expect(gateway.prepares, 6);
    await drainAsync(tester, controller.shutdown());
    controller.dispose();
  });
  testWidgets('source changes do not auto-retry on a dense backoff loop', (
    tester,
  ) async {
    final gateway = _Gateway()..sourceChangedFailures = 3;
    final controller = ConfigurationSyncController(gateway: gateway);
    await controller.start();
    final work = controller.synchronize();
    await tester.pump();
    // The exchange compared the local source before and after the network
    // read; a persistent source_changed failure must not be retried every
    // 2/4 seconds. Pacing falls back to the check interval or a manual sync.
    expect(gateway.prepares, 1);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(gateway.prepares, 1);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    await work;
    expect(gateway.prepares, 1);
    expect(controller.state?.phase, 'failed');
    expect(controller.state?.error, 'source_changed');
    expect(controller.retrying, false);
    await tester.pump(const Duration(seconds: 10));
    expect(gateway.prepares, 1);
    await drainAsync(tester, controller.shutdown());
    controller.dispose();
  });
  testWidgets('remote races retry on the bounded backoff like network', (
    tester,
  ) async {
    final gateway = _Gateway()..remoteChangedFailures = 2;
    final controller = ConfigurationSyncController(gateway: gateway);
    await controller.start();
    final work = controller.synchronize();
    await tester.pump();
    // A mid-exchange race against another publishing device is transient:
    // unlike source_changed it keeps the bounded 2/4s backoff instead of
    // pacing by the check interval, so a short peer burst converges here.
    expect(controller.retrying, true);
    expect(gateway.prepares, 1);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(gateway.prepares, 2);
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    await work;
    expect(gateway.prepares, 3);
    expect(controller.state?.phase, 'committed');
    expect(controller.retrying, false);
    await drainAsync(tester, controller.shutdown());
    controller.dispose();
  });
  testWidgets('a manually retried fault does not re-pop the same banner', (
    tester,
  ) async {
    final gateway = _Gateway()..sourceChangedFailures = 10;
    final controller = ConfigurationSyncController(gateway: gateway);
    await controller.start();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ConfigurationSyncBanner(controller: controller)),
      ),
    );
    await tester.pump();
    expect(find.text('立即同步'), findsNothing);
    // First failure: the banner surfaces the fault once.
    final first = controller.synchronize();
    await tester.pump();
    await first;
    await tester.pump();
    expect(controller.state?.error, 'source_changed');
    expect(find.textContaining('配置或同步目标已改变'), findsOneWidget);
    // The user manually retries and the SAME fault reproduces: the failed
    // state stays in the status panel, but the banner must not nag again.
    final retry = controller.synchronize();
    await tester.pump();
    await retry;
    await tester.pump();
    expect(controller.state?.error, 'source_changed');
    expect(controller.state?.phase, 'failed');
    expect(find.textContaining('配置或同步目标已改变'), findsNothing);
    // A remote race is retryable on the bounded backoff, so its rounds need
    // the backoff clock before the final rethrow settles the failed phase.
    gateway.sourceChangedFailures = 0;
    gateway.remoteChangedFailures = 10;
    final second = controller.synchronize();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    await second;
    await tester.pump();
    expect(find.textContaining('云端对象刚被另一台设备更新'), findsOneWidget);
    controller.dismissNotice();
    await tester.pump();
    expect(find.textContaining('云端对象刚被另一台设备更新'), findsNothing);
    final third = controller.synchronize();
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    await third;
    await tester.pump();
    expect(controller.state?.error, 'remote_changed');
    expect(find.textContaining('云端对象刚被另一台设备更新'), findsNothing);
    // A DIFFERENT fault still surfaces immediately.
    gateway.remoteChangedFailures = 0;
    gateway.error = 'clock';
    gateway.publish('failed');
    await tester.pump();
    expect(find.textContaining('设备时钟异常'), findsOneWidget);
    // A committed exchange clears the suppression so a later fault shows.
    gateway.error = null;
    gateway.publish('committed');
    await tester.pump();
    expect(find.textContaining('设备时钟异常'), findsNothing);
    gateway.error = 'network';
    gateway.publish('failed');
    await tester.pump();
    expect(find.textContaining('同步网络、TLS 或服务器响应失败'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await drainAsync(tester, controller.shutdown());
    controller.dispose();
  });
  testWidgets('cancelling retry backoff never starts another request', (
    tester,
  ) async {
    final gateway = _Gateway()..networkFailures = 3;
    final controller = ConfigurationSyncController(gateway: gateway);
    await controller.start();
    final work = controller.synchronize();
    await tester.pump();
    expect(gateway.prepares, 1);
    expect(controller.retrying, true);
    final cancel = controller.cancel();
    await tester.pump();
    await cancel;
    await work;
    await tester.pump(const Duration(seconds: 10));
    expect(gateway.prepares, 1);
    expect(controller.retrying, false);
    await drainAsync(tester, controller.shutdown());
    controller.dispose();
  });
  testWidgets(
    'reading cloud history never confirms or uploads a local candidate',
    (tester) async {
      final gateway = _Gateway()..diverged.add('host-${'a' * 32}');
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      expect(await controller.refreshHistory(), true);
      expect(gateway.prepares, 1);
      expect(gateway.confirms, 0);
      expect(gateway.commits, 0);
      expect(gateway.cancels, 1);
      expect(controller.state?.review, isNull);
      expect(controller.historyRead, true);
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'direction dialog has three choices and no second review confirmation',
    (tester) async {
      final gateway = _Gateway()..diverged.add('host-${'a' * 32}');
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      await controller.synchronize();
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showConfigurationSyncReview(context, controller),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('取消同步'), findsOneWidget);
      expect(find.text('本地覆盖云端'), findsOneWidget);
      await tester.tap(find.text('云端覆盖本地'));
      await tester.pumpAndSettle();
      expect(gateway.directions, ['remote']);
      expect(gateway.confirms, 1);
      expect(controller.state?.phase, 'committed');
      expect(find.text('确认同步'), findsNothing);
      await tester.pumpWidget(const SizedBox());
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'direction dialog keeps a real gap between actions stacked on a phone',
    (tester) async {
      // Pixel-class phone: 1080x1920 at 420dpi is ~411x820 logical pixels.
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(411, 820);
      addTearDown(tester.view.reset);
      final gateway = _Gateway()..diverged.add('host-${'a' * 32}');
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      await controller.synchronize();
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showConfigurationSyncReview(context, controller),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('选择配置同步方向'), findsOneWidget);
      final cancel = tester.getRect(find.widgetWithText(TextButton, '取消同步'));
      final remote = tester.getRect(
        find.widgetWithText(OutlinedButton, '云端覆盖本地'),
      );
      final local = tester.getRect(find.widgetWithText(FilledButton, '本地覆盖云端'));
      // Too narrow for one row: the actions stack, and must not touch.
      expect(remote.top, greaterThan(cancel.bottom));
      expect(local.top, greaterThan(remote.bottom));
      expect(remote.top - cancel.bottom, greaterThanOrEqualTo(10));
      expect(local.top - remote.bottom, greaterThanOrEqualTo(10));
      expect(local.right, lessThanOrEqualTo(411));
      await tester.tap(find.text('取消同步'));
      await tester.pumpAndSettle();
      expect(gateway.directions, isEmpty);
      await tester.pumpWidget(const SizedBox());
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'shutdown cancels then waits for the actual pending worker before closing the stream',
    (tester) async {
      final gateway = _Gateway()..prepareGate = Completer<void>();
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      final work = controller.synchronize();
      await tester.pump();
      expect(gateway.prepares, 1);
      var closed = false;
      final shutdown = controller.shutdown().then((_) => closed = true);
      await tester.pump();
      expect(closed, isFalse);
      expect(gateway.cancels, 1);
      expect(gateway.closes, 0);
      gateway.prepareGate!.complete();
      await tester.pump();
      await work;
      await drainAsync(tester, shutdown);
      expect(closed, isTrue);
      expect(gateway.closes, 1);
      controller.dispose();
    },
  );
  testWidgets(
    'disabling the target cancels pending automatic work and does not start HTTP',
    (tester) async {
      final gateway = _Gateway()..checkInterval = 1;
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      gateway.edit();
      expect(controller.pendingEdits, isTrue);
      gateway.eligible = false;
      gateway.publish('idle');
      await tester.pump(const Duration(minutes: 2));
      expect(gateway.prepares, 0);
      expect(gateway.reserves, 0);
      expect(controller.checkTimerArmed, isFalse);
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'disabling while reserve is pending cancels without HTTP preparation',
    (tester) async {
      final gateway = _Gateway()..reserveGate = Completer<void>();
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      final work = controller.synchronize();
      await tester.pump();
      await tester.pump();
      expect(gateway.reserves, 1);
      expect(gateway.prepares, 0);
      gateway.eligible = false;
      gateway.publish('reserved');
      gateway.reserveGate!.complete();
      await tester.pump();
      await work;
      await drainAsync(tester, controller.shutdown());
      expect(gateway.prepares, 0);
      expect(gateway.cancels, greaterThanOrEqualTo(1));
      controller.dispose();
    },
  );
  testWidgets(
    'disabling the target immediately hides the failure banner until re-enabled',
    (tester) async {
      final gateway = _Gateway()..error = 'data';
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ConfigurationSyncBanner(controller: controller)),
        ),
      );
      await tester.pump();
      expect(find.text('立即同步'), findsNothing);
      gateway.publish('failed');
      await tester.pump();
      expect(find.textContaining('同步密码或数据版本不匹配'), findsOneWidget);
      expect(find.text('立即同步'), findsOneWidget);
      // A stale request-level notice rides along in the smaller line.
      controller.error = '同步请求未完成；请查看状态后明确重试。';
      controller.notifyListeners();
      await tester.pump();
      expect(find.text('同步请求未完成；请查看状态后明确重试。'), findsOneWidget);
      // Unchecking the target must drop the residual failed state, the
      // controller notice and the greyed manual retry all at once.
      gateway.eligible = false;
      gateway.publish('failed');
      await tester.pump();
      expect(controller.state?.eligible, false);
      expect(controller.error, isNull);
      expect(find.text('立即同步'), findsNothing);
      expect(find.textContaining('同步密码或数据版本不匹配'), findsNothing);
      // Re-enabling restores the banner from the still-failed state.
      gateway.eligible = true;
      gateway.publish('failed');
      await tester.pump();
      expect(find.textContaining('同步密码或数据版本不匹配'), findsOneWidget);
      expect(find.text('立即同步'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'a newer dataset failure shows the upgrade text in the banner and the status panel, once, without retry',
    (tester) async {
      final gateway = _Gateway()..newerDatasetFailures = 10;
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                ConfigurationSyncBanner(controller: controller),
                ConfigurationSyncRuntimePanel(controller: controller),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.textContaining('云端数据由更新版本的 HSPTerm 写入'), findsNothing);
      final work = controller.synchronize();
      await tester.pump();
      await work;
      await tester.pump();
      // Only an upgrade fixes this fault: no bounded backoff re-sends it.
      expect(gateway.prepares, 1);
      expect(controller.state?.phase, 'failed');
      expect(controller.state?.error, 'newer_dataset');
      // The typed failure stays primary: no generic request-level notice.
      expect(controller.error, isNull);
      expect(find.textContaining('同步未完成'), findsNothing);
      // Both the banner and the status panel carry the upgrade text and the
      // manual retry (an upgrade is the fix, so the greyed retry stays).
      expect(
        find.textContaining('云端数据由更新版本的 HSPTerm 写入；请升级本机后再同步'),
        findsNWidgets(2),
      );
      expect(find.text('立即同步'), findsNWidgets(2));
      await tester.pumpWidget(const SizedBox.shrink());
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'disabling the target stops the periodic timer and re-enabling re-arms it',
    (tester) async {
      final gateway = _Gateway()..checkInterval = 1;
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      // See above: the interval load is a microtask after `start()`.
      await tester.pump();
      expect(controller.checkIntervalMinutes, 1);
      expect(controller.checkTimerArmed, isTrue);
      await tester.pump(const Duration(minutes: 1));
      expect(gateway.reserves, 1);
      gateway.eligible = false;
      gateway.publish('idle');
      await tester.pump();
      expect(controller.checkTimerArmed, isFalse);
      await tester.pump(const Duration(minutes: 5));
      expect(gateway.reserves, 1);
      gateway.eligible = true;
      gateway.publish('idle');
      await tester.pump();
      expect(controller.checkTimerArmed, isTrue);
      await tester.pump(const Duration(minutes: 1));
      expect(gateway.reserves, 2);
      expect(gateway.confirms, 2);
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'housekeeping-only ACK does not reload the host list and empty cancel is never sticky-busy',
    (tester) async {
      var refreshes = 0;
      final gateway = _Gateway();
      final controller = ConfigurationSyncController(
        gateway: gateway,
        onCommitted: () async {
          refreshes++;
        },
      );
      await controller.start();
      await controller.cancel();
      expect(controller.busy, isFalse);
      await controller.synchronize();
      await controller.confirm(controller.state!);
      expect(refreshes, 0);
      gateway.updates++;
      gateway.publish('committed');
      await tester.pump();
      expect(refreshes, 1);
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );

  test('the failure detail carries the reason and the object class as the run-log words', () {
    final value = jsonDecode(_Gateway().snapshot()) as Map<String, dynamic>;
    value['phase'] = 'failed';
    value['error'] = 'first_read_decrypt';
    // Unknown detail fields (diverged units, http diagnostics) are ignored;
    // the reason and the object as read surface with the same words as the
    // run-log line.
    value['detail'] = {
      'stage': 'prepare.accept',
      'reason': 'envelope.legacy_aead',
      'error': 'FirstReadMismatch',
      'diverged': [],
      'first_contact': true,
      'object_bytes': 3225,
      'object_kind': 'hspsyn01',
    };
    final state = ConfigurationSyncState(value);
    expect(
      state.detail?.summary,
      'reason=envelope.legacy_aead object=3225bytes/hspsyn01',
    );
    // The typed label keeps its own text: the detail only adds context.
    expect(syncFailureLabel(state), contains('无法读取云端配置'));
    // Nothing to show without a reason or an object class.
    value['detail'] = {
      'stage': 'prepare.read',
      'http': {'method': 'GET'},
    };
    expect(ConfigurationSyncState(value).detail?.summary, isNull);
    // Either word alone is shown; a class without a size reads as 0 bytes.
    value['detail'] = {'reason': 'envelope.short'};
    expect(
      ConfigurationSyncState(value).detail?.summary,
      'reason=envelope.short',
    );
    value['detail'] = {'object_kind': 'empty'};
    expect(
      ConfigurationSyncState(value).detail?.summary,
      'object=0bytes/empty',
    );
    value['detail'] = null;
    expect(ConfigurationSyncState(value).detail, isNull);
    value['detail'] = {'reason': ''};
    expect(() => ConfigurationSyncState(value), throwsFormatException);
    value['detail'] = {'object_bytes': -1};
    expect(() => ConfigurationSyncState(value), throwsFormatException);
  });
  testWidgets(
    'replace cloud runs the RPC on a fresh reservation from the unreadable state and reports the commit',
    (tester) async {
      final gateway = _Gateway()..error = 'data';
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      gateway.publish('failed');
      // Usable in the "无法读取云端配置" state it is the recovery for.
      expect(controller.canReplaceCloud, isTrue);
      await controller.replaceCloud();
      expect(gateway.replaces, 1);
      expect(gateway.reserves, 1);
      // Never the ordinary prepare/confirm pair: the native operation reads
      // and replaces under its own verified read.
      expect(gateway.prepares, 0);
      expect(gateway.confirms, 0);
      expect(controller.state?.phase, 'committed');
      expect(controller.error, isNull);
      expect(controller.replaceOutcome?.failed, isFalse);
      expect(controller.replaceOutcome?.message, '已用本机配置覆盖云端。');
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'a failed replacement keeps the RPC public summary as its outcome over the typed label',
    (tester) async {
      final gateway = _Gateway()
        ..error = 'data'
        ..replaceFailures = 1;
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      gateway.publish('failed');
      await controller.replaceCloud();
      expect(gateway.replaces, 1);
      expect(controller.state?.phase, 'failed');
      expect(controller.state?.error, 'data');
      expect(
        controller.state?.detail?.summary,
        'reason=envelope.header object=118bytes/html',
      );
      // The outcome is the RPC's own public words, not a generic notice; the
      // typed failure keeps the request-level notice empty.
      expect(controller.replaceOutcome?.failed, isTrue);
      expect(
        controller.replaceOutcome?.message,
        '云端地址上的内容不是 HSPTerm 同步对象（已损坏或被其他内容替换），未修改本机配置；可用本机配置覆盖云端',
      );
      expect(controller.error, isNull);
      // The next action supersedes the result line.
      await controller.refreshHistory();
      expect(controller.replaceOutcome, isNull);
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'a readable cloud object is never replaced: the ordinary review proceeds instead',
    (tester) async {
      final gateway = _Gateway()..replaceReviews = 1;
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      await controller.replaceCloud();
      expect(gateway.replaces, 1);
      // A safe candidate merges silently, exactly as after a manual sync.
      expect(gateway.confirms, 1);
      expect(controller.state?.phase, 'committed');
      expect(controller.replaceOutcome?.failed, isFalse);
      expect(controller.replaceOutcome?.message, '云端对象可以读取，未替换；已按正常同步合并。');
      // A consent-needing candidate stays for the user's choice.
      gateway
        ..replaceReviews = 1
        ..diverged.add('host-${'a' * 32}');
      await controller.replaceCloud();
      expect(gateway.replaces, 2);
      expect(gateway.confirms, 1);
      expect(controller.state?.phase, 'review');
      expect(controller.state?.review?.needsDirection, isTrue);
      expect(controller.replaceOutcome?.message, '云端对象可以读取，未替换；请审阅本次同步变化。');
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'without a configured target, or during an active exchange, nothing is reserved or replaced',
    (tester) async {
      final gateway = _Gateway()..eligible = false;
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      expect(controller.canReplaceCloud, isFalse);
      await controller.replaceCloud();
      expect(gateway.reserves, 0);
      expect(gateway.replaces, 0);
      gateway
        ..eligible = true
        ..prepareGate = Completer<void>();
      gateway.publish('idle');
      final work = controller.synchronize();
      await tester.pump();
      expect(controller.state?.active, isTrue);
      expect(controller.canReplaceCloud, isFalse);
      await controller.replaceCloud();
      expect(gateway.reserves, 1);
      expect(gateway.replaces, 0);
      gateway.prepareGate!.complete();
      await work;
      expect(controller.canReplaceCloud, isTrue);
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'the replacement is offered only for a configured target; the strong warning precedes the RPC and the result follows it',
    (tester) async {
      final gateway = _Gateway()..eligible = false;
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ConfigurationSyncRuntimePanel(controller: controller),
            ),
          ),
        ),
      );
      await tester.pump();
      final button = find.byKey(
        const ValueKey('configuration-sync-replace-cloud'),
      );
      // No target configured: the action is not offered at all.
      expect(button, findsNothing);
      gateway
        ..eligible = true
        ..error = 'data';
      gateway.publish('failed');
      await tester.pump();
      expect(button, findsOneWidget);
      // Usable in the "无法读取云端配置" state.
      expect(tester.widget<OutlinedButton>(button).onPressed, isNotNull);
      expect(find.textContaining('同步密码或数据版本不匹配'), findsOneWidget);
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(find.text('用本机配置覆盖云端？'), findsOneWidget);
      expect(
        find.textContaining('云端现有内容将被本机配置替换；其他设备之后会按各自的待发布变更合并'),
        findsOneWidget,
      );
      // Cancel is local: no reservation, no RPC.
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(gateway.reserves, 0);
      expect(gateway.replaces, 0);
      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('configuration-sync-replace-cloud-confirm')),
      );
      await tester.pumpAndSettle();
      expect(gateway.reserves, 1);
      expect(gateway.replaces, 1);
      expect(controller.state?.phase, 'committed');
      expect(
        find.byKey(const ValueKey('configuration-sync-replace-result')),
        findsOneWidget,
      );
      expect(find.text('已用本机配置覆盖云端。'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
  testWidgets(
    'a failed replacement shows the RPC summary under the unchanged typed label; the detail words appear once, in the panel',
    (tester) async {
      final gateway = _Gateway()
        ..error = 'data'
        ..failureDetail = {
          'stage': 'prepare.accept',
          'reason': 'envelope.legacy_aead',
          'object_bytes': 3225,
          'object_kind': 'hspsyn01',
        };
      final controller = ConfigurationSyncController(gateway: gateway);
      await controller.start();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                ConfigurationSyncBanner(controller: controller),
                SingleChildScrollView(
                  child: ConfigurationSyncRuntimePanel(controller: controller),
                ),
              ],
            ),
          ),
        ),
      );
      gateway.publish('failed');
      await tester.pump();
      // The 'data' label keeps its original text in the banner and the panel.
      expect(find.textContaining('同步密码或数据版本不匹配'), findsNWidgets(2));
      // The reason/object words are visible once (the panel), never repeated
      // in the banner.
      expect(
        find.text('诊断：reason=envelope.legacy_aead object=3225bytes/hspsyn01'),
        findsOneWidget,
      );
      final button = find.byKey(
        const ValueKey('configuration-sync-replace-cloud'),
      );
      // The fake fails on purpose: the typed state and the RPC summary.
      gateway.replaceFailures = 1;
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('configuration-sync-replace-cloud-confirm')),
      );
      await tester.pump();
      expect(controller.state?.phase, 'failed');
      await tester.pumpAndSettle();
      expect(gateway.replaces, 1);
      expect(find.textContaining('同步密码或数据版本不匹配'), findsOneWidget);
      expect(
        find.text('诊断：reason=envelope.header object=118bytes/html'),
        findsOneWidget,
      );
      expect(find.textContaining('云端地址上的内容不是 HSPTerm 同步对象'), findsOneWidget);
      // No generic request-level notice over the typed failure.
      expect(find.textContaining('同步未完成，请检查连接或同步设置'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await drainAsync(tester, controller.shutdown());
      controller.dispose();
    },
  );
}
