import 'dart:convert';
import 'dart:io';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:super_clipboard/super_clipboard.dart' as clipboard;
import 'package:super_native_extensions/raw_clipboard.dart' as raw;

import '../app_notice.dart';
import '../prototype/model.dart' show LocalTransferRequest, terminalPasteOrigin;
import '../src/rust/api.dart' as rust;
import '../src/rust/transfers.dart' as jobs;
import 'model.dart';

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
  // Only the final segment counts: `pathSegments` keeps the trailing empty
  // segment of a URI ending in "/" (or "/."), which names a directory, and
  // a normalized "/.." leaves the parent as the last real name.
  final segments = uri.pathSegments;
  final segment = segments.isEmpty ? '' : segments.last;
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

typedef ClipboardFileUris = Future<List<Uri>> Function();
typedef ClipboardFileReader = Future<List<ClipboardFileEntry>> Function(
  List<Uri>,
  bool Function(),
);

/// Submits the batch through the model's one submission path; returns the
/// accepted task IDs in request order.
typedef ClipboardFileSubmitter = Future<List<String>> Function(
  int generation,
  List<LocalTransferRequest> requests,
);
typedef ClipboardFilePaster = Future<void> Function(int, int, List<String>);

/// The clipboard files as transfer sources: each entry keeps its own basename
/// (the remote target name) and the user's own file as the local source. The
/// transfer engine reads it like any panel upload, so a pause, retry or
/// restart needs no private copy to survive; a file that vanished before the
/// paste is refused here with its name.
Future<List<ClipboardFileEntry>> readClipboardFiles(
  List<Uri> uris,
  bool Function() current,
) async {
  if (uris.length > maxClipboardFileCount) {
    throw StateError('剪贴板文件超过128个，未上传');
  }
  final out = <ClipboardFileEntry>[];
  for (final uri in uris) {
    if (!current()) throw StateError('原终端已改变，文件粘贴已取消');
    final name = clipboardFileName(uri);
    final file = File(uri.toFilePath());
    if (!await file.exists()) throw StateError('剪贴板文件“$name”已不存在，未上传');
    out.add(ClipboardFileEntry(local: file, name: name));
  }
  return out;
}

/// `directory/name` as one absolute POSIX path.
String remoteTarget(String directory, String name) =>
    '${directory == '/' ? '' : directory}/$name';

/// A remote path the terminal may receive: absolute, bounded, no control
/// characters (the paste side refuses the same).
bool typedRemotePath(String path) =>
    path.startsWith('/') &&
    path.length <= 4096 &&
    !path.codeUnits.any((c) => c < 0x20 || c == 0x7f);

/// Waits until every task of [ids] settled: finished, failed or cancelled (no
/// longer busy), or its record left the queue. A paused task settles too — it
/// never ends by itself and must not hold the paste; the user resumes it from
/// the queue. [stop] ends the wait early (app closing, session gone); the
/// last snapshots seen are returned either way. An ID a fresh read after the
/// submission still does not list belongs to no record: its wait ends too
/// instead of holding the paste forever.
Future<List<jobs.TransferTaskView>> settleTransfers(
  LiveWorkbenchModel model,
  List<String> ids, {
  required bool Function() stop,
  Future<void> Function()? wait,
}) async {
  final wanted = ids.toSet();
  final seen = <String, jobs.TransferTaskView>{};
  final listed = <String>{};
  var pending = ids.toSet();
  // The submission's own refresh already lists its tasks; only an ID that
  // survives one more fresh read without appearing is given up on.
  var refreshed = false;
  while (true) {
    listed.clear();
    for (final task in model.transferTasks) {
      if (!wanted.contains(task.id)) continue;
      seen[task.id] = task;
      listed.add(task.id);
    }
    pending.removeWhere((id) {
      final task = seen[id];
      return task == null ? refreshed : !listed.contains(id) || !task.busy;
    });
    // A snapshot is always taken first, so a stop still returns what the
    // queue last said.
    if (pending.isEmpty || stop()) break;
    if (wait != null) {
      await wait();
    } else {
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    if (model.isClosing) break;
    await model.refreshTransfers();
    refreshed = true;
  }
  return [
    for (final id in ids)
      if (seen[id] != null) seen[id]!,
  ];
}

/// Right-click paste with files on the clipboard (Windows CF_HDROP, Linux
/// text/uri-list): every file becomes an ordinary upload task — local: the
/// clipboard file, remote: the session's CURRENT SFTP directory (never /tmp)
/// plus the file name, origin `terminal_paste` — submitted through the same
/// batch as the file panels and shown in the transfer queue like any upload.
/// The paste waits for those tasks to settle and types the paths of the
/// successful ones once; a failed or cancelled task keeps its record in the
/// queue and types nothing. A focus switch after the uploads keeps the files
/// and offers the paths as a copy action instead.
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
  ClipboardFileSubmitter? submit,
  ClipboardFilePaster? paste,
  Future<void> Function()? wait,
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
  /// alone keeps the batch going, while closing, removal, disconnect or a
  /// generation change stops the wait.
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
  // The one-paste gate stays held until the paths are typed: a second paste
  // (text, image or files) would otherwise interleave with this one's input.
  if (!model.beginImagePaste(source.id)) return true;
  var handled = true;
  try {
    await model.runTransferSubmission(() async {
      final entries = await (read ?? readClipboardFiles)(probed, current);
      if (entries.isEmpty) {
        handled = false;
        return;
      }
      if (!current()) throw StateError('原终端已改变，未上传文件');
      final directory = source.path;
      final requests = [
        for (final entry in entries)
          LocalTransferRequest(
            entry.local.path,
            remoteTarget(directory, entry.name),
          ),
      ];
      final ids =
          await (submit ??
              (generation, requests) => model.submitFileTransfers(
                source,
                requests,
                generation: generation,
                upload: true,
                origin: terminalPasteOrigin,
              ))(generation, requests);
      if (ids.isEmpty) {
        handled = false;
        return;
      }
      // The queue owns the uploads from here: the paste only waits for them
      // to settle and types what succeeded.
      final settled = await settleTransfers(
        model,
        ids,
        stop: () => model.isClosing || !alive(),
        wait: wait,
      );
      final uploaded = [
        for (final task in settled)
          if ((task.state == 'Complete' || task.state == 'CompleteWithSkips') &&
              typedRemotePath(task.remote))
            task.remote,
      ];
      if (uploaded.isEmpty) {
        // A failed upload deserves a pointer to the queue; cancelled tasks
        // were the user's own doing, and a session that went away (or an app
        // closing) leaves its paused tasks in the queue without a notice.
        if (context.mounted &&
            alive() &&
            settled.any((task) => task.state != 'Cancelled')) {
          showAppNotice(
            context,
            '文件上传未成功，未输入路径；请在传输队列查看',
            level: AppNoticeLevel.warning,
          );
        }
        return;
      }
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
        final missed = settled.length - uploaded.length;
        if (missed > 0) {
          showAppNotice(
            context,
            '已填入 ${uploaded.length} 个文件路径，$missed 个未成功（见传输队列）；未执行',
            level: AppNoticeLevel.warning,
          );
        } else {
          showAppNotice(
            context,
            '文件已上传并填入路径，未执行',
            level: AppNoticeLevel.success,
          );
        }
      }
    });
  } finally {
    model.endImagePaste(source.id);
  }
  return handled;
}
