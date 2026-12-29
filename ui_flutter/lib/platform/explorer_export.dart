import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../run_log.dart';

/// One FILEDESCRIPTORW offered to the shell. Only name/size/type cross here;
/// the shell pulls content later through [ExplorerDragSource.read].
class ExplorerVirtualFile {
  const ExplorerVirtualFile({
    required this.name,
    required this.bytes,
    this.directory = false,
  });
  final String name;
  final int bytes;
  final bool directory;
  Map<String, Object> get arguments => {
    'name': name,
    'bytes': bytes,
    'directory': directory,
  };
}

/// How the shell finished with the data object (native DeliveryEnd).
enum ExplorerDragEnd {
  /// Not final yet (a gesture-time snapshot).
  notYet,

  /// `IDataObjectAsyncCapability::EndOperation`: Explorer finished or aborted
  /// its copy and will not touch the data again.
  explorerDone,

  /// Nobody holds the data object any more and no stream is open.
  explorerReleased,

  /// The queue or application exit asked to stop.
  cancelled,

  /// Dropped, then the shell set `CFSTR_PERFORMEDDROPEFFECT` to NONE: it
  /// aborted its own copy (its dialog cancelled, or the copy failed).
  explorerAborted,

  /// Dropped, but no stream was ever requested before the bound.
  noPullTimeout,

  /// Streams were handed out, then nothing happened before the bound.
  idleTimeout;

  /// Native names (hspterm::Name) verbatim; anything else is "not final".
  static ExplorerDragEnd parse(String? name) => switch (name) {
    'ExplorerDone' => ExplorerDragEnd.explorerDone,
    'ExplorerReleased' => ExplorerDragEnd.explorerReleased,
    'Cancelled' => ExplorerDragEnd.cancelled,
    'ExplorerAborted' => ExplorerDragEnd.explorerAborted,
    'NoPullTimeout' => ExplorerDragEnd.noPullTimeout,
    'IdleTimeout' => ExplorerDragEnd.idleTimeout,
    _ => ExplorerDragEnd.notYet,
  };
  bool get timedOut =>
      this == ExplorerDragEnd.noPullTimeout ||
      this == ExplorerDragEnd.idleTimeout;
}

/// What the shell finally did, reported after the gesture AND the delivery:
/// Explorer pulls CFSTR_FILECONTENTS from its copy thread after Drop returned,
/// so the gesture reply (`startDrag` → `{dropped, copied}`) is never the end.
class ExplorerDragReport {
  const ExplorerDragReport({
    required this.dropped,
    required this.effect,
    required this.errors,
    required this.delivered,
    this.end = ExplorerDragEnd.notYet,
    this.allDelivered = false,
    this.asyncMode = false,
    this.endHr = 0,
    this.endEffects = 0,
    this.streams = 0,
    this.readCalls = 0,
    this.gestureMs = 0,
    this.firstAcceptMs = 0,
    this.firstReadMs = 0,
    this.totalMs = 0,
  });
  final bool dropped;

  /// DROPEFFECT_* the target performed (CFSTR_PERFORMEDDROPEFFECT when set).
  final int effect;

  /// Failed stream opens/reads the native data object answered.
  final int errors;

  /// Highest byte offset delivered per descriptor index.
  final List<int> delivered;

  /// How the delivery ended; the engine still derives the task state from its
  /// own byte accounting, this only classifies what the shell did.
  final ExplorerDragEnd end;
  final bool allDelivered;

  /// The shell negotiated `IDataObjectAsyncCapability` (reads on its copy
  /// thread after Drop returned) and what `EndOperation` reported.
  final bool asyncMode;
  final int endHr;
  final int endEffects;
  final int streams;
  final int readCalls;

  /// Timings from the native drag start (DoDragDrop): the gesture itself, the
  /// first `GiveFeedback` with a non-NONE effect (hover turned into "copy"),
  /// the first `IStream::Read` and the whole delivery.
  final int gestureMs;
  final int firstAcceptMs;
  final int firstReadMs;
  final int totalMs;

  bool get copied => effect == 1; // DROPEFFECT_COPY
  bool get timedOut => end.timedOut;

  factory ExplorerDragReport.fromChannel(Map<Object?, Object?> args) {
    int integer(Object? value) => value is int ? value : 0;
    final delivered = args['delivered'];
    return ExplorerDragReport(
      dropped: args['dropped'] == true,
      effect: integer(args['effect']),
      errors: integer(args['errors']),
      delivered: [
        if (delivered is List)
          for (final value in delivered)
            if (value is int) value,
      ],
      end: ExplorerDragEnd.parse(args['end'] as String?),
      allDelivered: args['allDelivered'] == true,
      asyncMode: args['asyncMode'] == true,
      endHr: integer(args['endHr']),
      endEffects: integer(args['endEffects']),
      streams: integer(args['streams']),
      readCalls: integer(args['readCalls']),
      gestureMs: integer(args['gestureMs']),
      firstAcceptMs: integer(args['firstAcceptMs']),
      firstReadMs: integer(args['firstReadMs']),
      totalMs: integer(args['totalMs']),
    );
  }
}

/// One structured diagnostic: a fixed stage word plus numbers only.
/// Never paths, names or payloads; it ends up in the exportable run log.
class ExplorerDragTrace {
  const ExplorerDragTrace({
    required this.stage,
    this.index = -1,
    this.stream = 0,
    this.hr = 0,
    this.ms = 0,
    this.durationMs = 0,
    this.bytes = 0,
    this.count = 0,
    this.effect = 0,
    this.isFailed,
  });
  final String stage;
  final int index, stream, hr, ms, durationMs, bytes, count, effect;

  /// Dart-side stages name a failure by word alone (no HRESULT): the trace
  /// says so itself. Native stages leave this null and go by `hr`/the word.
  final bool? isFailed;

  /// Stages that report a failure (HRESULT with the severity bit, an
  /// explicit `_failed`/reentered word, or a Dart stage marked failed).
  bool get failed =>
      isFailed ??
      (stage.endsWith('_failed') || stage.endsWith('reentered') || hr < 0);

  static String hex(int hr) =>
      '0x${(hr & 0xffffffff).toRadixString(16).padLeft(8, '0').toUpperCase()}';

  factory ExplorerDragTrace.fromChannel(Map<Object?, Object?> args) {
    int integer(Object? value) => value is int ? value : 0;
    return ExplorerDragTrace(
      stage: args['stage'] is String ? args['stage']! as String : 'unknown',
      index: integer(args['index']),
      stream: integer(args['stream']),
      hr: integer(args['hr']),
      ms: integer(args['ms']),
      durationMs: integer(args['durationMs']),
      bytes: integer(args['bytes']),
      count: integer(args['count']),
      effect: integer(args['effect']),
    );
  }
}

/// Answers the native IDataObject while Explorer pulls data. `open` and `read`
/// run on the platform thread and block the shell until they complete; throw
/// to fail that native request (the shell shows the error in its dialog).
/// `open` is called from the stream's first Read, after the drop, never
/// during the hover.
abstract interface class ExplorerDragSource {
  Future<void> open(int index, int stream);
  Future<Uint8List> read(int stream, int offset, int length);
  void released(int stream, int index);
}

class ExplorerDragSession {
  ExplorerDragSession(this._finished);
  final Future<ExplorerDragReport> _finished;

  /// Completes when the delivery is really over: the shell signalled
  /// EndOperation, or released the data object and every stream, or stayed
  /// silent past the native bounds. May already be complete.
  Future<ExplorerDragReport> get finished => _finished;
}

/// Host for the runner's OLE data object (explorer_export.cpp). One drag at a
/// time; the COM modal loop pumps this isolate while it waits for answers.
class ExplorerDragHost {
  static const channel = MethodChannel('hspterm/explorer_export');
  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  static _ActiveDrag? _active;

  /// Sink for structured diagnostics (native stages and this layer's own
  /// preparation timing). Default: the current-launch run log, so a user can
  /// export it from the diagnostics page; tests replace it.
  @visibleForTesting
  static void Function(ExplorerDragTrace trace) onTrace = (trace) =>
      logTraceToRunLog(AppRunLog.instance, trace);

  /// Whether Dart-side stages are also mirrored to the runner, which writes
  /// them to the Windows debug output next to its own, so one drag's whole
  /// call order (hand-off → DoDragDrop → query/get → read → end) is readable
  /// live with DebugView even when the run log of that launch never gets
  /// exported. Off outside Windows (no runner on the other side).
  @visibleForTesting
  static bool mirrorToRunner = supported;

  static void trace(ExplorerDragTrace trace) {
    onTrace(trace);
    if (mirrorToRunner) unawaited(_mirror(trace));
  }

  static Future<void> _mirror(ExplorerDragTrace trace) async {
    try {
      await channel.invokeMethod<void>('trace', {
        'stage': trace.stage,
        'index': trace.index,
        'stream': trace.stream,
        'hr': trace.hr,
        'ms': trace.ms,
        'durationMs': trace.durationMs,
        'bytes': trace.bytes,
        'count': trace.count,
        'effect': trace.effect,
      });
    } catch (_) {
      // The mirror is best effort: a runner without the handler (older
      // build) or a closing engine must not break the drag.
    }
  }

  /// One allowlisted run-log line per trace: `kind=explorer_export`,
  /// `result=<stage>`, plus numbers only (latency, bytes, ids, HRESULT as
  /// hex when a step failed). No path, name or payload ever crosses.
  @visibleForTesting
  static void logTraceToRunLog(AppRunLog log, ExplorerDragTrace trace) {
    log.event(
      trace.failed
          ? AppLogEvent.transferStateFailed
          : AppLogEvent.transferEnqueued,
      fields: {
        'kind': 'explorer_export',
        'result': trace.stage,
        // A step with its own latency reports that; otherwise the moment it
        // happened, counted from the native drag start.
        'durationMs': trace.durationMs > 0 ? trace.durationMs : trace.ms,
        'bytes': trace.bytes,
        'count': trace.index >= 0 ? trace.index : trace.count,
        if (trace.failed) 'errorCode': ExplorerDragTrace.hex(trace.hr),
      },
    );
  }

  static void _install() {
    channel.setMethodCallHandler((call) async {
      final active = _active;
      if (active == null) {
        throw PlatformException(code: 'no_drag', message: '没有进行中的Explorer拖出');
      }
      return active.handle(call);
    });
  }

  /// Runs DoDragDrop natively and completes when the GESTURE ends (dropped or
  /// not). That reply is never the end of the task: the session's
  /// [ExplorerDragSession.finished] completes later, when the shell is done
  /// pulling or never pulled within the native bounds.
  static Future<ExplorerDragSession> start({
    required List<ExplorerVirtualFile> files,
    required ExplorerDragSource source,
  }) async {
    if (_active != null) throw StateError('已有一次Explorer拖出正在进行');
    if (files.isEmpty || files.length > 32768) {
      throw StateError('请选择1–32768个文件或目录');
    }
    final active = _ActiveDrag(source);
    _active = active;
    _install();
    final watch = Stopwatch()..start();
    try {
      final reply = await channel.invokeMethod<Map<Object?, Object?>>(
        'startDrag',
        {
          'files': [for (final file in files) file.arguments],
        },
      );
      final dropped = reply?['dropped'] == true;
      final copied = reply?['copied'] == true;
      // The gesture reply: how long DoDragDrop ran and what the target
      // returned. Not the end of the delivery (see `finished`).
      trace(
        ExplorerDragTrace(
          stage: 'gesture_returned',
          count: files.length,
          durationMs: watch.elapsedMilliseconds,
          effect: copied ? 1 : 0,
          bytes: dropped ? 1 : 0,
        ),
      );
      if (!active.gesture.isCompleted) {
        active.gesture.complete((dropped: dropped, copied: copied));
      }
      return ExplorerDragSession(active.finished.future);
    } catch (_) {
      trace(
        ExplorerDragTrace(
          stage: 'gesture_failed',
          isFailed: true,
          count: files.length,
          durationMs: watch.elapsedMilliseconds,
        ),
      );
      _release(active);
      rethrow;
    }
  }

  /// Ends the native gesture (IDropSource returns cancel) without waiting,
  /// and finalizes a delivery whose gesture already ended.
  static Future<void> cancelGesture() async {
    if (_active != null) await channel.invokeMethod<void>('cancelDrag');
  }

  static void _release(_ActiveDrag active) {
    if (identical(_active, active)) {
      _active = null;
      channel.setMethodCallHandler(null);
    }
  }
}

class _ActiveDrag {
  _ActiveDrag(this.source);
  final ExplorerDragSource source;
  final gesture = Completer<({bool dropped, bool copied})>();
  final finished = Completer<ExplorerDragReport>();

  Future<Object?> handle(MethodCall call) async {
    final raw = call.arguments;
    final args = raw is Map ? raw.cast<Object?, Object?>() : const {};
    switch (call.method) {
      case 'openStream':
        final index = args['index'], stream = args['stream'];
        if (index is! int || stream is! int || index < 0 || stream <= 0) {
          throw PlatformException(code: 'bad_request', message: '拖出数据请求无效');
        }
        try {
          await source.open(index, stream);
          return null;
        } catch (error) {
          throw PlatformException(code: 'open_failed', message: '$error');
        }
      case 'readStream':
        final stream = args['stream'],
            offset = args['offset'],
            length = args['length'];
        if (stream is! int || offset is! int || length is! int || length <= 0) {
          throw PlatformException(code: 'bad_request', message: '拖出数据请求无效');
        }
        try {
          return await source.read(stream, offset, length);
        } catch (error) {
          throw PlatformException(code: 'read_failed', message: '$error');
        }
      case 'closeStream':
        final stream = args['stream'], index = args['index'];
        if (stream is int && index is int) {
          source.released(stream, index);
        }
        return null;
      case 'diagnostic':
        // Numbers and fixed stage words from the runner; nothing to answer.
        ExplorerDragHost.trace(ExplorerDragTrace.fromChannel(args));
        return null;
      case 'finished':
        final report = ExplorerDragReport.fromChannel(args);
        if (!finished.isCompleted) finished.complete(report);
        // The gesture result itself arrives through the startDrag reply; a
        // cancelled drag may report here first.
        if (!gesture.isCompleted) {
          gesture.complete((dropped: report.dropped, copied: false));
        }
        ExplorerDragHost._release(this);
        return null;
      default:
        throw MissingPluginException();
    }
  }
}
