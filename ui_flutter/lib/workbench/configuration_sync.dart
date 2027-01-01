import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;

import '../src/rust/api.dart' as rust;
import 'configuration_sync_reference_model.dart';

const _summaryCountKeys = [
  'conflicts',
  'incoming_winners',
  'deleted',
  'sensitive_changes',
  'incoming_deletions',
  'credential_changes',
];

class SyncReview {
  SyncReview(Map<String, dynamic> value)
    : token = value['token'] as String,
      endpoint = value['endpoint'] as String,
      collection = value['collection'] as String,
      uploads = value['uploads'] as bool,
      references = value['references'] as bool? ?? false,
      divergedUnits = List.unmodifiable(
        ((value['summary'] as Map<String, dynamic>)['diverged'] as List?)
                ?.cast<String>() ??
            const [],
      ),
      counts = Map.unmodifiable({
        for (final key in _summaryCountKeys)
          key: (value['summary'] as Map<String, dynamic>)[key] as int,
      }) {
    if (token.isEmpty ||
        !RegExp(r'^[a-f0-9]{32}$').hasMatch(collection) ||
        counts.length != _summaryCountKeys.length ||
        !counts.keys.toSet().containsAll(_summaryCountKeys) ||
        counts.values.any((n) => n < 0 || n > 24000) ||
        divergedUnits.any((id) => id.isEmpty || id.length > 256)) {
      throw const FormatException('同步审阅元数据无效');
    }
    final uri = Uri.tryParse(endpoint);
    if (uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw const FormatException('同步审阅目标无效');
    }
  }
  final String token, endpoint, collection;
  final bool uploads, references;
  final List<String> divergedUnits;
  final Map<String, int> counts;

  /// Units modified on both sides since the shared baseline need one explicit
  /// whole-direction choice before anything may be published or applied.
  bool get needsDirection => divergedUnits.isNotEmpty;
  bool get needsConsent => references || needsDirection;
}

/// The structured, non-secret reason of a failed operation (the Rust
/// `Detail`): which check rejected the exchange and, for a cloud object that
/// did not open, its size and byte-shape class. Fixed words and counts only —
/// never a host, address, credential or record body.
class SyncFailureDetail {
  SyncFailureDetail(Map<String, dynamic> value)
    : stage = value['stage'] as String?,
      reason = value['reason'] as String?,
      objectBytes = value['object_bytes'] as int?,
      objectKind = value['object_kind'] as String? {
    if ((stage != null && stage!.isEmpty) ||
        (reason != null && reason!.isEmpty) ||
        (objectKind != null && objectKind!.isEmpty) ||
        (objectBytes != null && objectBytes! < 0)) {
      throw const FormatException('同步失败诊断无效');
    }
  }
  final String? stage, reason, objectKind;
  final int? objectBytes;

  /// The same `reason=… object=…` words as the run-log line, so the panel
  /// and an exported log can be correlated. Null without a reason or an
  /// object class (nothing to show).
  String? get summary {
    final parts = [
      if (reason != null) 'reason=$reason',
      if (objectKind != null) 'object=${objectBytes ?? 0}bytes/$objectKind',
    ];
    return parts.isEmpty ? null : parts.join(' ');
  }
}

/// The public summary of a failed native call: one static literal from the
/// Rust public-error boundary (never an inner payload). The sync panel shows
/// it verbatim as the result of the explicit cloud replacement.
class ConfigurationSyncPublicFailure implements Exception {
  const ConfigurationSyncPublicFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Result of the explicit "replace the cloud with this device's
/// configuration" action: the RPC's public words for a failure, or a local
/// confirmation of what the operation did.
class CloudReplaceOutcome {
  const CloudReplaceOutcome(this.message, {required this.failed});
  final String message;
  final bool failed;
}

class ConfigurationSyncState {
  ConfigurationSyncState(Map<String, dynamic> value)
    : owner = value['owner'] as String,
      scope = value['vault_scope'] as String,
      sequence = value['sequence'] as int,
      eligible = value['eligible'] as bool,
      operation = value['operation'] as String?,
      phase = value['phase'] as String,
      error = value['error'] as String?,
      detail = value['detail'] == null
          ? null
          : SyncFailureDetail(value['detail'] as Map<String, dynamic>),
      commits = value['commits'] as int,
      configurationUpdates = value['configuration_updates'] as int,
      remotePublished = value['remote_published'] as bool,
      writeUnknown = value['write_unknown'] as bool,
      authorizationUnknown = value['authorization_unknown'] as bool? ?? false,
      snapshots = List.unmodifiable(
        ((value['snapshots'] as List?) ?? const []).map(
          (v) => CloudConfigurationSnapshot(v as Map<String, dynamic>),
        ),
      ),
      review = value['review'] == null
          ? null
          : SyncReview(value['review'] as Map<String, dynamic>) {
    if (owner.isEmpty ||
        scope.isEmpty ||
        sequence < 0 ||
        commits < 0 ||
        configurationUpdates < 0 ||
        !{
          'idle',
          'reserved',
          'reading',
          'review',
          'references',
          'publishing',
          'applying',
          'committed',
          'cancelled',
          'failed',
        }.contains(phase) ||
        ({'review', 'references'}.contains(phase) &&
            (review == null || operation == null)) ||
        phase == 'references' && review?.references != true) {
      throw const FormatException('同步状态无效');
    }
  }
  final String owner, scope, phase;
  final String? operation, error;
  final SyncFailureDetail? detail;
  final int sequence, commits, configurationUpdates;
  final bool eligible, remotePublished, writeUnknown, authorizationUnknown;
  final SyncReview? review;
  final List<CloudConfigurationSnapshot> snapshots;
  bool get active => {
    'reserved',
    'reading',
    'review',
    'references',
    'publishing',
    'applying',
  }.contains(phase);
}

abstract interface class ConfigurationSyncGateway {
  Future<String> open();
  Stream<String> events(String owner);
  Future<String> status(String owner);
  Future<String> reserve(String owner);
  Future<String> prepare(String owner, String operation);
  Future<String> replaceCloud(String owner, String operation);
  Future<String> confirm(String owner, String operation, String review);
  Future<String> referenceChoices(
    String owner,
    String operation,
    String review,
  );
  Future<String> resolveReferences(
    String owner,
    String operation,
    String review,
    List<Map<String, String>> choices,
  );
  Future<String> resolveDirection(
    String owner,
    String operation,
    String review,
    String direction,
  );
  Future<void> cancel(String owner, String operation);
  Future<void> close(String owner);
  Future<int> loadCheckInterval();
  Future<void> saveCheckInterval(int minutes);
}

abstract interface class ConfigurationSyncSnapshotGateway {
  Future<String> prepareSnapshot(
    String owner,
    String operation,
    String snapshot,
  );
}

class CloudConfigurationSnapshot {
  CloudConfigurationSnapshot(Map<String, dynamic> value)
    : id = value['id'] as String,
      time = DateTime.fromMillisecondsSinceEpoch(value['unix_ms'] as int),
      hosts = value['hosts'] as int,
      bookmarks = value['bookmarks'] as int {
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(id) || hosts < 0 || bookmarks < 0) {
      throw const FormatException('云端历史无效');
    }
  }
  final String id;
  final DateTime time;
  final int hosts, bookmarks;
}

class NativeConfigurationSyncGateway
    implements ConfigurationSyncGateway, ConfigurationSyncSnapshotGateway {
  const NativeConfigurationSyncGateway();
  @override
  Future<String> prepareSnapshot(
    String owner,
    String operation,
    String snapshot,
  ) => rust.prepareConfigurationSyncSnapshot(
    owner: owner,
    operation: operation,
    snapshot: snapshot,
  );
  @override
  Future<String> open() => rust.openConfigurationSync();
  @override
  Stream<String> events(String owner) =>
      rust.watchConfigurationSync(owner: owner);
  @override
  Future<String> status(String owner) =>
      rust.configurationSyncStatus(owner: owner);
  @override
  Future<String> reserve(String owner) =>
      rust.reserveConfigurationSync(owner: owner);
  @override
  Future<String> prepare(String owner, String operation) =>
      rust.prepareConfigurationSync(owner: owner, operation: operation);
  @override
  Future<String> replaceCloud(String owner, String operation) async {
    try {
      return await rust.replaceConfigurationSyncCloud(
        owner: owner,
        operation: operation,
      );
    } on AnyhowException catch (e) {
      // The public-error boundary already reduced the failure to one static
      // allowlisted literal; it is the RPC's own public summary.
      throw ConfigurationSyncPublicFailure(e.message);
    }
  }

  @override
  Future<String> confirm(String owner, String operation, String review) =>
      rust.confirmConfigurationSync(
        owner: owner,
        operation: operation,
        review: review,
      );
  @override
  Future<String> referenceChoices(
    String owner,
    String operation,
    String review,
  ) => rust.configurationSyncReferenceChoices(
    owner: owner,
    operation: operation,
    review: review,
  );
  @override
  Future<String> resolveReferences(
    String owner,
    String operation,
    String review,
    List<Map<String, String>> choices,
  ) => rust.resolveConfigurationSyncReferences(
    owner: owner,
    operation: operation,
    review: review,
    choices: jsonEncode(choices),
  );
  @override
  Future<String> resolveDirection(
    String owner,
    String operation,
    String review,
    String direction,
  ) => rust.resolveConfigurationSyncDirection(
    owner: owner,
    operation: operation,
    review: review,
    direction: direction,
  );
  @override
  Future<void> cancel(String owner, String operation) =>
      rust.cancelConfigurationSync(owner: owner, operation: operation);
  @override
  Future<void> close(String owner) => rust.closeConfigurationSync(owner: owner);
  @override
  Future<int> loadCheckInterval() => rust.loadConfigurationSyncInterval();
  @override
  Future<void> saveCheckInterval(int minutes) =>
      rust.saveConfigurationSyncInterval(minutes: minutes);
}

/// Owned by the application, independent of a settings route or terminal view.
/// Local edit events only mark the device dirty — they never start an
/// exchange. Exchanges run on the user-configured check interval (default 10
/// minutes, 0 disables) or on an explicit manual sync. The periodic tick only
/// starts an exchange when eligible and idle; a pending review that needs
/// consent stops it and is never auto-confirmed. An unconfirmed cloud write
/// (writeUnknown) re-reads the remote state automatically after a short
/// backoff instead of waiting for a manual retry.
class ConfigurationSyncController extends ChangeNotifier {
  ConfigurationSyncController({
    this.gateway = const NativeConfigurationSyncGateway(),
    this.onCommitted,
  });
  final ConfigurationSyncGateway gateway;
  final Future<void> Function()? onCommitted;
  ConfigurationSyncState? state;
  String? error;
  String? _owner, _operation;
  StreamSubscription<String>? _subscription;
  Completer<void>? _streamDone;
  Future<void>? _starting, _work, _cancellation, _refresh, _shutdown;
  Timer? _checkTimer;
  Timer? _writeUnknownRetry;
  Timer? _backoffTimer;
  Completer<void>? _backoffDone;
  void _interruptBackoff() {
    _backoffTimer?.cancel();
    _backoffTimer = null;
    final done = _backoffDone;
    if (done != null && !done.isCompleted) done.complete();
  }

  Future<void> _backoff(int attempt) async {
    _interruptBackoff();
    final done = Completer<void>();
    _backoffDone = done;
    _backoffTimer = Timer(
      Duration(seconds: attempt * 2),
      () => done.complete(),
    );
    try {
      await done.future;
    } finally {
      _backoffTimer?.cancel();
      _backoffTimer = null;
      if (identical(_backoffDone, done)) _backoffDone = null;
    }
  }

  int _checkIntervalMinutes = 0;
  bool _checkIntervalLoaded = false;

  /// Minutes between periodic checks; 0 disables. Device-local, default 10.
  int get checkIntervalMinutes => _checkIntervalMinutes;
  bool get checkIntervalLoaded => _checkIntervalLoaded;

  /// Local edits happened but no exchange has picked them up yet. The next
  /// periodic check (or a manual sync) publishes them; nothing fires early.
  bool get pendingEdits => _pendingAuto;

  /// Whether the periodic check timer is armed right now. A disabled target
  /// never keeps it armed; enabling a target re-arms it.
  bool get checkTimerArmed => _checkTimer != null;
  bool _closing = false,
      _disposed = false,
      _pendingAuto = false,
      _faulted = false,
      _reloadWanted = false;
  bool _opening = false;
  int _editEpoch = 0, _commits = 0;
  bool historyRead = false;
  bool _retrying = false;
  bool get retrying => _retrying;

  /// Result of the last explicit "replace the cloud with this device's
  /// configuration" action (see [replaceCloud]); cleared by the next action
  /// or when the target is disabled.
  CloudReplaceOutcome? replaceOutcome;

  /// The replacement is offered only for a configured (eligible) target and
  /// runs only while idle — including the failed "无法读取云端配置" state it
  /// is the recovery for. An active exchange is cancelled through its own
  /// button first.
  bool get canReplaceCloud =>
      available && !busy && state?.eligible == true && state?.active != true;
  String? _dismissedFault;

  /// The identity of the fault currently surfacing: the typed failure code
  /// once the native side has failed, or the controller notice text before
  /// that. Keying dismissal by fault — instead of by state sequence — keeps a
  /// manually retried failure from re-popping the same banner over and over;
  /// a DIFFERENT fault still shows immediately.
  String? get _activeFault {
    final value = state;
    if (value == null) return null;
    if (value.writeUnknown) return 'write_unknown';
    if (value.phase == 'failed' && value.review == null) {
      return value.error ?? 'failed';
    }
    return error;
  }

  bool get noticeDismissed =>
      _dismissedFault != null && _dismissedFault == _activeFault;
  void dismissNotice() {
    _dismissedFault = _activeFault;
    error = null;
    _notify();
  }

  bool get busy => _work != null || _cancellation != null || _opening;
  bool get available => !_closing && !_disposed && !_faulted && _owner != null;
  bool get canRetryStart => !_closing && !_disposed && !busy && _owner == null;
  void _notify() {
    if (!_disposed) notifyListeners();
  }

  void _accept(String json) {
    final next = ConfigurationSyncState(
      jsonDecode(json) as Map<String, dynamic>,
    );
    if (_owner != next.owner ||
        state?.owner == next.owner && next.sequence < state!.sequence) {
      return;
    }
    if (state?.sequence == next.sequence && state?.owner == next.owner) return;
    final disabled = state?.eligible == true && !next.eligible;
    final enabled = state?.eligible != true && next.eligible;
    state = next;
    if (next.active) {
      _operation = next.operation;
    } else if (next.operation == _operation) {
      _operation = null;
    }
    // A committed exchange proves the previously dismissed fault is gone;
    // transient phases inside a running retry must NOT clear the dismissal,
    // or the same fault would re-pop the banner when that retry fails again.
    if (next.phase == 'committed') {
      _dismissedFault = null;
    }
    if (!next.eligible) {
      _pendingAuto = false;
      if (disabled) {
        // The disabled target owns nothing anymore: residual failure notices
        // must not keep a banner alive and the periodic timer must stop.
        error = null;
        replaceOutcome = null;
        _editEpoch++;
        _interruptBackoff();
        _checkTimer?.cancel();
        _checkTimer = null;
        _writeUnknownRetry?.cancel();
        _writeUnknownRetry = null;
        if (_operation != null) {
          unawaited(
            _cancelNative().catchError((Object _) {
              error = '同步停用后的取消尚未确认；不会启动新的同步请求。';
              _notify();
            }),
          );
        }
      }
    } else if (enabled) {
      // Re-enabling the target restores the periodic schedule from the
      // already-loaded device-local interval.
      _restartCheckTimer();
    }
    if (!next.active && next.writeUnknown && next.eligible) {
      // The last PUT result is unknown. Re-read the remote state after a
      // short backoff instead of asking for a manual retry; the exchange
      // protocol converges from a fresh verified read and never blindly
      // republishes the unconfirmed write.
      _armWriteUnknownRetry();
    } else if (!next.active && !next.writeUnknown) {
      _writeUnknownRetry?.cancel();
      _writeUnknownRetry = null;
    }
    if (next.configurationUpdates > _commits) {
      _commits = next.configurationUpdates;
      _reloadWanted = true;
      _refresh ??= () async {
        try {
          while (_reloadWanted && !_closing) {
            _reloadWanted = false;
            await onCommitted?.call();
          }
        } catch (_) {
          error = '同步已提交，但界面配置刷新失败；请重新载入，不要重复应用旧结果。';
        } finally {
          _refresh = null;
          _notify();
        }
      }();
    }
    _notify();
  }

  void _event(String json) {
    if (_closing || _disposed || _faulted) return;
    try {
      final value = jsonDecode(json) as Map<String, dynamic>;
      if (value['kind'] == 'state') {
        _accept(jsonEncode(value['value']));
        return;
      }
      if (value['kind'] == 'configurationEdited' &&
          value['owner'] == _owner &&
          value['vault_scope'] == state?.scope) {
        _editEpoch++;
        _interruptBackoff();
        // Only mark the device dirty. The exchange itself waits for the next
        // periodic check or an explicit manual sync — the check interval, not
        // the edit, decides when cloud traffic happens.
        _pendingAuto = true;
        if (_operation != null) {
          unawaited(
            _cancelNative().catchError((Object _) {
              error = '同步取消尚未确认';
              _notify();
            }),
          );
        }
        _notify();
      }
    } catch (_) {
      _faulted = true;
      error = '同步事件格式不支持，已停止自动同步；请重新打开配置库。';
      _pendingAuto = false;
      unawaited(_cancelNative().catchError((Object _) {}));
      _notify();
    }
  }

  Future<void> start() => _starting ??= () async {
    if (_closing || _disposed) return;
    _opening = true;
    _notify();
    try {
      final owner = await gateway.open();
      if (_closing || _disposed) {
        await gateway.close(owner);
        return;
      }
      _owner = owner;
      state = null;
      _commits = 0;
      _faulted = false;
      _streamDone = Completer<void>();
      _subscription = gateway
          .events(owner)
          .listen(
            _event,
            onError: (Object _) {
              _faulted = true;
              error = '同步状态通道中断；请重新打开配置库。';
              _pendingAuto = false;
              unawaited(_cancelNative().catchError((Object _) {}));
              _notify();
            },
            onDone: () {
              if (!(_streamDone?.isCompleted ?? true)) _streamDone!.complete();
            },
          );
      _accept(await gateway.status(owner));
    } catch (_) {
      error = '无法初始化同步状态；SSH 终端仍可使用。';
      final owner = _owner;
      if (owner != null) {
        try {
          await gateway.close(owner);
          if (_subscription != null) {
            await _streamDone!.future.timeout(const Duration(seconds: 10));
          }
          await _subscription?.cancel();
          _subscription = null;
          _owner = null;
          _operation = null;
        } catch (_) {
          _faulted = true;
          error = '同步初始化和资源释放未确认，请重新打开配置库；SSH 终端仍可使用。';
        }
      }
      _notify();
    } finally {
      _opening = false;
      _notify();
      if (_owner != null && !_checkIntervalLoaded) {
        unawaited(refreshCheckInterval());
      }
    }
  }();

  /// Retry a failed metadata-only initialization after the user fixes a local
  /// target. This never abandons an existing owner or starts an HTTP operation.
  Future<void> retryStart() {
    if (!canRetryStart) return Future.value();
    _starting = null;
    _faulted = false;
    error = null;
    return start();
  }

  /// Short backoff before the automatic re-read after an unconfirmed cloud
  /// write. Long enough to let a flaky connection settle, short enough that
  /// the user never has to click retry for the state to converge.
  static const _writeUnknownRetryDelay = Duration(seconds: 30);
  void _armWriteUnknownRetry() {
    _writeUnknownRetry?.cancel();
    _writeUnknownRetry = Timer(_writeUnknownRetryDelay, () {
      _writeUnknownRetry = null;
      if (_closing || _disposed || _faulted || busy) return;
      final current = state;
      if (current?.eligible != true ||
          current!.active ||
          !current.writeUnknown) {
        return;
      }
      unawaited(_synchronize(automatic: true));
    });
  }

  /// Periodic check interval. Fires only when a target is eligible, no work is
  /// running and no review/references candidate is pending; needing review
  /// stops the periodic attempts until the user resolves it explicitly.
  /// A disabled target never keeps a timer; enabling one restarts it.
  void _restartCheckTimer() {
    _checkTimer?.cancel();
    _checkTimer = null;
    if (_closing ||
        _disposed ||
        _faulted ||
        _owner == null ||
        state?.eligible != true) {
      return;
    }
    if (_checkIntervalMinutes <= 0 || _checkIntervalMinutes > 1440) return;
    _checkTimer = Timer.periodic(Duration(minutes: _checkIntervalMinutes), (_) {
      if (_closing || _disposed || _faulted || busy) return;
      final current = state;
      if (current?.eligible != true ||
          current!.active ||
          current.review != null) {
        return;
      }
      unawaited(_synchronize(automatic: true));
    });
  }

  /// Loads the stored interval and (re)starts the timer. Failure disables the
  /// periodic check; manual sync is unaffected.
  Future<void> refreshCheckInterval() async {
    if (_closing || _disposed) return;
    try {
      _checkIntervalMinutes = await gateway.loadCheckInterval();
      _checkIntervalLoaded = true;
    } catch (_) {
      _checkIntervalMinutes = 0;
      _checkIntervalLoaded = true;
      error = '读取定时检查间隔失败；已停用定时检查，手动同步不受影响。';
    }
    _restartCheckTimer();
    _notify();
  }

  /// Saves the interval (0–1440, 0 disables) through the device-local record
  /// CAS and restarts the timer from the confirmed value.
  Future<void> setCheckIntervalMinutes(int minutes) async {
    if (_closing || _disposed) return;
    if (minutes < 0 || minutes > 1440) {
      throw RangeError.value(minutes, 'minutes', '检查间隔必须在 0–1440 分钟内');
    }
    await gateway.saveCheckInterval(minutes);
    _checkIntervalMinutes = minutes;
    _checkIntervalLoaded = true;
    _restartCheckTimer();
    _notify();
  }

  Future<void> _run(Future<void> Function() action) {
    if (!available || busy) return Future.value();
    final done = Completer<void>();
    _work = done.future;
    error = null;
    // A new action supersedes the previous replacement's result line.
    replaceOutcome = null;
    _notify();
    unawaited(() async {
      try {
        await action();
      } catch (_) {
        // Refresh the authoritative status first: when it already carries a
        // typed error code (phase failed), its specific syncFailureLabel text
        // must stay primary and must not be covered by a generic notice.
        var typedFailure = false;
        final owner = _owner;
        if (owner != null && !_closing) {
          try {
            _accept(await gateway.status(owner));
            typedFailure = state?.phase == 'failed';
          } catch (_) {
            error = '无法读取同步结果；请保留本机数据并重新打开配置库。';
          }
        }
        if (error == null && !typedFailure) {
          error = '同步未完成，请检查连接或同步设置。';
        }
        if (state?.phase == 'cancelled') error = null;
      } finally {
        try {
          await _cancellation;
        } catch (_) {
          error = '同步取消尚未确认，请保留当前会话后重试。';
        }
        _work = null;
        _notify();
        done.complete();
      }
    }());
    return done.future;
  }

  Future<void> synchronize() {
    // Starting a manual retry is an explicit acknowledgement of the current
    // fault: the same fault must not pop the banner again after the retry,
    // while a different fault still surfaces.
    final fault = _activeFault;
    if (fault != null) _dismissedFault = fault;
    return _synchronize(automatic: false);
  }

  Future<void> _synchronize({required bool automatic}) => _run(() async {
    if (state?.eligible != true) return;
    historyRead = false;
    final owner = _owner!;
    final epoch = _editEpoch;
    _retrying = true;
    _notify();
    try {
      for (var attempt = 1; attempt <= 3; attempt++) {
        if (_closing || epoch != _editEpoch) return;
        _writeUnknownRetry?.cancel();
        _writeUnknownRetry = null;
        try {
          final existing = _operation;
          if (existing != null) {
            await gateway.cancel(owner, existing);
            _operation = null;
          }
          final operation = await gateway.reserve(owner);
          _operation = operation;
          if (_closing || epoch != _editEpoch) {
            await gateway.cancel(owner, operation);
            return;
          }
          _accept(await gateway.prepare(owner, operation));
          await _completeSafeCandidate(owner, operation, epoch);
          if (state?.phase == 'failed') throw StateError('同步未完成');
          if (epoch == _editEpoch) _pendingAuto = false;
          return;
        } catch (_) {
          if (_closing || epoch != _editEpoch) return;
          _accept(await gateway.status(owner));
          final current = state;
          // 'source_changed' is deliberately NOT auto-retried: the exchange
          // already compared the local source before and after the network
          // read, so an immediate third attempt reproduces the same failure
          // and only hammers the target every 2/4 seconds. A persistent
          // source change paces by the check interval or an explicit manual
          // sync; network errors keep the bounded retry, and writeUnknown
          // keeps its own 30-second convergence path.
          // 'remote_changed' is a mid-exchange race against another
          // publishing device: the local source is intact and the peer's
          // burst usually ends, so it keeps the same bounded backoff as
          // network errors instead of pacing by the check interval.
          final retryable =
              current?.writeUnknown == true ||
              current?.error == 'network' ||
              current?.error == 'remote_changed';
          if (attempt == 3 || !retryable || current?.phase == 'cancelled') {
            rethrow;
          }
          await _backoff(attempt);
        }
      }
    } finally {
      _retrying = false;
      _notify();
    }
  });
  bool get _canRetry =>
      state?.writeUnknown == true ||
      state?.error == 'network' ||
      state?.error == 'remote_changed';
  Future<void> _decisionWithRetries(Future<void> Function() decision) async {
    final owner = _owner!, epoch = _editEpoch;
    _retrying = true;
    _notify();
    try {
      for (var attempt = 1; attempt <= 3; attempt++) {
        if (_closing || epoch != _editEpoch) return;
        try {
          if (attempt == 1) {
            await decision();
          } else {
            if (_operation != null) await gateway.cancel(owner, _operation!);
            final operation = await gateway.reserve(owner);
            _operation = operation;
            if (_closing || epoch != _editEpoch) {
              await gateway.cancel(owner, operation);
              return;
            }
            _accept(await gateway.prepare(owner, operation));
          }
          if (_operation != null) {
            await _completeSafeCandidate(owner, _operation!, epoch);
          }
          return;
        } catch (_) {
          if (_closing || epoch != _editEpoch) return;
          _accept(await gateway.status(owner));
          if (attempt == 3 || !_canRetry || state?.phase == 'cancelled') {
            rethrow;
          }
          await _backoff(attempt);
        }
      }
    } finally {
      _retrying = false;
      _notify();
    }
  }

  Future<void> _completeSafeCandidate(
    String owner,
    String operation,
    int epoch,
  ) async {
    while (!_closing &&
        epoch == _editEpoch &&
        state?.phase == 'review' &&
        state?.operation == operation &&
        !state!.review!.needsConsent) {
      _accept(await gateway.confirm(owner, operation, state!.review!.token));
    }
    if (state?.phase == 'failed') throw StateError('同步未完成');
  }

  /// Reuse the verified read/prepare flow, then discard the candidate. Never
  /// confirm/publish it: opening history must not upload unsynced local edits.
  Future<bool> refreshHistory() async {
    var success = false;
    if (state?.active == true) return false;
    await _run(() async {
      final owner = _owner!, epoch = _editEpoch;
      if (state?.eligible != true) return;
      _retrying = true;
      historyRead = false;
      _notify();
      try {
        for (var attempt = 1; attempt <= 3; attempt++) {
          if (_closing || epoch != _editEpoch) return;
          try {
            if (_operation != null) await gateway.cancel(owner, _operation!);
            final operation = await gateway.reserve(owner);
            _operation = operation;
            if (_closing || epoch != _editEpoch) {
              await gateway.cancel(owner, operation);
              return;
            }
            _accept(await gateway.prepare(owner, operation));
            if (state?.phase == 'failed') throw StateError('读取历史失败');
            await gateway.cancel(owner, operation);
            _accept(await gateway.status(owner));
            success = epoch == _editEpoch && !_closing;
            historyRead = success;
            return;
          } catch (_) {
            if (_closing || epoch != _editEpoch) return;
            _accept(await gateway.status(owner));
            if (attempt == 3 || !_canRetry) rethrow;
            await _backoff(attempt);
          }
        }
      } finally {
        _retrying = false;
        _notify();
      }
    });
    return success;
  }

  Future<void> restoreSnapshot(CloudConfigurationSnapshot snapshot) =>
      _run(() async {
        historyRead = false;
        final g = gateway;
        if (g is! ConfigurationSyncSnapshotGateway ||
            state?.eligible != true ||
            !(state?.snapshots.any((s) => s.id == snapshot.id) ?? false)) {
          return;
        }
        final owner = _owner!, epoch = _editEpoch;
        if (_operation != null) await gateway.cancel(owner, _operation!);
        final operation = await gateway.reserve(owner);
        _operation = operation;
        if (_closing || epoch != _editEpoch) {
          await gateway.cancel(owner, operation);
          return;
        }
        _accept(
          await (g as ConfigurationSyncSnapshotGateway).prepareSnapshot(
            owner,
            operation,
            snapshot.id,
          ),
        );
        await _completeSafeCandidate(owner, operation, epoch);
      });

  /// The explicit recovery for a cloud object this device cannot open, after
  /// the UI's strong warning: the cloud's current content is replaced by THIS
  /// device's configuration and other devices merge their pending changes
  /// against it afterwards. The native side replaces only an object that
  /// still does not open under this device's password and derivation; a
  /// readable object is never replaced — the same operation hands back the
  /// ordinary review, which then takes the normal path (a safe candidate
  /// merges silently, a consent-needing one stays for the user's choice).
  /// Nothing is applied locally. The RPC's public summary is kept as the
  /// outcome, for a commit as for a failure.
  Future<void> replaceCloud() {
    // Acting on the fault acknowledges it: the same fault must not re-pop
    // the banner afterwards, while a different fault still surfaces.
    final fault = _activeFault;
    if (fault != null) _dismissedFault = fault;
    return _run(() async {
      if (state?.eligible != true || state?.active == true) return;
      historyRead = false;
      final owner = _owner!, epoch = _editEpoch;
      if (_operation != null) await gateway.cancel(owner, _operation!);
      final operation = await gateway.reserve(owner);
      _operation = operation;
      if (_closing || epoch != _editEpoch) {
        await gateway.cancel(owner, operation);
        return;
      }
      try {
        _accept(await gateway.replaceCloud(owner, operation));
        if (state?.phase == 'failed') {
          // The native side typed the failure and still returned a status
          // (no public summary exists): a fixed local line names the result,
          // never a generic notice.
          replaceOutcome = const CloudReplaceOutcome(
            '未能覆盖云端；本机配置未改变。',
            failed: true,
          );
        } else if (state?.review != null) {
          // Readable after all: nothing was replaced. The ordinary review
          // proceeds exactly as after a manual sync.
          await _completeSafeCandidate(owner, operation, epoch);
          replaceOutcome = CloudReplaceOutcome(
            state?.phase == 'committed'
                ? '云端对象可以读取，未替换；已按正常同步合并。'
                : '云端对象可以读取，未替换；请审阅本次同步变化。',
            failed: false,
          );
        } else {
          replaceOutcome = const CloudReplaceOutcome(
            '已用本机配置覆盖云端。',
            failed: false,
          );
        }
      } on ConfigurationSyncPublicFailure catch (e) {
        replaceOutcome = CloudReplaceOutcome(e.message, failed: true);
        rethrow;
      }
    });
  }

  Future<void> confirm(ConfigurationSyncState original) => _run(() async {
    if (state?.owner != original.owner ||
        state?.operation != original.operation ||
        state?.review?.token != original.review?.token ||
        original.review == null ||
        original.review!.references) {
      return;
    }
    _accept(
      await gateway.confirm(
        original.owner,
        original.operation!,
        original.review!.token,
      ),
    );
  });
  bool _sameReview(ConfigurationSyncState original) =>
      available &&
      !_closing &&
      original.phase == 'references' &&
      state?.owner == original.owner &&
      state?.operation == original.operation &&
      state?.review?.token == original.review?.token;
  Future<List<SyncReferenceChoice>> loadReferenceChoices(
    ConfigurationSyncState original,
  ) async {
    List<SyncReferenceChoice>? choices;
    await _run(() async {
      if (!_sameReview(original)) return;
      final value = await gateway.referenceChoices(
        original.owner,
        original.operation!,
        original.review!.token,
      );
      final decoded = await compute(parseSyncReferences, value);
      if (_sameReview(original)) choices = decoded;
    });
    return choices ?? (throw StateError('原引用候选已改变或读取失败'));
  }

  Future<void> resolveReferences(
    ConfigurationSyncState original,
    Map<String, String> choices,
  ) => _run(() async {
    if (!_sameReview(original) ||
        choices.isEmpty ||
        choices.length > 24000 ||
        choices.values.any((s) => !{'local', 'remote'}.contains(s))) {
      return;
    }
    final input = [
      for (final entry in choices.entries)
        {'id': entry.key, 'side': entry.value},
    ];
    _accept(
      await gateway.resolveReferences(
        original.owner,
        original.operation!,
        original.review!.token,
        input,
      ),
    );
  });

  /// Applies the complete-configuration overwrite choice, then finishes safe
  /// publication without a second summary dialog.
  Future<void> resolveDirection(
    ConfigurationSyncState original,
    String direction,
  ) => _run(() async {
    if (state?.owner != original.owner ||
        state?.operation != original.operation ||
        state?.review?.token != original.review?.token ||
        original.review == null ||
        (!original.review!.references &&
            original.review!.divergedUnits.isEmpty) ||
        !{'local', 'remote'}.contains(direction)) {
      return;
    }
    await _decisionWithRetries(() async {
      _accept(
        await gateway.resolveDirection(
          original.owner,
          original.operation!,
          original.review!.token,
          direction,
        ),
      );
    });
  });
  Future<void> _cancelNative() {
    final current = _cancellation;
    if (current != null) return current;
    final done = Completer<void>();
    _cancellation = done.future;
    final owner = _owner, operation = _operation;
    unawaited(() async {
      try {
        if (owner != null && operation != null) {
          await gateway.cancel(owner, operation);
        }
        done.complete();
      } catch (e, s) {
        done.completeError(e, s);
      } finally {
        _cancellation = null;
        _notify();
      }
    }());
    return done.future;
  }

  Future<void> cancel() async {
    _editEpoch++;
    _interruptBackoff();
    // Cancelling acknowledges whatever fault was surfacing: the same fault
    // must not re-pop the banner after the cancellation settles.
    _dismissedFault = _activeFault;
    _pendingAuto = false;
    _writeUnknownRetry?.cancel();
    _writeUnknownRetry = null;
    await _cancelNative();
    await _work;
    final owner = _owner;
    if (owner != null && !_closing) {
      try {
        _accept(await gateway.status(owner));
      } catch (_) {
        error = '无法读取取消结果';
        _notify();
      }
    }
  }

  Future<void> shutdown() => _shutdown ??= () async {
    _closing = true;
    _interruptBackoff();
    _pendingAuto = false;
    _checkTimer?.cancel();
    _checkTimer = null;
    _writeUnknownRetry?.cancel();
    _writeUnknownRetry = null;
    _notify();
    await _starting;
    await _cancelNative();
    await _work;
    await _refresh;
    final owner = _owner;
    if (owner != null) {
      await gateway.close(owner);
      if (_subscription != null) {
        await _streamDone!.future.timeout(const Duration(seconds: 10));
      }
    }
    await _subscription?.cancel();
    _subscription = null;
    _owner = null;
    _operation = null;
  }();
  void resumeAfterCancelledShutdown() {
    _closing = false;
    _shutdown = null;
    if (_owner == null) {
      _starting = null;
      unawaited(start());
    } else {
      _restartCheckTimer();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(shutdown());
    super.dispose();
  }
}

String syncFailureLabel(ConfigurationSyncState? state) {
  if (state?.writeUnknown == true) {
    return '云端写入结果未确认；将自动重新读取云端收敛，不会盲目重发。';
  }
  if (state?.authorizationUnknown == true) {
    return 'Google 令牌刷新结果未确认；本机凭据保留，若已失效请重新授权。配置同步未确认完成。';
  }
  if (state?.remotePublished == true && state?.phase != 'committed') {
    return '云端写入已确认，本机新修改仍保留；请再次同步以合并。';
  }
  return switch (state?.error) {
    'source_changed' => '配置或同步目标已改变，旧候选未应用。',
    'remote_changed' => '云端对象刚被另一台设备更新；本机修改已保留，稍后自动重试。',
    'references' => '两端的分组或跳板引用冲突；请调整相关配置后重新同步。',
    'clock' => '设备时钟异常，请校准后重试。',
    'capacity' => '同步数据超过容量限制，两端数据均保留。',
    'first_read_decrypt' => '无法读取云端配置，请检查同步密码、应用版本和云端文件。',
    'first_read_legacy_collection' =>
      '云端数据集由旧版标识创建：请先在原创建设备打开同步设置重新保存目标（迁移为新派生标识，数据不删），再在本设备接入。',
    // Written by a NEWER HSPTerm: no retry, another password or a new device
    // can fix it, so it must never read as the generic password/data-version
    // mismatch below nor fall to the default "check your sync settings".
    'newer_dataset' => '云端数据由更新版本的 HSPTerm 写入；请升级本机后再同步',
    'data' => '同步密码或数据版本不匹配，未应用；新设备接入请使用与创建该数据集时一致的同步密码。',
    'denied' => '同步服务器拒绝访问，请检查已保存认证。',
    'directory' => '同步目录未就绪：请在服务器上准备 hspterm 目录或核对 WebDAV 根目录地址。',
    'authorization' => 'Google Drive 本机授权缺失、已撤销或与目标绑定不一致；请重新授权并明确配置目标。',
    'authorization_busy' => '另一个 Google Drive 账号操作尚未结束；结束后请手动重试同步。',
    'network' => '同步网络、TLS 或服务器响应失败。',
    'cancelled' => '本次同步已取消。',
    _ => '同步未完成，请检查同步设置。',
  };
}
