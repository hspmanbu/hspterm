import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'backend.dart';
import '../app_notice.dart' show appMessage;
import 'controller.dart';

class TmuxHistorySnapshot {
  TmuxHistorySnapshot(String raw) {
    final value = jsonDecode(raw) as Map<String, dynamic>;
    pane = value['pane'] as String;
    history = value['history'] as int;
    offset = value['offset'] as int;
    rows = value['rows'] as int;
    available = value['available'] as bool;
    readonly = value['readonly'] as bool;
    shell = value['shell'] == true;
    if (!RegExp(r'^%[0-9]{1,12}$').hasMatch(pane) ||
        history < 0 ||
        history > 10000000 ||
        offset < 0 ||
        offset > history ||
        rows < 1 ||
        rows > 65535) {
      throw const FormatException('tmux历史响应无效');
    }
  }
  late final String pane;
  late final int history, offset, rows;
  late final bool available, readonly, shell;
}

/// Metadata only; one request at a time, only for a visible attached terminal.
/// Seeking coalesces pointer events and stays bound to the original pane/id.
///
/// One tracker serves every caller of a terminal (the desktop history rail
/// and the Android touch drag): the bounded inspection channel refuses a
/// second concurrent request, so they share the single outstanding one.
class TmuxHistoryTracker extends ChangeNotifier {
  TmuxHistoryTracker(this.c);
  final TerminalController c;
  Timer? _timer;
  TmuxHistorySnapshot? _snapshot;
  (String, int)? _pending;
  int? _generation;
  int? _terminal;
  bool _busy = false;
  String? _error;
  // Consecutive native Busy refusals (the bounded inspection channel is still
  // owned elsewhere). Each doubles the next poll delay from the 1s base up to
  // 60s; past the limit the tooltip shows a degraded reconnect hint while the
  // last proven snapshot stays visible.
  int _busyStreak = 0;
  static const int _busyStreakLimit = 5;
  static const int _busyBaseMs = 1000;
  static const int _busyDelayCapMs = 60000;
  String? _degradedNotice;
  bool _disposed = false;
  // The pane of the last proven snapshot: a request that leaves copy-mode may
  // still target it while a fresh snapshot is on its way.
  String? _lastPane;
  // Where a touch drag is heading, between two answers: the drag accumulates
  // against its own target, not against a position that lags behind.
  int? _dragOffset;
  // Completes once no seek is left outstanding.
  Completer<void>? _drain;

  TmuxHistorySnapshot? get snapshot => _snapshot;
  String? get error => _error;
  String? get degradedNotice => _degradedNotice;
  bool get eligible => _eligible;
  bool get _eligible =>
      c.visible &&
      c.connected &&
      c.tmuxReadonly != null &&
      c.backend is TerminalTmuxHistoryBackend;

  void _resetBusyState() {
    _busyStreak = 0;
    _degradedNotice = null;
  }

  /// One-shot adaptive poll: base 1s, doubled per consecutive Busy refusal,
  /// capped at 60s. Never a fixed-period busy loop against a held channel.
  void _arm() {
    _timer?.cancel();
    final delay = _busyStreak == 0
        ? _busyBaseMs
        : math.min(_busyBaseMs << math.min(_busyStreak, 6), _busyDelayCapMs);
    _timer = Timer(Duration(milliseconds: delay), () {
      _timer = null;
      unawaited(request());
    });
  }

  /// Re-evaluates eligibility after a controller notification: a changed
  /// terminal drops the stale snapshot, an eligible one starts polling.
  void sync() {
    if (_disposed) return;
    if (_terminal != c.id || _generation != c.generation || !_eligible) {
      _snapshot = null;
      _pending = null;
      _dragOffset = null;
      _resetBusyState();
      _terminal = c.id;
      _generation = c.generation;
    }
    if (!_eligible) {
      _timer?.cancel();
      _timer = null;
      _settle();
    } else if (_timer == null && !_busy) {
      // No synchronous setState while a parent is building a terminal.
      unawaited(Future<void>.delayed(Duration.zero, request));
    }
  }

  Future<void> request() async {
    if (_disposed) return;
    if (!_eligible || c.id == null) {
      // Nothing can be asked or answered any more: release a waiting leave.
      _settle();
      return;
    }
    if (_busy) return;
    final source = c, id = c.id!, generation = c.generation;
    final pending = _pending;
    _pending = null;
    _busy = true;
    var backoff = false;
    try {
      final raw = await (c.backend as TerminalTmuxHistoryBackend).tmuxHistory(
        id,
        generation,
        pending?.$1,
        pending?.$2,
      );
      if (!_disposed &&
          identical(source, c) &&
          c.id == id &&
          c.generation == generation &&
          _eligible) {
        final snapshot = TmuxHistorySnapshot(raw);
        _lastPane = snapshot.pane;
        c.reportTmuxShell(
          snapshot.pane,
          snapshot.shell && snapshot.available && snapshot.offset == 0,
        );
        // An in-flight response from a different pane cannot redirect a drag.
        if (pending != null && pending.$1 != snapshot.pane) _pending = null;
        _snapshot = snapshot;
        _error = null;
        _resetBusyState();
        notifyListeners();
      }
    } catch (error) {
      final message = appMessage(error);
      final busyRetry = message == '远端检查正在处理或等待旧通道结束；未开始新请求';
      // The parked inspector refuses every non-sample probe until the peer
      // retires its channel; that is the same "channel still owned" family as
      // Busy. Re-polling at the base second forever only produced an error
      // line per second in the log and hid the reconnect hint, so back off
      // the same way and keep the last proven snapshot meanwhile.
      final parked = message == '远端检查通道未释放；已暂停检查，建议重连会话后重试';
      backoff = busyRetry || parked;
      if (backoff) {
        // Preserve the proven snapshot while the channel is owned elsewhere.
        // Retry a pending seek via the backed-off poll, never a busy loop.
        _busyStreak += 1;
        if (_busyStreak >= _busyStreakLimit && !_disposed) {
          _degradedNotice = '远端检查通道未释放，建议重连会话';
          notifyListeners();
        }
        if (_pending == null &&
            c.id == id &&
            c.generation == generation &&
            _eligible) {
          _pending = pending;
        }
      } else {
        _resetBusyState();
      }
      if (!backoff &&
          !_disposed &&
          identical(source, c) &&
          c.id == id &&
          c.generation == generation) {
        _snapshot = null;
        _pending = null;
        _dragOffset = null;
        _error = 'tmux历史暂不可用（需要远端Python 3）';
        notifyListeners();
      }
    } finally {
      _busy = false;
      if (!backoff && !_disposed && _pending != null && _eligible) {
        unawaited(request());
      } else if (_eligible && _timer == null && !_disposed) {
        _arm();
      }
      if (_pending == null || !_eligible) _settle();
    }
  }

  void _settle() {
    final drain = _drain;
    _drain = null;
    drain?.complete();
  }

  /// Moves the pane to [offset] lines above its live view (0 leaves
  /// copy-mode). The latest position wins while one request is outstanding.
  void seek(String pane, int offset) {
    if (_disposed) return;
    _pending = (pane, offset);
    if (!_busy) unawaited(request());
  }

  /// A touch drag of [lines] (positive: towards older history). It adds to
  /// the position this drag last asked for, so a fast finger loses nothing
  /// while an answer is still on its way. Returns the position it asked for,
  /// or null when there is nothing to scroll with (no proven snapshot, or a
  /// read-only attach).
  int? dragBy(int lines) {
    final s = _snapshot;
    if (_disposed || s == null || !s.available || s.readonly) return null;
    final current = _dragOffset ?? s.offset;
    final next = (current + lines).clamp(0, s.history);
    _dragOffset = next;
    if (next != current) seek(s.pane, next);
    return next;
  }

  /// The drag ended: the next one starts from what the server reports.
  void dragEnd() {
    _dragOffset = null;
  }

  /// Leaves copy-mode, returning the pane to its live view, and settles once
  /// that request was answered (or nothing was left to ask). Without a known
  /// pane there is nothing to address.
  Future<void> leaveCopyMode() {
    if (_disposed) return Future.value();
    final pane = _snapshot?.pane ?? _lastPane;
    if (pane == null) return Future.value();
    _dragOffset = 0;
    final drain = _drain ??= Completer<void>();
    seek(pane, 0);
    return drain.future;
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _settle();
    super.dispose();
  }
}

class TmuxHistoryScrollbar extends StatefulWidget {
  const TmuxHistoryScrollbar({
    super.key,
    required this.controller,
    this.tracker,
  });
  final TerminalController controller;

  /// Shared request state; one is created for this rail when omitted.
  final TmuxHistoryTracker? tracker;
  @override
  State<TmuxHistoryScrollbar> createState() => _TmuxHistoryScrollbarState();
}

class _TmuxHistoryScrollbarState extends State<TmuxHistoryScrollbar> {
  late TmuxHistoryTracker _tracker;
  late bool _owned;
  TerminalController get c => widget.controller;
  void _changed() {
    // No synchronous setState while a parent is building a terminal.
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _tracker = widget.tracker ?? TmuxHistoryTracker(c);
    _owned = widget.tracker == null;
    _tracker.addListener(_changed);
    c.addListener(_tracker.sync);
    _tracker.sync();
  }

  @override
  void didUpdateWidget(covariant TmuxHistoryScrollbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != c || oldWidget.tracker != widget.tracker) {
      oldWidget.controller.removeListener(_tracker.sync);
      _tracker.removeListener(_changed);
      if (_owned) _tracker.dispose();
      _tracker = widget.tracker ?? TmuxHistoryTracker(c);
      _owned = widget.tracker == null;
      _tracker.addListener(_changed);
      c.addListener(_tracker.sync);
      _tracker.sync();
    }
  }

  @override
  void dispose() {
    c.removeListener(_tracker.sync);
    _tracker.removeListener(_changed);
    if (_owned) _tracker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, size) {
      final s = _tracker.snapshot;
      final enabled =
          _tracker.eligible &&
          s != null &&
          s.available &&
          !s.readonly &&
          s.history > 0;
      final height = s == null
          ? size.maxHeight
          : math
                .max(18.0, size.maxHeight * s.rows / (s.history + s.rows))
                .clamp(0.0, size.maxHeight);
      final travel = math.max(0.0, size.maxHeight - height);
      final top = s == null || s.history == 0
          ? 0.0
          : (s.history - s.offset) / s.history * travel;
      void seek(double y) {
        if (!enabled || travel <= 0) return;
        final offset =
            ((1 - ((y - height / 2) / travel).clamp(0.0, 1.0)) * s.history)
                .round()
                .clamp(0, s.history);
        _tracker.seek(s.pane, offset);
      }

      return Tooltip(
        message:
            _tracker.error ??
            _tracker.degradedNotice ??
            (s == null ? '读取tmux历史' : 'tmux历史 ${s.history} 行 · 位置 ${s.offset}'),
        child: MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapDown: (e) => seek(e.localPosition.dy),
            onVerticalDragUpdate: (e) => seek(e.localPosition.dy),
            child: Stack(
              children: [
                const SizedBox.expand(),
                if (s != null && s.available && s.history > 0)
                  Positioned(
                    top: top,
                    left: 2,
                    right: 2,
                    height: height,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.onSurfaceVariant
                            .withValues(alpha: enabled ? .6 : .25),
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      );
    },
  );
}
