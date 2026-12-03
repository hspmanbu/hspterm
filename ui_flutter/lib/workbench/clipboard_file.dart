import 'dart:convert';
import 'dart:io';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:super_clipboard/super_clipboard.dart' as clipboard;
import 'package:super_native_extensions/raw_clipboard.dart' as raw;

import '../app_notice.dart';
import '../src/rust/api.dart' as rust;
import 'image_upload_task.dart';
import 'model.dart';

/// Matches `hspterm_ssh_core::clipboard_image::MAX_FILE_BYTES` (2 GiB).
const maxClipboardFileBytes = 2 * 1024 * 1024 * 1024;

/// Mirrors the Rust paste-side capacity bound for one file-paste batch.
const maxClipboardFileCount = 128;

class ClipboardFileEntry {
  const ClipboardFileEntry({required this.local, required this.name});
  final File local;
  final String name;
}

/// Windows CF_HDROP and Linux text/uri-list both surface as one
/// `Formats.fileUri` value per clipboard item: the raw reader explodes a
/// multi-file CF_HDROP / uri-list into per-file items, so iterating the items
/// yields every file exactly once.
Future<List<Uri>> clipboardFileUris() async {
  // Explicit ownership: the reader is disposed here instead of relying on
  // finalizers, exactly like the image collection path.
  final reader = await raw.ClipboardReader.instance.newClipboardReader();
  try {
    final items = await reader.getItems();
    final info = await raw.DataReaderItem.getItemInfo(items);
    final out = <Uri>[];
    for (final item in info) {
      final data = clipboard.ClipboardDataReader.forItemInfo(item);
      if (!data.canProvide(clipboard.Formats.fileUri)) continue;
      final uri = await data.readValue<Uri>(clipboard.Formats.fileUri);
      if (uri != null && uri.isScheme('file')) out.add(uri);
    }
    return out;
  } finally {
    await reader.dispose();
  }
}

String clipboardFileName(Uri uri) {
  final segment = uri.pathSegments.lastWhere(
    (s) => s.isNotEmpty,
    orElse: () => '',
  );
  if (segment.isEmpty ||
      utf8.encode(segment).length > 255 ||
      segment == '.' ||
      segment == '..' ||
      segment.contains('/') ||
      segment.codeUnits.any((c) => c < 0x20 || c == 0x7f)) {
    throw StateError('剪贴板文件名无效，未上传');
  }
  return segment;
}

/// Bounded disk-backed copy of one clipboard file without holding the bytes
/// in memory; the same contract as the image stream writer (cancellation +
/// size checks), without the PNG floor so empty files stay valid.
Future<void> writeClipboardFileStream(
  Stream<List<int>> stream,
  File target,
  bool Function() current, {
  int? total,
}) async {
  if (total != null && (total < 0 || total > maxClipboardFileBytes)) {
    throw StateError('剪贴板文件须不超过2GiB');
  }
  final sink = target.openWrite();
  var done = 0;
  try {
    await for (final chunk in stream) {
      if (!current()) throw StateError('原终端已改变，文件粘贴已取消');
      done += chunk.length;
      if (done > maxClipboardFileBytes) {
        throw StateError('剪贴板文件超过2GiB，未上传');
      }
      sink.add(chunk);
      await sink.flush();
    }
    if (total != null && done != total) {
      throw StateError('剪贴板文件内容不完整，未上传');
    }
  } finally {
    await sink.close();
  }
}

typedef ClipboardFileUris = Future<List<Uri>> Function();
typedef ClipboardFileReader = Future<List<ClipboardFileEntry>> Function(
  List<Uri>,
  Directory,
  bool Function(),
);
typedef ClipboardFileUploader = Future<String> Function(
  int,
  int,
  String,
  String,
  String,
);
typedef ClipboardFilePaster = Future<void> Function(int, int, List<String>);
typedef ClipboardFileCanceller = Future<bool> Function(int, int, String);

/// Copies every clipboard file into a fresh temp directory; each entry keeps
/// its own basename (the remote target name) while the local copy is index
/// prefixed so same-named files from different folders never collide.
Future<List<ClipboardFileEntry>> readClipboardFiles(
  List<Uri> uris,
  Directory directory,
  bool Function() current,
) async {
  if (uris.length > maxClipboardFileCount) {
    throw StateError('剪贴板文件超过128个，未上传');
  }
  final out = <ClipboardFileEntry>[];
  for (final uri in uris) {
    final name = clipboardFileName(uri);
    final source = File(uri.toFilePath());
    final target = File(
      '${directory.path}${Platform.pathSeparator}${out.length}-$name',
    );
    await writeClipboardFileStream(
      source.openRead(),
      target,
      current,
      total: await source.length(),
    );
    out.add(ClipboardFileEntry(local: target, name: name));
  }
  return out;
}

/// Right-click paste with files on the clipboard (Windows CF_HDROP, Linux
/// text/uri-list): every file is collected, then uploaded under its own name
/// into the session's CURRENT SFTP directory (never /tmp) through the same
/// one-at-a-time admission, progress and cancellation machinery as the image
/// paste. All files enqueue as their own task tile.
///
/// Returns false when the clipboard holds no readable file URIs — including a
/// failed probe, so the caller can quietly fall back to the ordinary
/// text/image paste.
Future<bool> pasteClipboardFiles(
  BuildContext context,
  LiveWorkbenchModel model,
  LiveTerminalSession source, {
  ClipboardFileUris? uris,
  ClipboardFileReader? read,
  ClipboardFileUploader? upload,
  ClipboardFilePaster? paste,
  ClipboardFileCanceller? cancel,
  Future<String> Function(int, int, String)? progressReader,
}) async {
  final controller = source.controller;
  final id = controller.id, generation = controller.generation;
  bool current() =>
      !model.isClosing &&
      model.focus == source &&
      model.sessions.contains(source) &&
      controller.connected &&
      controller.id == id &&
      controller.generation == generation;

  /// Uploads stay pinned to the original terminal/session: a focus switch
  /// alone keeps the batch going (exactly one pinned upload path, like the
  /// image flow's completed upload), while closing, removal, disconnect or a
  /// generation change stops it hard.
  bool alive() =>
      !model.isClosing &&
      model.sessions.contains(source) &&
      controller.connected &&
      controller.id == id &&
      controller.generation == generation;
  if (id == null || !current()) throw StateError('请先聚焦已连接的SSH终端');
  // Probe BEFORE claiming the one-paste gate: no files is a quiet no-op that
  // falls back to text/image paste. Only the system clipboard itself being
  // unreadable is swallowed here — a broken probe must not break the ordinary
  // text paste — while injected collectors keep their errors observable.
  Future<List<Uri>> probe() async {
    if (uris != null) return uris();
    try {
      return await clipboardFileUris();
    } catch (_) {
      return const [];
    }
  }

  final probed = await probe();
  if (probed.isEmpty) return false;
  if (!model.beginImagePaste(source.id)) return true;
  Directory? directory;
  final tasks = <ImageUploadTask>[];
  Timer? progressTimer;
  Future<void>? progressWork;
  var observing = true, polling = false, handled = true;
  int activeIndex = -1;
  bool uploading = false, cancellationAccepted = false;
  Future<void> requestCancellation(String local) async {
    if (!uploading || cancellationAccepted || local.isEmpty) return;
    cancellationAccepted =
        await (cancel?.call(id, generation, local) ??
            rust.cancelClipboardImage(
              id: id,
              generation: generation,
              localPath: local,
            ));
  }

  void poll() {
    final index = activeIndex;
    if (!observing || polling || index < 0 || index >= tasks.length) return;
    if (model.isClosing) {
      progressTimer?.cancel();
      return;
    }
    polling = true;
    progressWork = () async {
      try {
        final task = tasks[index];
        final local = task.pendingLocal;
        if (task.ended || local == null) return;
        final value =
            await (progressReader?.call(id, generation, local) ??
                rust.clipboardImageProgress(
                  id: id,
                  generation: generation,
                  localPath: local,
                ));
        if (!observing || model.isClosing) return;
        // The progress slot is keyed to the single active upload; only its
        // own task may consume the snapshot.
        task.apply(jsonDecode(value) as Map<String, dynamic>);
        model.publishImageUpload(task);
      } catch (_) {
        // Progress is advisory; the owned upload remains the authority for
        // completion/error. Keep the last acknowledged snapshot on failure.
      } finally {
        polling = false;
      }
    }();
  }

  try {
    await model.runTransferSubmission(() async {
      directory = await Directory.systemTemp.createTemp(
        'hspterm-clipboard-file-',
      );
      final entries = await (read ?? readClipboardFiles)(
        probed,
        directory!,
        current,
      );
      if (entries.isEmpty) {
        handled = false;
        return;
      }
      if (!current()) throw StateError('原终端已改变，未上传文件');
      for (final entry in entries) {
        final task = ImageUploadTask(
          source.id,
          source.host.name,
          name: entry.name,
        )..pendingLocal = entry.local.path;
        task.total = await entry.local.length();
        task.state = '等待上传';
        task.onCancel = () async {
          model.publishImageUpload(task);
          if (activeIndex >= 0 && activeIndex < entries.length) {
            await requestCancellation(entries[activeIndex].local.path);
          }
        };
        tasks.add(task);
      }
      // The whole batch is enqueued up front: every file owns a tile even
      // while earlier ones are still transferring.
      for (final task in tasks) {
        model.publishImageUpload(task);
      }
      if (upload == null || progressReader != null) {
        progressTimer = Timer.periodic(
          const Duration(milliseconds: 250),
          (_) => poll(),
        );
      }
      uploading = true;
      final uploaded = <String>[];
      for (var index = 0; index < entries.length; index++) {
        final entry = entries[index], task = tasks[index];
        if (task.cancelRequested) {
          task.error = '已取消';
          task.state = '已取消';
          task.ended = true;
          model.publishImageUpload(task);
          continue;
        }
        if (!alive()) throw StateError('原终端已改变，未上传文件');
        activeIndex = index;
        try {
          final path =
              await (upload?.call(
                    id,
                    generation,
                    entry.local.path,
                    entry.name,
                    source.path,
                  ) ??
                  rust.uploadClipboardFile(
                    id: id,
                    generation: generation,
                    localPath: entry.local.path,
                    name: entry.name,
                    directory: source.path,
                  ));
          if (!path.startsWith('/') ||
              path.contains('\u0000') ||
              path.contains('\n') ||
              path.contains('\r')) {
            throw StateError('远端返回的文件路径无效，未输入');
          }
          task.path = path;
          task.done = task.total ?? 0;
          task.state = task.cancelRequested ? '已上传，未输入' : '已上传';
          task.ended = true;
          model.publishImageUpload(task);
          if (!task.cancelRequested) uploaded.add(path);
        } finally {
          activeIndex = -1;
          cancellationAccepted = false;
        }
      }
      uploading = false;
      if (uploaded.isEmpty) return;
      if (!current()) {
        if (context.mounted) {
          showAppNotice(
            context,
            '文件已上传，终端已切换；未输入路径',
            level: AppNoticeLevel.warning,
            action: SnackBarAction(
              label: '复制文件路径',
              onPressed: () {
                unawaited(
                  Clipboard.setData(ClipboardData(text: uploaded.join('\n'))),
                );
              },
            ),
          );
        }
        return;
      }
      await controller.enqueueImagePath(generation, () async {
        if (!current()) throw StateError('原终端焦点已改变，未输入文件路径');
        await (paste?.call(id, generation, uploaded) ??
            rust.pasteClipboardFilePaths(
              id: id,
              generation: generation,
              paths: uploaded,
            ));
      });
      if (context.mounted) {
        showAppNotice(context, '文件已上传并填入路径，未执行', level: AppNoticeLevel.success);
      }
    });
  } catch (error) {
    final pending = tasks.where((task) => !task.ended).toList();
    // The first unfinished task is the one the error interrupted: when the
    // user cancelled it, the rest of the batch stops as cancelled too; a
    // genuine failure marks the remaining uploads as failed and rethrows.
    final cancelled = pending.isNotEmpty && pending.first.cancelRequested;
    for (final task in pending) {
      task.error = cancelled || task.cancelRequested ? '已取消' : '上传失败';
      task.state = task.error;
      task.ended = true;
    }
    if (pending.isNotEmpty) model.publishImageUpload(pending.last);
    if (!cancelled) rethrow;
  } finally {
    uploading = false;
    for (final task in tasks) {
      task.onCancel = null;
      if (!task.ended) {
        task.ended = true;
        model.publishImageUpload(task);
      }
    }
    observing = false;
    progressTimer?.cancel();
    await progressWork;
    try {
      // The user's original files stay on disk; this paste's private temp
      // copies always go away (no reveal/delete actions for file tiles).
      if (directory != null) {
        await directory!.delete(recursive: true);
      }
    } finally {
      model.endImagePaste(source.id);
    }
  }
  return handled;
}
