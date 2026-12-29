import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import '../platform/explorer_export.dart';
import '../prototype/model.dart';
import '../src/rust/api.dart' as rust;
import 'explorer_drag_handoff.dart';
import 'model.dart';

void validateExplorerExportName(String name) {
  for (var i = 0; i < name.length; i++) {
    final unit = name.codeUnitAt(i);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (++i >= name.length ||
          name.codeUnitAt(i) < 0xdc00 ||
          name.codeUnitAt(i) > 0xdfff) {
        throw StateError('文件名包含无效Unicode');
      }
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      throw StateError('文件名包含无效Unicode');
    }
  }
  if (name.isEmpty ||
      name.length > 255 ||
      name == '.' ||
      name == '..' ||
      name.endsWith('.') ||
      name.endsWith(' ') ||
      name.runes.any((r) => r < 32 || r == 127 || r >= 0xd800 && r <= 0xdfff) ||
      RegExp(r'[<>:\"/\\|?*]').hasMatch(name) ||
      RegExp(r'^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[1-9¹²³]|LPT[1-9¹²³])$')
          .hasMatch(name.split('.').first.trimRight().toUpperCase())) {
    throw StateError('所选远端名称不能安全映射到Windows；请使用下载并明确选择本地名称');
  }
}

class ExplorerExportCancelled extends StateError {
  ExplorerExportCancelled() : super('Explorer接收已取消');
}

/// One descriptor as the engine enumerates it (mirrors the FRB DTO).
class ExplorerExportEntry {
  const ExplorerExportEntry({
    required this.node,
    required this.name,
    required this.directory,
    required this.bytes,
  });
  final int node;
  final String name;
  final bool directory;
  final int bytes;
}

/// Engine operations behind one drag-out. Tasks are registered per selected
/// root; nothing is downloaded until the shell asks for a stream.
abstract interface class ExplorerExportBackend {
  Future<String> begin({
    required int id,
    required int generation,
    required String path,
    required String name,
    required bool folder,
  });
  Future<List<ExplorerExportEntry>> inventory(String task);
  Future<void> deliver(String task);
  Future<String> open(String task, int node);
  Future<Uint8List> read(String stream, int offset, int length);
  Future<void> close(String stream);
  Future<void> finish(String task, {required String outcome, String? error});
  Future<void> cancel(String task);
}

class LiveExplorerExportBackend implements ExplorerExportBackend {
  const LiveExplorerExportBackend();
  @override
  Future<String> begin({
    required int id,
    required int generation,
    required String path,
    required String name,
    required bool folder,
  }) => rust.beginExplorerExport(
    id: id,
    generation: generation,
    path: path,
    name: name,
    folder: folder,
  );
  @override
  Future<List<ExplorerExportEntry>> inventory(String task) async => [
    for (final d in await rust.explorerExportInventory(task: task))
      ExplorerExportEntry(
        node: d.node,
        name: d.name,
        directory: d.directory,
        bytes: d.bytes,
      ),
  ];
  @override
  Future<void> deliver(String task) async =>
      rust.beginExplorerDelivery(task: task);
  @override
  Future<String> open(String task, int node) =>
      rust.openExplorerStream(task: task, node: node);
  @override
  Future<Uint8List> read(String stream, int offset, int length) =>
      rust.readExplorerStream(stream: stream, offset: offset, length: length);
  @override
  Future<void> close(String stream) => rust.closeExplorerStream(stream: stream);
  @override
  Future<void> finish(String task, {required String outcome, String? error}) =>
      rust.finishExplorerExport(task: task, outcome: outcome, error: error);
  @override
  Future<void> cancel(String task) => rust.cancelExplorerExport(task: task);
}

/// Largest single pull per native IStream::Read; one FRB round trip each.
const explorerExportChunk = 64 * 1024;
const explorerExportMaxEntries = 32768;
typedef ExplorerDragStarter = Future<ExplorerDragSession> Function({
  required List<ExplorerVirtualFile> files,
  required ExplorerDragSource source,
});

class _Task {
  _Task(this.id, this.name, this.folder, this.bytes);
  final String id, name;
  final bool folder;

  /// Size the client knew at selection time (null: unknown). Only plain
  /// files with a known size can be offered to the shell without first
  /// waiting for the engine's remote scan.
  final int? bytes;
  bool delivered = false;
  Future<void>? resolving, delivering;
}

class _Entry {
  _Entry(this.task, this.descriptor, {this.node = -1});
  final _Task task;
  final ExplorerExportEntry descriptor;

  /// Engine plan node for `open`; -1 until the lazy inventory resolved it.
  int node;
}

/// One gesture: one task per selected root, one native data object for all of
/// them. Shell requests map to engine streams; the end report finalizes every
/// task from the engine's own byte accounting, never from the drop effect.
///
/// Two hand-off modes. With a directory (or an unknown size) in the
/// selection the descriptors must come from the engine's remote scan, so the
/// native gesture waits for it (`prepare`). Plain files with a known size are
/// fully described by the client already: the gesture starts at once and the
/// engine registration (inventory + delivery + open) happens on the shell's
/// first pull, inside the native stream's bounded first Read. That removes
/// the SFTP round trips between the pointer leaving the window and
/// DoDragDrop — the seconds during which Explorer shows no "copy" cursor.
class ExplorerExportDelivery implements ExplorerDragSource {
  ExplorerExportDelivery(
    this.backend, {
    this.startDrag = ExplorerDragHost.start,
  });
  final ExplorerExportBackend backend;
  final ExplorerDragStarter startDrag;
  final _tasks = <_Task>[];
  final entries = <_Entry>[];
  final _rust = <int, String>{};
  final _reads = <int, int>{};
  bool _prepared = false, _ended = false, _lazy = false;
  ExplorerDragSession? _session;

  /// True when the descriptors were offered from the client (plain files with
  /// a known size) and the engine registration is deferred to the first pull.
  bool get lazy => _lazy;

  Future<void> add({
    required int id,
    required int generation,
    required String path,
    required String name,
    required bool folder,
    int? bytes,
  }) async {
    final task = await backend.begin(
      id: id,
      generation: generation,
      path: path,
      name: name,
      folder: folder,
    );
    _tasks.add(_Task(task, name, folder, bytes));
  }

  /// Enumerates descriptors only; large trees keep the pointer held.
  ///
  /// Fast hand-off: when every root is a plain file with a known size, the
  /// descriptors are the client's own (validated names, no duplicates) and
  /// no remote round trip precedes the gesture; the engine inventory is
  /// cross-checked on the first pull ([open]). Otherwise the recursive scan
  /// runs to completion here, as before.
  Future<void> prepare() async {
    if (_tasks.isEmpty || _tasks.length > 128) {
      throw StateError('请选择1–128个文件或目录');
    }
    final roots = <String>{};
    for (final task in _tasks) {
      validateExplorerExportName(task.name);
      if (!roots.add(task.name.toUpperCase())) {
        throw StateError('所选名称在Windows中重复');
      }
    }
    if (_tasks.every(
      (task) => !task.folder && task.bytes != null && task.bytes! >= 0,
    )) {
      for (final task in _tasks) {
        entries.add(
          _Entry(
            task,
            ExplorerExportEntry(
              node: -1,
              name: task.name,
              directory: false,
              bytes: task.bytes!,
            ),
          ),
        );
      }
      _lazy = true;
      _prepared = true;
      return;
    }
    final seen = <String>{};
    for (final task in _tasks) {
      final items = await backend.inventory(task.id);
      if (items.isEmpty || items.first.directory != task.folder) {
        throw StateError('拖出源类型已改变，请刷新后重新选择');
      }
      for (final item in items) {
        if (item.name.length > 259 ||
            item.name.isEmpty ||
            item.bytes < 0 ||
            item.directory && item.bytes != 0) {
          throw StateError('Explorer描述符名称或长度无效');
        }
        for (final component in item.name.split('\\')) {
          validateExplorerExportName(component);
        }
        if (!seen.add(item.name.toUpperCase())) {
          throw StateError('所选名称在Windows中重复');
        }
        entries.add(_Entry(task, item, node: item.node));
      }
    }
    if (entries.length > explorerExportMaxEntries) {
      throw StateError('所选目录超过Explorer描述符总容量');
    }
    _prepared = true;
  }

  List<ExplorerVirtualFile> get files => [
    for (final entry in entries)
      ExplorerVirtualFile(
        name: entry.descriptor.name,
        bytes: entry.descriptor.bytes,
        directory: entry.descriptor.directory,
      ),
  ];

  /// Runs the native gesture; returns when it ended. The session's `finished`
  /// later carries the shell's report for [end]. The engine's delivery phase
  /// starts before the gesture for scanned trees and on the first pull for
  /// the fast hand-off (the engine requires the scan first).
  Future<ExplorerDragSession> start() async {
    if (!_prepared || _session != null) throw StateError('拖出尚未准备好或已经开始');
    if (!_lazy) {
      for (final task in _tasks) {
        await _deliver(task);
      }
    }
    return _session = await startDrag(files: files, source: this);
  }

  /// Fast hand-off: resolves the engine's plan node for a client-described
  /// entry on its first pull. The engine's inventory must agree with what the
  /// shell was offered (name, type and size): a file that changed since the
  /// listing is refused, never served truncated. One attempt per task:
  /// concurrent pulls share it, and a refusal stays a refusal.
  Future<void> _resolve(_Entry entry) async {
    if (entry.node >= 0) return;
    final task = entry.task;
    await (task.resolving ??= () async {
      final items = await backend.inventory(task.id);
      final item = items.length == 1 ? items.single : null;
      if (item == null ||
          item.directory ||
          item.name != entry.descriptor.name) {
        ExplorerDragHost.trace(
          ExplorerDragTrace(
            stage: 'pull_source_changed',
            stream: items.length,
            bytes: item?.bytes ?? -1,
            isFailed: true,
          ),
        );
        throw StateError('拖出源类型已改变，请刷新后重新选择');
      }
      if (item.bytes != entry.descriptor.bytes) {
        ExplorerDragHost.trace(
          ExplorerDragTrace(
            stage: 'pull_source_resized',
            stream: items.length,
            bytes: entry.descriptor.bytes,
            count: item.bytes,
            isFailed: true,
          ),
        );
        throw StateError('源文件在拖出前已改变，请刷新列表后重新拖出');
      }
      entry.node = item.node;
      ExplorerDragHost.trace(
        ExplorerDragTrace(
          stage: 'pull_resolved',
          stream: item.node,
          bytes: item.bytes,
        ),
      );
    }());
  }

  /// One delivery phase per task: concurrent pulls share it, a failure lets
  /// a later pull or the end report try once more.
  Future<void> _deliver(_Task task) async {
    if (task.delivered) return;
    final pending = task.delivering ??= backend.deliver(task.id);
    try {
      await pending;
      task.delivered = true;
    } catch (_) {
      if (identical(task.delivering, pending)) task.delivering = null;
      rethrow;
    }
  }

  @override
  Future<void> open(int index, int stream) async {
    if (_ended || index < 0 || index >= entries.length) {
      throw StateError('Explorer数据流已结束');
    }
    final entry = entries[index];
    if (entry.descriptor.directory) throw StateError('目录不提供数据流');
    final watch = Stopwatch()..start();
    try {
      await _resolve(entry);
      await _deliver(entry.task);
      final id = await backend.open(entry.task.id, entry.node);
      if (_ended) {
        await backend.close(id).catchError((Object _) {});
        throw StateError('Explorer数据流已结束');
      }
      _rust[stream] = id;
      ExplorerDragHost.trace(
        ExplorerDragTrace(
          stage: 'pull_opened',
          index: index,
          stream: stream,
          durationMs: watch.elapsedMilliseconds,
          bytes: entry.descriptor.bytes,
        ),
      );
    } catch (_) {
      ExplorerDragHost.trace(
        ExplorerDragTrace(
          stage: 'pull_open_failed',
          index: index,
          stream: stream,
          durationMs: watch.elapsedMilliseconds,
          isFailed: true,
        ),
      );
      rethrow;
    }
  }

  @override
  Future<Uint8List> read(int stream, int offset, int length) async {
    final id = _rust[stream];
    if (id == null || _ended) throw StateError('Explorer数据流已结束');
    if (offset < 0 || length <= 0) throw StateError('Explorer读取请求无效');
    final watch = Stopwatch()..start();
    try {
      final bytes = await backend.read(
        id,
        offset,
        length.clamp(1, explorerExportChunk),
      );
      final calls = _reads[stream] = (_reads[stream] ?? 0) + 1;
      // First pull and then every 64 reads (4 MiB): latency and offset.
      if (calls % 64 == 1) {
        ExplorerDragHost.trace(
          ExplorerDragTrace(
            stage: 'pull_read',
            stream: stream,
            durationMs: watch.elapsedMilliseconds,
            bytes: offset + bytes.length,
            count: calls,
          ),
        );
      }
      return bytes;
    } catch (_) {
      ExplorerDragHost.trace(
        ExplorerDragTrace(
          stage: 'pull_read_failed',
          stream: stream,
          durationMs: watch.elapsedMilliseconds,
          bytes: offset,
          count: (_reads[stream] ?? 0) + 1,
          isFailed: true,
        ),
      );
      rethrow;
    }
  }

  @override
  void released(int stream, int index) {
    final id = _rust.remove(stream);
    if (id != null) {
      unawaited(backend.close(id).catchError((Object _) {}));
    }
  }

  /// How the delivery ended, as one fixed stage word. `dropped` plus an
  /// untaken pull (no stream ever requested) is distinguished from a gesture
  /// the user cancelled (never dropped) and from a delivery the queue
  /// stopped: the three look identical in the queue ("cancelled") but have
  /// different causes.
  static ({String stage, bool failed}) endStage(ExplorerDragReport report) {
    if (report.errors > 0) return (stage: 'end_read_failed', failed: true);
    return switch (report.end) {
      ExplorerDragEnd.explorerDone => (
        stage: 'end_explorer_done',
        failed: false,
      ),
      ExplorerDragEnd.explorerReleased => (
        stage: 'end_released',
        failed: false,
      ),
      ExplorerDragEnd.explorerAborted => (stage: 'end_aborted', failed: true),
      ExplorerDragEnd.noPullTimeout => (stage: 'end_no_pull', failed: true),
      ExplorerDragEnd.idleTimeout => (stage: 'end_idle', failed: true),
      ExplorerDragEnd.cancelled =>
        report.dropped
            ? (stage: 'end_cancelled', failed: false)
            : (stage: 'end_not_dropped', failed: false),
      ExplorerDragEnd.notYet => (stage: 'end_unfinished', failed: true),
    };
  }

  /// The shell let go. Final state is decided by the engine from delivered
  /// bytes; `errors` always record a failure instead of a silent end.
  ///
  /// `outcome` only classifies what the shell did: it accepted the drop and
  /// performed COPY → `complete` (the engine downgrades it to Cancelled
  /// unless every byte was read, i.e. until EOF). Never dropped or the queue
  /// cancelled it → `cancelled`. A native bound running out (no pull, idle)
  /// changes nothing here: the engine's byte accounting names the real state.
  Future<void> end(ExplorerDragReport report) async {
    _ended = true;
    final ended = endStage(report);
    ExplorerDragHost.trace(
      ExplorerDragTrace(
        stage: ended.stage,
        stream: report.streams,
        hr: report.endHr,
        ms: report.firstReadMs,
        durationMs: report.totalMs,
        bytes: report.delivered.fold(0, (sum, bytes) => sum + bytes),
        count: report.readCalls,
        effect: report.effect,
        isFailed: ended.failed,
      ),
    );
    final outcome = report.errors > 0
        ? 'failed'
        : report.dropped &&
              report.copied &&
              report.end != ExplorerDragEnd.cancelled
        ? 'complete'
        : 'cancelled';
    final error = report.errors > 0
        ? '资源管理器未能完整读取数据（${report.errors} 次读取失败）；请在资源管理器窗口查看错误'
        : null;
    // Fast hand-off, drop accepted, nothing pulled: register the delivery
    // now so the engine records the task as unread ("未请求数据流") exactly
    // like the scanned path, instead of silently dropping it.
    if (_lazy &&
        report.dropped &&
        report.streams == 0 &&
        report.end != ExplorerDragEnd.cancelled) {
      for (final entry in entries) {
        try {
          await _resolve(entry);
          await _deliver(entry.task);
        } catch (_) {
          ExplorerDragHost.trace(
            const ExplorerDragTrace(
              stage: 'end_register_failed',
              isFailed: true,
            ),
          );
        }
      }
    }
    Object? failure;
    for (final task in _tasks) {
      try {
        await backend.finish(task.id, outcome: outcome, error: error);
      } catch (error) {
        ExplorerDragHost.trace(
          ExplorerDragTrace(
            stage: 'end_finish_failed',
            count: _tasks.indexOf(task),
            isFailed: true,
          ),
        );
        failure ??= error;
      }
    }
    for (final id in _rust.values.toList()) {
      await backend.close(id).catchError((Object _) {});
    }
    _rust.clear();
    if (failure != null) throw failure;
  }

  /// Explicit stop from the queue or exit: engine tasks end now, in-flight
  /// native reads fail, and a gesture still in progress is cancelled.
  Future<void> cancel() async {
    ExplorerDragHost.trace(
      ExplorerDragTrace(
        stage: 'app_cancel',
        count: _tasks.length,
        isFailed: false,
      ),
    );
    Object? failure;
    for (final task in _tasks) {
      try {
        await backend.cancel(task.id);
      } catch (error) {
        failure ??= error;
      }
    }
    try {
      await ExplorerDragHost.cancelGesture();
    } catch (error) {
      failure ??= error;
    }
    if (failure != null) throw failure;
  }

  /// The gesture never reached the shell: tasks are discarded, not recorded.
  Future<void> abandon() => cancel();

  /// Waits (bounded) for the shell to let go after [cancel]; the engine has
  /// already finalized every task, so this only bounds native leftovers.
  Future<void> release() async {
    final session = _session;
    if (session == null) return;
    await session.finished.timeout(
      const Duration(seconds: 10),
      onTimeout: () => const ExplorerDragReport(
        dropped: false,
        effect: 0,
        errors: 0,
        delivered: [],
      ),
    );
  }
}

/// Flutter owns in-app file moves and terminal path drops. Crossing the client
/// edge hands the SAME pointer gesture to Windows as a virtual-file drag:
/// descriptors only, content pulled by Explorer after the drop.
class ExplorerExportDrag extends StatefulWidget {
  const ExplorerExportDrag({
    super.key,
    required this.model,
    required this.source,
    required this.selection,
    this.canCapture,
    required this.child,
  });
  final LiveWorkbenchModel model;
  final LiveTerminalSession source;
  final List<DemoFile> Function() selection;

  /// Editing guard for the handoff lease capture: while it returns false,
  /// the pointer stays with the widget tree (e.g. the row's inline rename
  /// editor) and no native export gesture is ever captured.
  final bool Function()? canCapture;
  final Widget child;
  @override
  State<ExplorerExportDrag> createState() => _ExplorerExportDragState();
}

class _ExportGesture {
  _ExportGesture(this.lease, this.source, this.files)
    : nativeId = source.controller.id,
      generation = source.controller.generation;
  final ExplorerDragLease lease;
  final LiveTerminalSession source;
  final List<DemoFile> files;
  final int? nativeId;
  final int generation;

  /// Inventory and task registration started as soon as the pointer moved
  /// past the slop inside the client, so the remote scan overlaps the gesture
  /// instead of delaying DoDragDrop once the pointer crosses the window edge.
  ExplorerExportDelivery? delivery;
  Future<void>? preparation;

  /// The button came back up before any handoff: whatever the preparation
  /// registered is discarded, not reported.
  bool discarded = false;
}

/// The primary pointer captured at mouse-down (mirrors the handoff's own
/// lease) so preparation can start on the first drag-like move. The watch
/// stamps every stage of this gesture from the press, which is where the
/// user perceives the delay before Explorer shows "copy".
class _Pressed {
  _Pressed(this.pointer, this.origin, this.gesture)
    : watch = Stopwatch()..start();
  final int pointer;
  final Offset origin;
  final _ExportGesture gesture;
  final Stopwatch watch;
  bool preparing = false;
}

class _ExplorerExportDragState extends State<ExplorerExportDrag> {
  _Pressed? _pressed;

  @override
  void dispose() {
    _pressed = null;
    super.dispose();
  }

  _ExportGesture? _capture(ExplorerDragLease lease) {
    if (!(widget.canCapture?.call() ?? false)) return null;
    final gesture = _ExportGesture(lease, widget.source, _selection());
    _pressed = _Pressed(lease.pointer, lease.origin, gesture);
    ExplorerDragHost.trace(
      ExplorerDragTrace(stage: 'captured', count: gesture.files.length),
    );
    return gesture;
  }

  List<DemoFile> _selection() => widget
      .selection()
      .map(
        (f) => DemoFile(
          f.id,
          f.name,
          folder: f.folder,
          symlink: f.symlink,
          byteSize: f.byteSize,
        ),
      )
      .toList(growable: false);

  void _move(PointerEvent event) {
    final pressed = _pressed;
    if (pressed == null ||
        pressed.preparing ||
        pressed.pointer != event.pointer ||
        (event.position - pressed.origin).distance <
            (event.kind == PointerDeviceKind.mouse
                ? kPrecisePointerHitSlop
                : kTouchSlop)) {
      return;
    }
    pressed.preparing = true;
    final gesture = pressed.gesture;
    if (gesture.lease.released || gesture.lease.handedOff) return;
    ExplorerDragHost.trace(
      ExplorerDragTrace(
        stage: 'prepare_started',
        ms: pressed.watch.elapsedMilliseconds,
      ),
    );
    final preparation = _prepare(gesture);
    // Errors surface when the pointer leaves (or are dropped with the
    // gesture); this keeps the future observed in the meantime.
    unawaited(preparation.then((_) {}, onError: (Object _) {}));
  }

  void _end(PointerEvent event) {
    final pressed = _pressed;
    if (pressed == null || pressed.pointer != event.pointer) return;
    _pressed = null;
    if (!pressed.preparing) return;
    unawaited(_discard(pressed.gesture));
  }

  /// Registration and inventory for [gesture], once per gesture, tracked by
  /// the model so application exit waits for it.
  Future<void> _prepare(_ExportGesture gesture) {
    return gesture.preparation ??= widget.model.runTransferSubmission(() async {
      final delivery = gesture.delivery ??= ExplorerExportDelivery(
        const LiveExplorerExportBackend(),
      );
      final watch = Stopwatch()..start();
      for (final file in gesture.files) {
        _check(gesture);
        await delivery.add(
          id: gesture.nativeId!,
          generation: gesture.generation,
          path: file.id,
          name: file.name,
          folder: file.folder,
          bytes: file.byteSize,
        );
      }
      _check(gesture);
      await delivery.prepare();
      // Everything Explorer may ask during the hover is known now: no Dart
      // round trip happens between DoDragDrop starting and the drop. With
      // plain files the descriptors are the client's own (`prepared_fast`,
      // no remote wait); a tree needed the engine's scan (`prepared`).
      ExplorerDragHost.trace(
        ExplorerDragTrace(
          stage: delivery.lazy ? 'prepared_fast' : 'prepared',
          durationMs: watch.elapsedMilliseconds,
          bytes: delivery.files.fold(0, (sum, file) => sum + file.bytes),
          count: gesture.files.length,
        ),
      );
    });
  }

  /// The button came back up before the pointer left the client: the tasks
  /// never reached the shell, so they are cancelled (the engine drops a
  /// task that never started delivering) rather than left "waiting".
  Future<void> _discard(_ExportGesture gesture) async {
    gesture.discarded = true;
    ExplorerDragHost.trace(const ExplorerDragTrace(stage: 'discarded'));
    final delivery = gesture.delivery;
    if (delivery == null) return;
    try {
      await gesture.preparation;
    } catch (_) {}
    if (gesture.lease.handedOff) return;
    await delivery.abandon().catchError((Object _) {});
  }

  /// Why the gesture can no longer be exported, as a fixed number for the
  /// trace: 1 lease released, 2 closing, 3 session gone, 4 disconnected,
  /// 5 generation changed, 6 selection changed.
  int _checkFailure(_ExportGesture gesture) {
    final model = widget.model;
    final source = gesture.source;
    if (gesture.lease.released) return 1;
    if (!mounted || model.isClosing) return 2;
    if (!model.sessions.contains(source)) return 3;
    if (!source.controller.connected) return 4;
    if (gesture.nativeId == null ||
        source.controller.id != gesture.nativeId ||
        source.controller.generation != gesture.generation) {
      return 5;
    }
    return 6;
  }

  void _check(_ExportGesture gesture) {
    final model = widget.model;
    final source = gesture.source;
    if (gesture.lease.released ||
        !mounted ||
        model.isClosing ||
        !model.sessions.contains(source) ||
        !source.controller.connected ||
        gesture.nativeId == null ||
        source.controller.id != gesture.nativeId ||
        source.controller.generation != gesture.generation) {
      throw ExplorerExportCancelled();
    }
    for (final file in gesture.files) {
      if (!source.files.any(
        (current) =>
            current.id == file.id &&
            current.name == file.name &&
            current.folder == file.folder &&
            !current.symlink,
      )) {
        throw StateError('拖出来源已改变，请重新选择');
      }
    }
  }

  Future<void> _export(_ExportGesture gesture, Offset at) async {
    final model = widget.model;
    var registered = false;
    try {
      _check(gesture);
      final files = gesture.files;
      if (files.isEmpty || files.length > 128) {
        throw StateError('请选择1–128个文件或目录');
      }
      final names = <String>{};
      for (final file in files) {
        if (file.symlink) throw StateError('拖出不跟随符号链接');
        validateExplorerExportName(file.name);
        if (!names.add(file.name.toUpperCase())) {
          throw StateError('所选名称在Windows中重复');
        }
      }
      if (!ExplorerDragHost.supported) {
        throw StateError('当前平台不支持虚拟文件拖出');
      }
      ExplorerDragHost.trace(
        ExplorerDragTrace(
          stage: 'handoff',
          count: files.length,
          bytes: files.where((f) => f.folder).length,
        ),
      );
      // Usually already running since the slop; the inventory (SFTP channel
      // open + stat, several round trips) must be complete before DoDragDrop
      // so the hover never waits on Dart. Plain files skip it (fast hand-off).
      final preparation = _prepare(gesture);
      try {
        await preparation;
      } catch (_) {
        // Released while still preparing: not an error worth a report.
        if (gesture.lease.released || gesture.discarded) {
          throw ExplorerExportCancelled();
        }
        rethrow;
      }
      final delivery = gesture.delivery!;
      _check(gesture);
      if (!mounted) throw ExplorerExportCancelled();
      // Registered before the gesture: exit or "结束所有Explorer交付" can
      // stop the source streams while Explorer is still pulling.
      model.registerExplorerExport(
        delivery,
        cancel: delivery.cancel,
        release: delivery.release,
      );
      registered = true;
      gesture.lease.handedOff = true;
      // Cancel only the Flutter avatar; the physical button remains held for
      // DoDragDrop. Delivery survives source-widget disposal.
      GestureBinding.instance.cancelPointer(gesture.lease.pointer);
      final session = await delivery.start();
      ExplorerDragHost.trace(
        ExplorerDragTrace(stage: 'gesture_started', count: files.length),
      );
      unawaited(model.refreshTransfers());
      // The startDrag reply only ends the gesture; Explorer pulls the
      // streams afterwards. `finished` is the delivery's own end.
      unawaited(
        session.finished.then(
          (report) async {
            try {
              await delivery.end(report);
            } catch (error) {
              model.reportOperation(StateError('Explorer拖出结束未确认：$error'));
            } finally {
              model.unregisterExplorerExport(delivery);
              if (!model.isClosing) await model.refreshTransfers();
            }
          },
          onError: (Object error) {
            model.reportOperation(StateError('Explorer拖出结束未确认：$error'));
            model.unregisterExplorerExport(delivery);
          },
        ),
      );
    } catch (error) {
      if (registered) model.unregisterExplorerExport(gesture.delivery!);
      await gesture.delivery?.abandon().catchError((Object _) {});
      if (error is! ExplorerExportCancelled) {
        ExplorerDragHost.trace(
          ExplorerDragTrace(
            stage: 'export_failed',
            count: _checkFailure(gesture),
            isFailed: true,
          ),
        );
        model.reportOperation(StateError('无法开始Explorer拖出：$error'));
      } else {
        // A cancelled hand-off (button released before the pointer left,
        // session gone) is a user action, not a failure; the reason code
        // still tells which check stopped it.
        ExplorerDragHost.trace(
          ExplorerDragTrace(
            stage: 'handoff_cancelled',
            count: _checkFailure(gesture),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => ExplorerDragHandoff<_ExportGesture>(
    enabled: Platform.isWindows,
    capture: _capture,
    onLeave: _export,
    // Innermost listener: sees the same pointer events as the handoff and
    // starts the remote preparation on the first drag-like move, discards
    // it when the button comes back up inside the client.
    child: Listener(
      onPointerMove: _move,
      onPointerUp: _end,
      onPointerCancel: _end,
      child: widget.child,
    ),
  );
}
