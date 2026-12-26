import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../src/rust/api.dart' as rust;
import '../app_notice.dart' show appMessage;
import '../terminal/controller.dart';

abstract interface class ResourceBarPreference {
  Future<bool> load();
  Future<void> save(bool enabled);
}

class NativeResourceBarPreference implements ResourceBarPreference {
  NativeResourceBarPreference(this.scope, this.host);
  final String scope, host;
  @override
  Future<bool> load() =>
      rust.loadResourceBarPreference(scope: scope, host: host);
  @override
  Future<void> save(bool enabled) => rust.saveResourceBarPreference(
    scope: scope,
    host: host,
    enabled: enabled,
  );
}

class InspectionSource {
  const InspectionSource(this.id, this.generation);
  final int id, generation;
}

abstract interface class RemoteInspectionGateway {
  Future<void> configure(InspectionSource source, bool metrics, bool processes);
  Future<String> sample(InspectionSource source);
  Future<String> processes(InspectionSource source);
  Future<void> terminate(InspectionSource source, String revision, int pid);
}

class NativeRemoteInspectionGateway implements RemoteInspectionGateway {
  const NativeRemoteInspectionGateway();
  @override
  Future<void> configure(InspectionSource s, bool metrics, bool processes) =>
      rust.configureRemoteInspection(
        id: s.id,
        generation: s.generation,
        metrics: metrics,
        processes: processes,
      );
  @override
  Future<String> sample(InspectionSource s) =>
      rust.sampleRemoteResources(id: s.id, generation: s.generation);
  @override
  Future<String> processes(InspectionSource s) =>
      rust.listRemoteProcesses(id: s.id, generation: s.generation);
  @override
  Future<void> terminate(InspectionSource s, String revision, int pid) =>
      rust.terminateRemoteProcess(
        id: s.id,
        generation: s.generation,
        revision: revision,
        pid: pid,
        confirmed: true,
      );
}

int _number(Map<String, dynamic> value, String key) {
  final n = value[key];
  if (n is! int || n < 0 || n > 0x7fffffffffffffff) {
    throw const FormatException('远端资源数据格式无效');
  }
  return n;
}

Map<String, dynamic> _document(
  String raw,
  Set<String> keys, {
  Set<String> optional = const {},
}) {
  if (raw.length > 256 * 1024) throw const FormatException('远端检查数据超过容量');
  final v = jsonDecode(raw) as Map<String, dynamic>;
  if (!keys.every(v.containsKey) ||
      !v.keys.every((key) => keys.contains(key) || optional.contains(key)) ||
      v['version'] != 1 ||
      v['boot'] is! String ||
      !RegExp(r'^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$')
          .hasMatch(v['boot'] as String)) {
    throw const FormatException('远端检查数据版本或字段无效');
  }
  return v;
}

class RemoteResourceSample {
  RemoteResourceSample._(
    this.boot,
    this.millis,
    this.cpuTotal,
    this.cpuIdle,
    this.cpuIoWait,
    this.memoryTotal,
    this.memoryAvailable,
    this.diskTotal,
    this.diskAvailable,
    this.rx,
    this.tx,
    this.network,
  );
  final String boot, network;
  final int? cpuIoWait;
  final int millis,
      cpuTotal,
      cpuIdle,
      memoryTotal,
      memoryAvailable,
      diskTotal,
      diskAvailable,
      rx,
      tx;
  factory RemoteResourceSample.parse(String raw) {
    final v = _document(
      raw,
      {
        'version',
        'boot',
        'millis',
        'cpu_total',
        'cpu_idle',
        'memory_total',
        'memory_available',
        'disk_total',
        'disk_available',
        'rx',
        'tx',
      },
      optional: const {'network', 'cpu_iowait'},
    );
    final s = RemoteResourceSample._(
      v['boot'] as String,
      _number(v, 'millis'),
      _number(v, 'cpu_total'),
      _number(v, 'cpu_idle'),
      v.containsKey('cpu_iowait') ? _number(v, 'cpu_iowait') : null,
      _number(v, 'memory_total'),
      _number(v, 'memory_available'),
      _number(v, 'disk_total'),
      _number(v, 'disk_available'),
      _number(v, 'rx'),
      _number(v, 'tx'),
      v['network'] == null && !v.containsKey('network')
          ? 'legacy'
          : v['network'] as String,
    );
    if (s.network.length > 2048 ||
        !RegExp(r'^[a-zA-Z0-9_.:,\-]*$').hasMatch(s.network) ||
        s.cpuIdle > s.cpuTotal ||
        (s.cpuIoWait ?? 0) > s.cpuIdle ||
        s.memoryTotal == 0 ||
        s.memoryAvailable > s.memoryTotal ||
        s.diskTotal == 0 ||
        s.diskAvailable > s.diskTotal) {
      throw const FormatException('远端资源计数无效');
    }
    return s;
  }
}

/// Rates of one refresh. A point this refresh cannot recompute (counter
/// reset, reboot, interval outside 1–30 s, default route change) keeps the
/// last value ever obtained on this connection from [lastKnown]; only a
/// point never obtained shows "—". [previous] stays the adjacent sample
/// that rates are calculated from.
class RemoteResourceSummary {
  RemoteResourceSummary(
    this.sample,
    RemoteResourceSample? previous, {
    RemoteResourceSummary? lastKnown,
  }) {
    if (previous == null || previous.boot != sample.boot) {
      _missing.add(previous == null ? '等待第二个资源样本' : '远端已重启，等待新基准');
      _carry(lastKnown, cpu: true, network: true);
      return;
    }
    final elapsed = sample.millis - previous.millis;
    if (elapsed < 1000 || elapsed > 30000) {
      _missing.add('采样间隔超出 1–30 秒，等待下一个样本');
      _carry(lastKnown, cpu: true, network: true);
      return;
    }
    // Linux can recalculate iowait downwards while the CPU remains healthy.
    // Discard negative wait ticks from both deltas. Positive wait stays idle.
    final waitCorrection =
        sample.cpuIoWait != null && previous.cpuIoWait != null
        ? math.max(0, previous.cpuIoWait! - sample.cpuIoWait!)
        : 0;
    final total = sample.cpuTotal - previous.cpuTotal + waitCorrection;
    final idle = sample.cpuIdle - previous.cpuIdle + waitCorrection;
    if (total > 0 && idle >= 0 && idle <= total) {
      cpu = 100 * (total - idle) / total;
    } else {
      _missing.add('CPU 计数未更新或已重置');
      _carry(lastKnown, cpu: true);
    }
    if (sample.network.isEmpty) {
      _missing.add('远端没有可读取的默认出口计数器');
      _carry(lastKnown, network: true);
      return;
    }
    if (sample.network != previous.network) {
      _missing.add('默认出口已变化或恢复，等待下一次流量采样');
      _carry(lastKnown, network: true);
      return;
    }
    if (sample.rx >= previous.rx) {
      rxPerSecond = (sample.rx - previous.rx) * 1000 / elapsed;
    } else {
      _missing.add('远端接收计数已重置');
      if (lastKnown?.rxPerSecond case final value?) {
        rxPerSecond = value;
        _carried = true;
      }
    }
    if (sample.tx >= previous.tx) {
      txPerSecond = (sample.tx - previous.tx) * 1000 / elapsed;
    } else {
      _missing.add('远端发送计数已重置');
      if (lastKnown?.txPerSecond case final value?) {
        txPerSecond = value;
        _carried = true;
      }
    }
  }

  /// Keeps the points this refresh could not recompute; a point with no
  /// earlier value on this connection stays unknown ("—").
  void _carry(
    RemoteResourceSummary? lastKnown, {
    bool cpu = false,
    bool network = false,
  }) {
    if (lastKnown == null) return;
    if (lastKnown.cpu case final value? when cpu) {
      this.cpu = value;
      _carried = true;
    }
    if (lastKnown.rxPerSecond case final value? when network) {
      rxPerSecond = value;
      _carried = true;
    }
    if (lastKnown.txPerSecond case final value? when network) {
      txPerSecond = value;
      _carried = true;
    }
  }

  final RemoteResourceSample sample;
  final _missing = <String>[];
  bool _carried = false;

  /// Whether at least one displayed point is a carried earlier value.
  bool get carried => _carried;
  String get availabilityDetails =>
      [..._missing, if (_carried) '未更新的点位显示上次采样值'].join('\n');
  double? cpu, rxPerSecond, txPerSecond;
  String get label =>
      'CPU ${cpu == null ? '—' : '${cpu!.toStringAsFixed(0)}%'} · '
      '内存 ${((sample.memoryTotal - sample.memoryAvailable) * 100 / sample.memoryTotal).toStringAsFixed(0)}% · '
      '根盘 ${((sample.diskTotal - sample.diskAvailable) * 100 / sample.diskTotal).toStringAsFixed(0)}% · '
      '收↓${_rate(rxPerSecond)} 发↑${_rate(txPerSecond)}';
  static String _rate(double? n) => n == null
      ? '—'
      : n >= 1048576
      ? '${(n / 1048576).toStringAsFixed(1)}MiB/s'
      : '${(n / 1024).toStringAsFixed(1)}KiB/s';
}

class RemoteProcess {
  const RemoteProcess(
    this.pid,
    this.name,
    this.state,
    this.start,
    this.ticks,
    this.rss,
    this.uid,
  );
  final int pid, start, ticks, rss, uid;
  final String name, state;
}

class RemoteProcessList {
  RemoteProcessList(
    this.revision,
    List<RemoteProcess> processes,
    this.truncated,
    this.skipped,
    this.canSignal,
  ) : processes = List.unmodifiable(processes);
  final String revision;
  final List<RemoteProcess> processes;
  final bool truncated, canSignal;
  final int skipped;
  factory RemoteProcessList.parse(String raw) {
    final v = _document(raw, {
      'version',
      'boot',
      'revision',
      'processes',
      'truncated',
      'skipped',
      'can_signal',
    });
    final revision = v['revision'] as String;
    final rows = v['processes'] as List;
    final skipped = _number(v, 'skipped');
    if (!RegExp(r'^\d{1,20}-\d{1,20}$').hasMatch(revision) ||
        rows.length > 512 ||
        skipped > 4096) {
      throw const FormatException('远端进程列表超过容量或修订无效');
    }
    final ids = <int>{};
    final processes = <RemoteProcess>[];
    for (final row in rows.cast<Map<String, dynamic>>()) {
      final pid = _number(row, 'pid'), start = _number(row, 'start');
      final name = row['name'] as String, state = row['state'] as String;
      if (row.length != 7 ||
          !row.keys.every(
            {'pid', 'name', 'state', 'start', 'ticks', 'rss', 'uid'}.contains,
          ) ||
          pid == 0 ||
          pid > 0xffffffff ||
          !ids.add(pid) ||
          name.length > 256 ||
          name.runes.any(
            (n) =>
                n < 32 ||
                n >= 127 && n <= 159 ||
                n >= 0x202a && n <= 0x202e ||
                n >= 0x2066 && n <= 0x2069,
          ) ||
          !RegExp(r'^[RSDZTtXxKWPI]$').hasMatch(state)) {
        throw const FormatException('远端进程元数据无效');
      }
      processes.add(
        RemoteProcess(
          pid,
          name,
          state,
          start,
          _number(row, 'ticks'),
          _number(row, 'rss'),
          _number(row, 'uid'),
        ),
      );
    }
    return RemoteProcessList(
      revision,
      processes,
      v['truncated'] as bool,
      skipped,
      v['can_signal'] as bool,
    );
  }
}

RemoteProcessList _parseProcesses(String raw) => RemoteProcessList.parse(raw);

/// Session-owned, never widget-owned. No requests until explicit configure ACK;
/// only the focused foreground status view arms one delayed five-second sample.
class RemoteInspectionController extends ChangeNotifier {
  RemoteInspectionController(
    this.terminal, {
    this.gateway = const NativeRemoteInspectionGateway(),
    this.interval = const Duration(seconds: 5),
    this.preference,
  }) {
    terminal.addListener(_sessionChanged);
    _preferenceWork = _loadPreference();
  }
  final TerminalController terminal;
  final RemoteInspectionGateway gateway;
  final Duration interval;
  final ResourceBarPreference? preference;
  late final Future<void> _preferenceWork;
  bool _desiredMetrics = false;
  int? _restoreTriedGeneration;
  Future<void> ready() async {
    await _preferenceWork;
    await _configuration;
  }

  Future<void> _loadPreference() async {
    if (preference == null) return;
    try {
      _desiredMetrics = await preference!.load();
      if (!_disposed && !_closing) _maybeRestore();
    } catch (_) {
      if (!_disposed && !_closing) {
        error = '资源栏偏好读取失败；请手动启用或重试。';
        _notify();
      }
    }
  }

  void _maybeRestore() {
    if (!_desiredMetrics ||
        _disposed ||
        _closing ||
        !terminal.connected ||
        _source != null ||
        _configuration != null ||
        _restoreTriedGeneration == terminal.generation) {
      return;
    }
    _restoreTriedGeneration = terminal.generation;
    unawaited(
      configure(
        metrics: true,
        processes: false,
        persist: false,
      ).catchError((Object _) {}),
    );
  }

  InspectionSource? _source;
  bool metrics = false, processesAllowed = false, active = false;
  bool _closing = false, _disposed = false;
  int _epoch = 0;
  int _activityEpoch = 0;
  // Consecutive native Busy refusals (the bounded inspection channel is still
  // owned). Each one doubles the next poll delay up to 60s; past the limit the
  // controller stops polling with an explicit reconnect hint instead of
  // silently retrying at the base period forever.
  int _busyStreak = 0;
  static const int _busyStreakLimit = 5;
  static const int _busyDelayCapMs = 60000;
  Timer? _timer;
  Future<void>? _work, _configuration;
  RemoteResourceSummary? summary;

  /// Latest value of every point obtained on this connection generation
  /// under the current consent; a refresh that cannot recompute one point
  /// shows its last value instead of "—". Never carried across a session
  /// change, a new consent round or shutdown.
  RemoteResourceSummary? _lastKnown;
  bool _sampleDelayed = false;
  bool get sampleDelayed => _sampleDelayed && summary != null;
  RemoteProcessList? processList;
  String? error, result;
  bool get busy => _work != null || _configuration != null;
  bool _current(InspectionSource s) =>
      !_disposed &&
      terminal.connected &&
      terminal.id == s.id &&
      terminal.generation == s.generation;
  InspectionSource _capture() {
    if (_closing || _disposed || !terminal.connected || terminal.id == null) {
      throw StateError('原终端未连接或正在关闭');
    }
    return InspectionSource(terminal.id!, terminal.generation);
  }

  void _sessionChanged() {
    final s = _source;
    if (s == null) {
      _maybeRestore();
      return;
    }
    if (_current(s)) return;
    ++_epoch;
    _timer?.cancel();
    _timer = null;
    _source = null;
    metrics = false;
    processesAllowed = false;
    _busyStreak = 0;
    _sampleDelayed = false;
    summary = null;
    _lastKnown = null;
    processList = null;
    result = null;
    error = '原终端已断开；进程授权已清除。';
    _notify();
    _maybeRestore();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void setActive(bool value) {
    if (active == value || _disposed) return;
    active = value;
    ++_activityEpoch;
    // Never carry a rate interval across time spent in the background.
    _sampleDelayed = false;
    summary = null;
    _timer?.cancel();
    _timer = null;
    if (value) _schedule(immediate: true);
  }

  void _schedule({bool immediate = false}) {
    _timer?.cancel();
    _timer = null;
    if (_closing ||
        _disposed ||
        !active ||
        !metrics ||
        busy ||
        error != null ||
        _source == null ||
        !_current(_source!)) {
      return;
    }
    // Exponential backoff on consecutive Busy refusals: base period, then
    // doubled each refusal, capped at 60s.
    final delay = immediate
        ? Duration.zero
        : (_busyStreak == 0
              ? interval
              : Duration(
                  milliseconds: math.min(
                    interval.inMilliseconds << math.min(_busyStreak, 6),
                    _busyDelayCapMs,
                  ),
                ));
    _timer = Timer(delay, () {
      _timer = null;
      unawaited(refreshMetrics().catchError((Object _) {}));
    });
  }

  Future<void> configure({
    required bool metrics,
    required bool processes,
    bool persist = true,
  }) {
    final source = _capture();
    if (_configuration != null) return Future.error(StateError('正在修改原终端检查授权'));
    final done = Completer<void>();
    _configuration = done.future;
    final epoch = ++_epoch;
    _timer?.cancel();
    _timer = null;
    // Hide stale local data before any await; backend cancellation runs without
    // waiting for an in-flight sample/list so it can actually revoke that work.
    this.metrics = false;
    processesAllowed = false;
    _sampleDelayed = false;
    summary = null;
    _lastKnown = null;
    processList = null;
    result = null;
    error = null;
    _source = source;
    _notify();
    unawaited(() async {
      try {
        if (persist) await _preferenceWork;
        if (!_current(source) || _closing) throw StateError('原终端已改变，未修改资源授权');
        await gateway.configure(source, metrics, processes);
        if (_current(source) && epoch == _epoch && !_closing) {
          this.metrics = metrics;
          processesAllowed = processes;
          // A fresh consent round starts a clean polling cadence.
          _busyStreak = 0;
          if (persist) {
            await preference?.save(metrics);
            _desiredMetrics = metrics;
          }
        }
        done.complete();
      } catch (e, stack) {
        if (_current(source) && epoch == _epoch) {
          error = '远端检查或偏好保存未获确认，请检查当前开关后重试。';
        }
        done.completeError(e, stack);
      } finally {
        _configuration = null;
        _notify();
        _schedule(immediate: true);
      }
    }());
    return done.future;
  }

  Future<void> _run(
    Future<void> Function(InspectionSource, int) action, {
    bool Function()? currentActivity,
  }) {
    if (busy) return Future.error(StateError('原终端远端检查正在处理'));
    final source = _capture();
    if (_source?.id != source.id || _source?.generation != source.generation) {
      return Future.error(StateError('请重新启用原终端远端检查'));
    }
    final epoch = _epoch;
    final done = Completer<void>();
    _work = done.future;
    _timer?.cancel();
    _timer = null;
    error = null;
    result = null;
    _notify();
    unawaited(() async {
      try {
        await action(source, epoch);
        if (_accept(source, epoch) && (currentActivity?.call() ?? true)) {
          _busyStreak = 0;
        }
        done.complete();
      } catch (e, stack) {
        if (_accept(source, epoch) && (currentActivity?.call() ?? true)) {
          // tmux metadata and resource requests share a bounded native channel.
          // Busy is a definite refusal before execution, never an unknown ACK:
          // back off exponentially instead of a fixed-period silent retry, and
          // degrade to an explicit reconnect hint once the channel stays owned.
          // A sample that overran its deadline (unconfirmed) or met the parked
          // inspector (not released) is the same family: the native side keeps
          // watching the channel and clears itself once the peer retires it,
          // and only a further sample can prove that. Stopping here would
          // leave the resource bar dead until a reconnect, so these back off
          // like Busy instead of halting for good.
          if (_channelPending(appMessage(e))) {
            _busyStreak += 1;
            if (currentActivity != null) _sampleDelayed = true;
            if (_busyStreak >= _busyStreakLimit) {
              error = '远端检查通道未释放，建议重连会话';
            }
          } else {
            _busyStreak = 0;
            error = '资源采样失败，已暂停；请检查连接、procfs 和 Python 3。';
          }
        }
        done.completeError(e, stack);
      } finally {
        _work = null;
        _notify();
        _schedule(immediate: currentActivity?.call() == false);
      }
    }());
    return done.future;
  }

  /// The native channel is still owned or not yet retired by the peer; the
  /// request was refused or unconfirmed and a later one may succeed.
  static bool _channelPending(String message) =>
      message == '远端检查正在处理或等待旧通道结束；未开始新请求' ||
      message == '远端检查已取消或超时；原 SSH 不会自动重连，结束进程结果可能未确认' ||
      message == '远端检查通道未释放；已暂停检查，建议重连会话后重试';

  bool _accept(InspectionSource s, int epoch) =>
      !_closing && epoch == _epoch && _current(s);
  Future<void> refreshMetrics() {
    if (!metrics) return Future.error(StateError('尚未启用资源检查'));
    final activity = _activityEpoch;
    bool currentActivity() => activity == _activityEpoch;
    return _run((s, epoch) async {
      final sample = RemoteResourceSample.parse(await gateway.sample(s));
      if (_accept(s, epoch) && currentActivity()) {
        // Rates use the adjacent sample only; the last value of a point
        // this refresh cannot compute survives from the previous summary.
        summary = RemoteResourceSummary(
          sample,
          summary?.sample,
          lastKnown: _lastKnown,
        );
        _lastKnown = summary;
        _sampleDelayed = false;
      }
    }, currentActivity: currentActivity);
  }

  Future<void> refreshProcesses() {
    if (!processesAllowed) return Future.error(StateError('尚未授权读取进程列表'));
    return _run((s, epoch) async {
      final value = await compute(_parseProcesses, await gateway.processes(s));
      if (_accept(s, epoch)) processList = value;
    });
  }

  Future<void> terminate(RemoteProcessList original, RemoteProcess process) {
    if (!processesAllowed ||
        !identical(processList, original) ||
        !original.canSignal ||
        !original.processes.contains(process) ||
        (process.pid <= 1 || process.start == 0)) {
      return Future.error(StateError('原进程列表已改变，请刷新后重新确认'));
    }
    return _run((s, epoch) async {
      // Consumed even on unknown response. Never automatically replay a signal.
      processList = null;
      try {
        await gateway.terminate(s, original.revision, process.pid);
        if (_accept(s, epoch)) result = '远端内核已接受 SIGTERM；不代表进程已退出，请按需刷新列表。';
      } catch (_) {
        if (_accept(s, epoch)) result = '结束进程结果未确认，可能已经发送；请刷新列表，不要盲目重复。';
        rethrow;
      }
    });
  }

  Future<void> shutdown() async {
    if (_disposed) return;
    _closing = true;
    await _preferenceWork;
    ++_epoch;
    _timer?.cancel();
    _timer = null;
    metrics = false;
    processesAllowed = false;
    summary = null;
    _lastKnown = null;
    processList = null;
    final configuration = _configuration;
    if (configuration != null) {
      try {
        await configuration;
      } catch (_) {
        /* Revoke current consent below. */
      }
    }
    final source = _source;
    try {
      if (source != null && _current(source)) {
        await gateway.configure(source, false, false);
      }
    } finally {
      // RPC work is cancelled by consent revocation or original Root teardown.
      final work = _work;
      if (work != null) {
        try {
          await work;
        } catch (_) {
          /* Original caller receives failure. */
        }
      }
    }
  }

  void resumeAfterCancelledShutdown() {
    if (!_disposed) _closing = false;
  }

  @override
  void dispose() {
    _disposed = true;
    ++_epoch;
    _timer?.cancel();
    terminal.removeListener(_sessionChanged);
    super.dispose();
  }
}
