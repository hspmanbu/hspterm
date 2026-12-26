import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/workbench/remote_inspection.dart';
import 'package:hspterm/workbench/remote_inspection_panel.dart';

import 'support/fake_backend.dart';
import 'support/terminal_cleanup.dart';

String _sample({
  int millis = 1000,
  int total = 100,
  int idle = 20,
  int? ioWait,
  String? boot,
  String network = "eth0:2",
  int? rx,
  int? tx,
}) => jsonEncode({
  'version': 1,
  'boot': boot ?? '01234567-89ab-cdef-0123-456789abcdef',
  'millis': millis,
  'cpu_total': total,
  'cpu_idle': idle,
  'cpu_iowait': ?ioWait,
  'memory_total': 1024,
  'memory_available': 256,
  'disk_total': 2048,
  'disk_available': 512,
  'network': network,
  'rx': rx ?? total * 1024,
  'tx': tx ?? total * 512,
});
String _processes() => jsonEncode({
  'version': 1,
  'boot': '01234567-89ab-cdef-0123-456789abcdef',
  'revision': '1-1',
  'processes': [
    {
      'pid': 123,
      'name': 'synthetic-task',
      'state': 'S',
      'start': 55,
      'ticks': 7,
      'rss': 4096,
      'uid': 1000,
    },
  ],
  'truncated': false,
  'skipped': 0,
  'can_signal': true,
});

class _Gateway implements RemoteInspectionGateway {
  final configurations = <(int, int, bool, bool)>[];
  int samples = 0, lists = 0, signals = 0;
  Completer<String>? waiting;
  String? nextSample;
  bool failSignal = false;
  bool sampleBusy = false, sampleInvalid = false;
  // A parked or overrun native channel: the exact fixed refusal words.
  String? sampleFailure;
  @override
  Future<void> configure(
    InspectionSource s,
    bool metrics,
    bool processes,
  ) async {
    configurations.add((s.id, s.generation, metrics, processes));
  }

  @override
  Future<String> sample(InspectionSource s) async {
    samples++;
    if (sampleBusy) throw Exception('远端检查正在处理或等待旧通道结束；未开始新请求');
    if (sampleFailure case final failure?) throw Exception(failure);
    if (sampleInvalid) return '{}';
    return waiting?.future ?? nextSample ?? _sample();
  }

  @override
  Future<String> processes(InspectionSource s) async {
    lists++;
    return _processes();
  }

  @override
  Future<void> terminate(InspectionSource s, String revision, int pid) async {
    expect(revision, '1-1');
    expect(pid, 123);
    signals++;
    if (failSignal) throw StateError('synthetic unknown response');
  }
}

Future<(TerminalController, RemoteInspectionController, _Gateway)>
_fixture() async {
  final terminal = TerminalController(FakeBackend());
  await terminal.start();
  terminal.phase = 'Connected';
  terminal.generation = 7;
  final gateway = _Gateway();
  return (
    terminal,
    RemoteInspectionController(terminal, gateway: gateway),
    gateway,
  );
}

Future<void> _close(
  WidgetTester tester,
  TerminalController terminal,
  RemoteInspectionController c,
) async {
  await c.shutdown();
  c.dispose();
  await closeTerminal(tester, terminal);
}

class _ResourcePreference implements ResourceBarPreference {
  bool enabled = true;
  final writes = <bool>[];
  @override
  Future<bool> load() async => enabled;
  @override
  Future<void> save(bool value) async {
    enabled = value;
    writes.add(value);
  }
}

void main() {
  testWidgets(
    'tmux channel contention retries metrics, actual invalid data stops it',
    (tester) async {
      final (terminal, c, gateway) = await _fixture();
      try {
        terminal.tmuxReadonly = false;
        await c.configure(metrics: true, processes: false);
        gateway.sampleBusy = true;
        c.setActive(true);
        await tester.pump(const Duration(milliseconds: 1));
        expect(c.error, isNull);
        expect(c.metrics, true);
        expect(gateway.samples, 1);
        gateway.sampleBusy = false;
        // The first refused probe doubles the five-second polling interval.
        await tester.pump(const Duration(seconds: 10));
        expect(gateway.samples, 2);
        expect(c.summary, isNotNull);
        gateway.sampleInvalid = true;
        await tester.pump(const Duration(seconds: 5));
        expect(c.error, isNotNull);
        final requests = gateway.samples;
        await tester.pump(const Duration(seconds: 20));
        expect(gateway.samples, requests);
      } finally {
        await _close(tester, terminal, c);
      }
    },
  );
  testWidgets(
    'an unconfirmed or parked sample backs off like Busy, keeps the last values, recovers on success and ends with the reconnect hint',
    (tester) async {
      const unconfirmed = '远端检查已取消或超时；原 SSH 不会自动重连，结束进程结果可能未确认';
      const parked = '远端检查通道未释放；已暂停检查，建议重连会话后重试';
      final (terminal, c, g) = await _fixture();
      try {
        await c.configure(metrics: true, processes: false);
        c.setActive(true);
        await tester.pump(const Duration(milliseconds: 1));
        await tester.pump();
        expect(g.samples, 1);
        g.nextSample = _sample(millis: 6000, total: 200, idle: 40);
        await tester.pump(const Duration(seconds: 5));
        expect(g.samples, 2);
        expect(c.summary!.cpu, 80);
        final last = c.summary;
        // The inspector is parked (its channel not yet retired by the peer):
        // the sample is refused, but the native side keeps watching and only
        // a later sample can prove recovery, so polling must continue.
        g.sampleFailure = parked;
        await tester.pump(const Duration(seconds: 5));
        expect(g.samples, 3);
        expect(c.error, isNull, reason: 'not a dead resource bar');
        expect(c.sampleDelayed, true);
        expect(c.summary, same(last), reason: 'the proven values stay');
        // Doubled interval: 5s << 1.
        await tester.pump(const Duration(seconds: 9));
        expect(g.samples, 3);
        await tester.pump(const Duration(seconds: 1));
        expect(g.samples, 4);
        // A late acknowledgement retires the channel: the next sample lands
        // and the cadence starts over at the base interval.
        g.sampleFailure = null;
        g.nextSample = _sample(millis: 16000, total: 400, idle: 80);
        await tester.pump(const Duration(seconds: 20));
        expect(g.samples, 5);
        expect(c.error, isNull);
        expect(c.sampleDelayed, false);
        expect(c.summary!.cpu, 80);
        await tester.pump(const Duration(seconds: 5));
        expect(g.samples, 6);
        // An overrun probe (unconfirmed) is the same family: back off, never
        // the "sampling failed, paused" halt.
        final proven = c.summary;
        g.sampleFailure = unconfirmed;
        await tester.pump(const Duration(seconds: 5));
        expect(g.samples, 7);
        expect(c.error, isNull);
        expect(c.summary, same(proven));
        expect(c.sampleDelayed, true);
        await tester.pump(const Duration(seconds: 10));
        expect(g.samples, 8);
        await tester.pump(const Duration(seconds: 20));
        expect(g.samples, 9);
        await tester.pump(const Duration(seconds: 40));
        expect(g.samples, 10);
        expect(c.error, isNull);
        // Fifth consecutive refusal (80s doubled, capped at 60s): the explicit
        // reconnect hint replaces polling.
        await tester.pump(const Duration(seconds: 60));
        expect(g.samples, 11);
        expect(c.error, '远端检查通道未释放，建议重连会话');
        expect(c.summary, same(proven), reason: 'last values stay on screen');
        await tester.pump(const Duration(seconds: 120));
        expect(g.samples, 11, reason: 'no polling against a parked channel');
        expect(tester.takeException(), isNull);
      } finally {
        await _close(tester, terminal, c);
      }
    },
  );
  testWidgets(
    'saved resource visibility restores without process consent or background sampling',
    (tester) async {
      final terminal = TerminalController(FakeBackend());
      await terminal.start();
      terminal.phase = 'Connected';
      terminal.generation = 7;
      final gateway = _Gateway(), preference = _ResourcePreference();
      final c = RemoteInspectionController(
        terminal,
        gateway: gateway,
        preference: preference,
      );
      await c.ready();
      expect(c.metrics, true);
      expect(c.processesAllowed, false);
      expect(gateway.samples, 0);
      c.setActive(true);
      await tester.pump(const Duration(milliseconds: 1));
      expect(gateway.samples, 1);
      c.setActive(false);
      await c.configure(metrics: true, processes: true);
      terminal.phase = 'Disconnected';
      terminal.applyFrame(fixture());
      terminal.phase = 'Connected';
      terminal.generation = 8;
      terminal.applyFrame(fixture());
      await c.ready();
      expect(gateway.configurations.last, (terminal.id!, 8, true, false));
      expect(c.processesAllowed, false);
      await tester.pump(const Duration(seconds: 10));
      expect(gateway.samples, 1);
      await c.configure(metrics: false, processes: false);
      expect(preference.writes.last, false);
      await _close(tester, terminal, c);
    },
  );

  testWidgets(
    'shutdown revokes first and waits for the actual in-flight request',
    (tester) async {
      final (terminal, c, g) = await _fixture();
      await c.configure(metrics: true, processes: false);
      g.waiting = Completer<String>();
      final work = c.refreshMetrics();
      await tester.pump();
      var closed = false;
      final closing = c.shutdown().then((_) => closed = true);
      await tester.pump();
      expect(g.configurations.last, (terminal.id, 7, false, false));
      expect(closed, false);
      g.waiting!.complete(_sample());
      await work;
      await closing;
      expect(c.summary, isNull);
      c.dispose();
      await closeTerminal(tester, terminal);
    },
  );
  test('interface changes reset rates without resetting CPU', () {
    final previous = RemoteResourceSample.parse(_sample());
    for (final scope in ['eth1:3', 'eth0:99', '']) {
      final next = RemoteResourceSample.parse(
        _sample(millis: 6000, total: 200, idle: 40, network: scope),
      );
      final summary = RemoteResourceSummary(next, previous);
      expect(summary.cpu, 80);
      expect(summary.rxPerSecond, isNull);
      expect(summary.txPerSecond, isNull);
    }
    final current = RemoteResourceSample.parse(
      _sample(millis: 6000, total: 200, idle: 40),
    );
    expect(
      RemoteResourceSummary(current, previous).label,
      contains('收↓20.0KiB/s 发↑10.0KiB/s'),
    );
  });
  test('decreasing Linux iowait does not erase CPU utilization', () {
    final previous = RemoteResourceSample.parse(
      _sample(total: 100, idle: 40, ioWait: 20),
    );
    final next = RemoteResourceSample.parse(
      _sample(millis: 6000, total: 135, idle: 35, ioWait: 10),
    );
    final summary = RemoteResourceSummary(next, previous);
    expect(summary.cpu, closeTo(100 * 40 / 45, .001));
    expect(summary.availabilityDetails, isEmpty);
    expect(
      () => RemoteResourceSample.parse(_sample(ioWait: 21)),
      throwsFormatException,
    );
  });

  testWidgets('busy preserves recent values and marks them delayed', (
    tester,
  ) async {
    final (terminal, c, g) = await _fixture();
    try {
      await c.configure(metrics: true, processes: false);
      await c.refreshMetrics();
      g.nextSample = _sample(millis: 6000, total: 200, idle: 40);
      await c.refreshMetrics();
      final last = c.summary!;
      expect(last.rxPerSecond, 20480);
      g.sampleBusy = true;
      await expectLater(c.refreshMetrics(), throwsException);
      expect(c.summary, same(last));
      expect(c.sampleDelayed, true);
      g.sampleBusy = false;
      g.nextSample = _sample(millis: 16000, total: 400, idle: 80);
      await c.refreshMetrics();
      expect(c.summary!.rxPerSecond, 20480);
      expect(c.sampleDelayed, false);
    } finally {
      await _close(tester, terminal, c);
    }
  });

  testWidgets('a reply from before focus loss cannot seed the next interval', (
    tester,
  ) async {
    final (terminal, c, g) = await _fixture();
    try {
      await c.configure(metrics: true, processes: false);
      c.setActive(true);
      final pending = g.waiting = Completer<String>();
      final old = c.refreshMetrics();
      c.setActive(false);
      c.setActive(true);
      g.waiting = null;
      pending.complete(_sample());
      await old;
      expect(c.summary, isNull);
      await tester.pump(Duration.zero);
      await tester.pump();
      expect(c.summary, isNotNull);
      expect(c.summary!.cpu, isNull);
    } finally {
      await _close(tester, terminal, c);
    }
  });

  test('adjacent monotonic samples calculate rates and refuse boot changes, resets and stale intervals', () {
    final a = RemoteResourceSample.parse(_sample());
    final b = RemoteResourceSample.parse(
      _sample(millis: 6000, total: 200, idle: 40),
    );
    final summary = RemoteResourceSummary(b, a);
    expect(summary.cpu, 80);
    expect(summary.rxPerSecond, 20480);
    expect(
      RemoteResourceSummary(
        RemoteResourceSample.parse(_sample(millis: 50000)),
        a,
      ).cpu,
      isNull,
    );
    expect(
      RemoteResourceSummary(
        RemoteResourceSample.parse(_sample(millis: 6000, total: 50, idle: 10)),
        a,
      ).cpu,
      isNull,
    );
    expect(
      RemoteResourceSummary(
        RemoteResourceSample.parse(
          _sample(millis: 6000, boot: 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
        ),
        a,
      ).cpu,
      isNull,
    );
    expect(
      () => RemoteResourceSample.parse(_sample(total: 1, idle: 2)),
      throwsFormatException,
    );
  });
  test('a point a refresh cannot recompute keeps its last value', () {
    final a = RemoteResourceSample.parse(_sample());
    final b = RemoteResourceSample.parse(
      _sample(millis: 6000, total: 200, idle: 40),
    );
    final good = RemoteResourceSummary(b, a);
    expect(good.carried, false);
    expect(good.availabilityDetails, isEmpty);
    // Receive counter reset while CPU and the send counter keep counting:
    // only that one point falls back to the previous value.
    final c = RemoteResourceSample.parse(
      _sample(millis: 11000, total: 300, idle: 60, rx: 1024),
    );
    final reset = RemoteResourceSummary(c, b, lastKnown: good);
    expect(reset.cpu, 80);
    expect(reset.txPerSecond, 10240);
    expect(reset.rxPerSecond, good.rxPerSecond);
    expect(reset.carried, true);
    expect(reset.availabilityDetails, contains('远端接收计数已重置'));
    expect(reset.availabilityDetails, contains('未更新的点位显示上次采样值'));
    expect(reset.label, contains('收↓20.0KiB/s 发↑10.0KiB/s'));
    // A reboot, a stale interval and an empty default route keep every value
    // obtained before instead of showing "—" for the whole line.
    for (final next in [
      RemoteResourceSample.parse(
        _sample(millis: 16000, boot: 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa'),
      ),
      RemoteResourceSample.parse(_sample(millis: 60000, total: 400, idle: 80)),
      RemoteResourceSample.parse(
        _sample(millis: 16000, total: 400, idle: 80, network: ''),
      ),
    ]) {
      final carried = RemoteResourceSummary(next, c, lastKnown: reset);
      expect(carried.cpu, 80);
      expect(carried.rxPerSecond, good.rxPerSecond);
      expect(carried.txPerSecond, 10240);
      expect(carried.label, isNot(contains('—')));
    }
    // Never obtained on this connection: the point stays unknown.
    final fresh = RemoteResourceSummary(a, null);
    expect(fresh.cpu, isNull);
    expect(fresh.rxPerSecond, isNull);
    expect(fresh.txPerSecond, isNull);
    expect(fresh.carried, false);
    expect(fresh.label, contains('收↓— 发↑—'));
    // A CPU counter reset alone carries only CPU.
    final cpuReset = RemoteResourceSummary(
      RemoteResourceSample.parse(
        _sample(millis: 11000, total: 50, idle: 10, rx: 400_000, tx: 200_000),
      ),
      b,
      lastKnown: good,
    );
    expect(cpuReset.cpu, 80);
    expect(cpuReset.rxPerSecond, (400_000 - 204_800) * 1000 / 5000);
    expect(cpuReset.availabilityDetails, contains('CPU 计数未更新或已重置'));
  });
  testWidgets(
    'controller carries last values across refreshes and focus, not across consent',
    (tester) async {
      final (terminal, c, g) = await _fixture();
      try {
        await c.configure(metrics: true, processes: false);
        await c.refreshMetrics();
        g.nextSample = _sample(millis: 6000, total: 200, idle: 40);
        await c.refreshMetrics();
        expect(c.summary!.cpu, 80);
        expect(c.summary!.carried, false);
        // Receive counter reset: CPU and send stay live, receive keeps its
        // previous rate instead of dropping to "—".
        g.nextSample = _sample(millis: 11000, total: 300, idle: 60, rx: 1024);
        await c.refreshMetrics();
        expect(c.summary!.cpu, 80);
        expect(c.summary!.txPerSecond, 10240);
        expect(c.summary!.rxPerSecond, 20480);
        expect(c.summary!.label, isNot(contains('—')));
        expect(c.summary!.availabilityDetails, contains('未更新的点位显示上次采样值'));
        // Returning from the background has no adjacent sample: memory and
        // disk refresh, the rates show the last values until the next sample.
        c.setActive(false);
        c.setActive(true);
        g.nextSample = _sample(millis: 60000, total: 500, idle: 100, rx: 1024);
        await c.refreshMetrics();
        expect(c.summary!.cpu, 80);
        expect(c.summary!.rxPerSecond, 20480);
        expect(c.summary!.availabilityDetails, contains('等待第二个资源样本'));
        // Two adjacent samples again: every point is live (the idle receive
        // counter is a real 0, not a carried value) and nothing is carried.
        g.nextSample = _sample(millis: 65000, total: 600, idle: 120, rx: 1024);
        await c.refreshMetrics();
        expect(c.summary!.cpu, 80);
        expect(c.summary!.txPerSecond, 10240);
        expect(c.summary!.rxPerSecond, 0);
        expect(c.summary!.carried, false);
        expect(c.summary!.availabilityDetails, isEmpty);
        // A new consent round never shows the previous round's numbers.
        await c.configure(metrics: true, processes: false);
        expect(c.summary, isNull);
        g.nextSample = _sample(millis: 70000, total: 700, idle: 140, rx: 1024);
        await c.refreshMetrics();
        expect(c.summary!.cpu, isNull);
        expect(c.summary!.rxPerSecond, isNull);
        expect(c.summary!.txPerSecond, isNull);
        expect(c.summary!.carried, false);
      } finally {
        await _close(tester, terminal, c);
      }
    },
  );
  testWidgets(
    'no startup request or timer; only enabled focused sampling runs and leaving focus stops it',
    (tester) async {
      final (terminal, c, g) = await _fixture();
      c.setActive(true);
      await tester.pump(const Duration(seconds: 20));
      expect(g.samples, 0);
      expect(g.configurations, isEmpty);
      c.setActive(false);
      await c.configure(metrics: true, processes: false);
      await tester.pump(const Duration(seconds: 20));
      expect(g.samples, 0);
      c.setActive(true);
      // Explicitly advance the fake event clock: a duration-less pump only
      // drains microtasks and does not execute the zero-delay sampling timer.
      await tester.pump(Duration.zero);
      await tester.pump();
      expect(g.samples, 1);
      expect(c.summary, isNotNull);
      c.setActive(false);
      await tester.pump(const Duration(seconds: 20));
      expect(g.samples, 1);
      expect((terminal.backend as FakeBackend).texts, isEmpty);
      await _close(tester, terminal, c);
    },
  );
  testWidgets(
    'revocation cancels publication of a late sample without waiting for that request to finish',
    (tester) async {
      final (terminal, c, g) = await _fixture();
      await c.configure(metrics: true, processes: false);
      g.waiting = Completer<String>();
      final work = c.refreshMetrics();
      await tester.pump();
      await c.configure(metrics: false, processes: false);
      expect(g.configurations.last, (terminal.id, 7, false, false));
      g.waiting!.complete(_sample());
      await work;
      expect(c.summary, isNull);
      expect(c.metrics, false);
      await _close(tester, terminal, c);
    },
  );
  testWidgets(
    'unknown signal consumes original list, cannot replay, and new generation clears all local consent',
    (tester) async {
      final (terminal, c, g) = await _fixture();
      await c.configure(metrics: false, processes: true);
      // compute performs real isolate work; let the test binding run it.
      await tester.runAsync(c.refreshProcesses);
      final list = c.processList!;
      g.failSignal = true;
      await expectLater(
        c.terminate(list, list.processes.single),
        throwsStateError,
      );
      expect(c.processList, isNull);
      expect(c.result, contains('可能已经发送'));
      await expectLater(
        c.terminate(list, list.processes.single),
        throwsStateError,
      );
      expect(g.signals, 1);
      terminal.generation = 8;
      terminal.report(StateError('synthetic lifecycle change'));
      expect(c.processesAllowed, false);
      await _close(tester, terminal, c);
    },
  );
  testWidgets(
    'small scaled consent dialog stays scrollable and closing never starts a probe',
    (tester) async {
      tester.view.physicalSize = const Size(720, 540);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final (terminal, c, g) = await _fixture();
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(1.5)),
              child: Scaffold(
                body: Center(
                  child: RemoteInspectionPanel(
                    controller: c,
                    label: 'Synthetic host',
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(g.configurations, isEmpty);
      expect(g.samples, 0);
      expect(g.lists, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await _close(tester, terminal, c);
    },
  );
  testWidgets(
    'process action requires separate explicit confirmation and cancel sends no signal',
    (tester) async {
      final (terminal, c, g) = await _fixture();
      await c.configure(metrics: false, processes: true);
      await tester.runAsync(c.refreshProcesses);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RemoteInspectionPanel(controller: c, label: 'Synthetic host'),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final end = find.text('结束…');
      await tester.ensureVisible(end);
      await tester.tap(end);
      await tester.pumpAndSettle();
      expect(g.signals, 0);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(g.signals, 0);
      await tester.ensureVisible(end);
      await tester.tap(end);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('remote-process-confirm')));
      await tester.pumpAndSettle();
      expect(g.signals, 1);
      expect(c.result, contains('不代表进程已退出'));
      await tester.pumpWidget(const SizedBox());
      await _close(tester, terminal, c);
    },
  );
}
