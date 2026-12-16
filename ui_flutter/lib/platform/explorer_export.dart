import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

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

/// What the shell finally did, reported after it released the data object and
/// every stream — for Explorer that is after its copy dialog closed.
class ExplorerDragReport {
  const ExplorerDragReport({
    required this.dropped,
    required this.effect,
    required this.errors,
    required this.delivered,
  });
  final bool dropped;

  /// DROPEFFECT_* the target performed (CFSTR_PERFORMEDDROPEFFECT when set).
  final int effect;

  /// Failed stream opens/reads the native data object answered.
  final int errors;

  /// Highest byte offset delivered per descriptor index.
  final List<int> delivered;
  bool get copied => effect == 1; // DROPEFFECT_COPY
}

/// Answers the native IDataObject while Explorer pulls data. `open` and `read`
/// run on the platform thread and block the shell until they complete; throw
/// to fail that native request (the shell shows the error in its dialog).
abstract interface class ExplorerDragSource {
  Future<void> open(int index, int stream);
  Future<Uint8List> read(int stream, int offset, int length);
  void released(int stream, int index);
}

class ExplorerDragSession {
  ExplorerDragSession(this._finished);
  final Future<ExplorerDragReport> _finished;

  /// Completes when the shell let go of the drag; may already be complete.
  Future<ExplorerDragReport> get finished => _finished;
}

/// Host for the runner's OLE data object (explorer_export.cpp). One drag at a
/// time; the COM modal loop pumps this isolate while it waits for answers.
class ExplorerDragHost {
  static const channel = MethodChannel('hspterm/explorer_export');
  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  static _ActiveDrag? _active;

  static void _install() {
    channel.setMethodCallHandler((call) async {
      final active = _active;
      if (active == null) {
        throw PlatformException(code: 'no_drag', message: '没有进行中的Explorer拖出');
      }
      return active.handle(call);
    });
  }

  /// Runs DoDragDrop natively and completes when the gesture ends (dropped or
  /// not). The session's [ExplorerDragSession.finished] completes later, when
  /// the shell has released every object of this drag.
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
    try {
      final reply = await channel.invokeMethod<Map<Object?, Object?>>(
        'startDrag',
        {
          'files': [for (final file in files) file.arguments],
        },
      );
      final dropped = reply?['dropped'] == true;
      final copied = reply?['copied'] == true;
      if (!active.gesture.isCompleted) {
        active.gesture.complete((dropped: dropped, copied: copied));
      }
      return ExplorerDragSession(active.finished.future);
    } catch (_) {
      _release(active);
      rethrow;
    }
  }

  /// Ends the native gesture (IDropSource returns cancel) without waiting.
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
      case 'finished':
        final dropped = args['dropped'] == true;
        final effect = args['effect'];
        final errors = args['errors'];
        final delivered = args['delivered'];
        if (!finished.isCompleted) {
          finished.complete(
            ExplorerDragReport(
              dropped: dropped,
              effect: effect is int ? effect : 0,
              errors: errors is int ? errors : 0,
              delivered: [
                if (delivered is List)
                  for (final value in delivered)
                    if (value is int) value,
              ],
            ),
          );
        }
        // The gesture result itself arrives through the startDrag reply; a
        // cancelled drag may report here first.
        if (!gesture.isCompleted) {
          gesture.complete((dropped: dropped, copied: false));
        }
        ExplorerDragHost._release(this);
        return null;
      default:
        throw MissingPluginException();
    }
  }
}
