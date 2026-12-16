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
  const _Task(this.id, this.name, this.folder);
  final String id, name;
  final bool folder;
}

class _Entry {
  const _Entry(this.task, this.descriptor);
  final _Task task;
  final ExplorerExportEntry descriptor;
}

/// One gesture: one task per selected root, one native data object for all of
/// them. Shell requests map to engine streams; the end report finalizes every
/// task from the engine's own byte accounting, never from the drop effect.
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
  bool _prepared = false, _ended = false;
  ExplorerDragSession? _session;

  Future<void> add({
    required int id,
    required int generation,
    required String path,
    required String name,
    required bool folder,
  }) async {
    final task = await backend.begin(
      id: id,
      generation: generation,
      path: path,
      name: name,
      folder: folder,
    );
    _tasks.add(_Task(task, name, folder));
  }

  /// Enumerates descriptors only; large trees keep the pointer held.
  Future<void> prepare() async {
    if (_tasks.isEmpty || _tasks.length > 128) {
      throw StateError('请选择1–128个文件或目录');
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
        entries.add(_Entry(task, item));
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
  /// later carries the shell's report for [end].
  Future<ExplorerDragSession> start() async {
    if (!_prepared || _session != null) throw StateError('拖出尚未准备好或已经开始');
    for (final task in _tasks) {
      await backend.deliver(task.id);
    }
    return _session = await startDrag(files: files, source: this);
  }

  @override
  Future<void> open(int index, int stream) async {
    if (_ended || index < 0 || index >= entries.length) {
      throw StateError('Explorer数据流已结束');
    }
    final entry = entries[index];
    if (entry.descriptor.directory) throw StateError('目录不提供数据流');
    final id = await backend.open(entry.task.id, entry.descriptor.node);
    if (_ended) {
      await backend.close(id).catchError((Object _) {});
      throw StateError('Explorer数据流已结束');
    }
    _rust[stream] = id;
  }

  @override
  Future<Uint8List> read(int stream, int offset, int length) async {
    final id = _rust[stream];
    if (id == null || _ended) throw StateError('Explorer数据流已结束');
    if (offset < 0 || length <= 0) throw StateError('Explorer读取请求无效');
    return backend.read(id, offset, length.clamp(1, explorerExportChunk));
  }

  @override
  void released(int stream, int index) {
    final id = _rust.remove(stream);
    if (id != null) {
      unawaited(backend.close(id).catchError((Object _) {}));
    }
  }

  /// The shell let go. Final state is decided by the engine from delivered
  /// bytes; `errors` always record a failure instead of a silent end.
  Future<void> end(ExplorerDragReport report) async {
    _ended = true;
    final outcome = report.errors > 0
        ? 'failed'
        : report.copied
        ? 'complete'
        : 'cancelled';
    final error = report.errors > 0
        ? '资源管理器未能完整读取数据（${report.errors} 次读取失败）；请在资源管理器窗口查看错误'
        : null;
    Object? failure;
    for (final task in _tasks) {
      try {
        await backend.finish(task.id, outcome: outcome, error: error);
      } catch (error) {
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
}

class _ExplorerExportDragState extends State<ExplorerExportDrag> {
  Future<void> _export(_ExportGesture gesture, Offset at) async {
    final model = widget.model;
    final delivery = ExplorerExportDelivery(const LiveExplorerExportBackend());
    var registered = false;
    void check() {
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

    try {
      check();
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
      await model.runTransferSubmission(() async {
        for (final file in files) {
          check();
          await delivery.add(
            id: gesture.nativeId!,
            generation: gesture.generation,
            path: file.id,
            name: file.name,
            folder: file.folder,
          );
        }
        check();
        await delivery.prepare();
      });
      check();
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
      unawaited(model.refreshTransfers());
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
      if (registered) model.unregisterExplorerExport(delivery);
      await delivery.abandon().catchError((Object _) {});
      if (error is! ExplorerExportCancelled) {
        model.reportOperation(StateError('无法开始Explorer拖出：$error'));
      }
    }
  }

  @override
  Widget build(BuildContext context) => ExplorerDragHandoff<_ExportGesture>(
    enabled: Platform.isWindows,
    capture: (lease) => (widget.canCapture?.call() ?? false)
        ? _ExportGesture(
            lease,
            widget.source,
            widget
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
                .toList(growable: false),
          )
        : null,
    onLeave: _export,
    child: widget.child,
  );
}
