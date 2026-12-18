import 'dart:convert';

import 'image_upload_task.dart';

import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:super_clipboard/super_clipboard.dart' as clipboard;
import 'package:super_native_extensions/raw_clipboard.dart' as raw;

import '../app_notice.dart';
import '../src/rust/api.dart' as rust;
import 'model.dart';
import 'terminal_paths.dart' show quoteRemotePath;

const maxClipboardImageBytes = 64 * 1024 * 1024;

/// Bounded encoded PNG stream, without decoding or keeping a Dart image/cache.
/// Exposed for deterministic stream/error/cancellation tests without an OS clipboard.
Future<void> writeClipboardImageStream(
  Stream<List<int>> stream,
  File target,
  bool Function() current, {
  int? total,
}) async {
  if (total != null && (total < 8 || total > maxClipboardImageBytes)) {
    throw StateError('剪贴板图片须不超过64MiB');
  }
  final sink = target.openWrite();
  var done = 0;
  try {
    await for (final chunk in stream) {
      if (!current()) throw StateError('原终端已改变，图片粘贴已取消');
      done += chunk.length;
      if (done > maxClipboardImageBytes) throw StateError('剪贴板图片超过64MiB，未上传');
      sink.add(chunk);
      await sink.flush();
    }
    if (done < 8 || total != null && done != total) {
      throw StateError('剪贴板图片内容不完整，未上传');
    }
  } finally {
    await sink.close();
  }
}

Future<bool> readClipboardPng(File target, bool Function() current) async {
  if (Platform.isWindows &&
      !await const MethodChannel('hspterm/prototype_window')
          .invokeMethod<bool>('clipboardHasImage')
          .then((value) => value == true)) {
    return false;
  }
  // Explicit ownership is important: SystemClipboard.read() leaves disposal
  // to finalizers, retaining native DIB/PNG snapshots during allocation bursts.
  final reader = await raw.ClipboardReader.instance.newClipboardReader();
  try {
    final items = await reader.getItems();
    final info = await raw.DataReaderItem.getItemInfo(items);
    for (final item in info) {
      final data = clipboard.DataReader.forItemInfo(item);
      if (!data.canProvide(clipboard.Formats.png)) continue;
      final result = Completer<bool>();
      final progress = data.getFile(
        clipboard.Formats.png,
        (file) async {
          try {
            await writeClipboardImageStream(
              file.getStream(),
              target,
              current,
              total: file.fileSize,
            );
            result.complete(true);
          } catch (error, stack) {
            file.close();
            result.completeError(error, stack);
          }
        },
        onError: (error) {
          if (!result.isCompleted) result.completeError(error);
        },
      );
      if (progress == null && !result.isCompleted) result.complete(false);
      return await result.future;
    }
    return false;
  } finally {
    await reader.dispose();
  }
}

typedef ClipboardImageReader = Future<bool> Function(File, bool Function());
typedef ClipboardImageUploader = Future<String> Function(int, int, String);
typedef ClipboardImageCanceller = Future<bool> Function(int, int, String);
typedef ClipboardImagePaster = Future<void> Function(int, int, String);

/// Original focus/id/generation stay pinned over clipboard and network awaits.
/// No ordinary text clipboard path is changed by adding this separate action.
Future<void> pasteClipboardImage(
  BuildContext context,
  LiveWorkbenchModel model,
  LiveTerminalSession source, {
  ClipboardImageReader? read,
  ClipboardImageUploader? upload,
  ClipboardImagePaster? paste,
  ClipboardImageCanceller? cancel,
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
  if (id == null || !current()) throw StateError('请先聚焦已连接的SSH终端');
  if (!model.beginImagePaste(source.id)) return;
  Directory? directory;
  final task = ImageUploadTask(
    source.id,
    source.host.name,
    hostId: source.host.id,
  );
  Timer? progressTimer;
  Future<void>? progressWork;
  var observing = true, polling = false;
  String? localImage;
  bool uploading = false, cancellationAccepted = false;
  Future<void> requestCancellation() async {
    if (!uploading || cancellationAccepted || localImage == null) return;
    cancellationAccepted =
        await (cancel?.call(id, generation, localImage!) ??
            rust.cancelClipboardImage(
              id: id,
              generation: generation,
              localPath: localImage!,
            ));
  }

  task.onCancel = () async {
    model.publishImageUpload(task);
    await requestCancellation();
  };
  void poll() {
    if (!observing || polling || localImage == null) return;
    if (model.isClosing) {
      progressTimer?.cancel();
      return;
    }
    polling = true;
    progressWork = () async {
      try {
        if (task.cancelRequested) await requestCancellation();
        final raw =
            await (progressReader?.call(id, generation, localImage!) ??
                rust.clipboardImageProgress(
                  id: id,
                  generation: generation,
                  localPath: localImage!,
                ));
        if (!observing || model.isClosing) return;
        task.apply(jsonDecode(raw) as Map<String, dynamic>);
        model.publishImageUpload(task);
      } catch (_) {
        // Progress is advisory; the owned upload remains the authority for
        // completion/error. Keep its last acknowledged snapshot on failure.
      } finally {
        polling = false;
      }
    }();
  }

  try {
    await model.runTransferSubmission(() async {
      directory = await Directory.systemTemp.createTemp(
        'hspterm-clipboard-image-',
      );
      final file = File(
        '${directory!.path}${Platform.pathSeparator}clipboard.png',
      );
      // Probe the clipboard BEFORE publishing a queue tile: with no readable
      // image the paste is a quiet no-op and nothing is enqueued.
      if (!await (read ?? readClipboardPng)(file, current)) return;
      if (!current()) throw StateError('原终端已改变，未上传图片');
      localImage = file.path;
      task.total = await file.length();
      if (task.cancelRequested) return;
      task.state = '等待上传';
      model.publishImageUpload(task);
      if (upload == null || progressReader != null) {
        progressTimer = Timer.periodic(
          const Duration(milliseconds: 250),
          (_) => poll(),
        );
      }
      uploading = true;
      final path =
          await (upload?.call(id, generation, file.path) ??
              rust.uploadClipboardImage(
                id: id,
                generation: generation,
                localPath: file.path,
              ));
      if (!path.startsWith('/') ||
          path.contains('\u0000') ||
          path.contains('\n') ||
          path.contains('\r')) {
        throw StateError('远端返回的图片路径无效，未输入');
      }
      task.path = path;
      // The finished upload keeps its local copy (queue actions can reveal
      // or delete it); failure paths below still clean the temp directory.
      task.localPath = file.path;
      task.done = task.total ?? 0;
      uploading = false;
      task.state = task.cancelRequested ? '已上传，未输入' : '已上传';
      task.ended = true;
      model.publishImageUpload(task);

      if (task.cancelRequested) return;
      if (!current()) {
        if (context.mounted) {
          showAppNotice(
            context,
            '图片已上传，终端已切换；未输入路径',
            level: AppNoticeLevel.warning,
            action: SnackBarAction(
              label: '复制图片路径',
              onPressed: () {
                unawaited(
                  Clipboard.setData(ClipboardData(text: quoteRemotePath(path))),
                );
              },
            ),
          );
        }
        return;
      }
      await controller.enqueueImagePath(generation, () async {
        if (!current()) throw StateError('原终端焦点已改变，未输入图片路径');
        await (paste?.call(id, generation, path) ??
            rust.pasteClipboardImagePath(
              id: id,
              generation: generation,
              path: path,
            ));
      });
      if (context.mounted) {
        showAppNotice(context, '图片已上传并填入路径，未执行', level: AppNoticeLevel.success);
      }
    });
  } catch (error) {
    if (!task.ended) {
      task.error = task.cancelRequested ? '已取消' : '上传失败';
      task.state = task.cancelRequested ? '已取消' : '上传失败';
    }
    if (!task.cancelRequested) rethrow;
  } finally {
    uploading = false;
    task.onCancel = null;
    observing = false;
    progressTimer?.cancel();
    await progressWork;
    if (localImage != null) {
      task.ended = true;
      model.publishImageUpload(task);
    }
    try {
      // A finished upload keeps its local file for reveal/delete; every
      // other outcome removes the temp directory this paste created.
      if (directory != null && task.localPath == null) {
        await directory!.delete(recursive: true);
      }
    } finally {
      model.endImagePaste(source.id);
    }
  }
}
