import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';

import '../app_notice.dart';
import '../platform/local_storage.dart';
import '../platform/touch_shell.dart' show touchShell;
import '../prototype/design.dart' show notice;
import '../prototype/model.dart';
import '../run_log.dart';
import 'local_file_actions.dart' show normalizeLocalPath;
import 'local_files_model.dart';
import 'model.dart' show LiveTerminalSession, LiveWorkbenchModel;

/// The drag payload of the 本地文件 list's rows (desktop): the entries
/// dragged and the directory they were listed in. The icon rail's SFTP entry
/// takes it — a drop uploads them into the current SFTP directory.
class LocalDrag {
  LocalDrag(this.source, List<LocalEntry> entries)
    : entries = List.unmodifiable(entries);
  final LocalDirectory source;
  final List<LocalEntry> entries;
}

/// Whether [session] can take SFTP work now: a live one whose SSH is up and
/// whose SFTP is enabled, a prototype one that is not disconnected.
bool sftpSessionReady(TerminalSession session) => session is LiveTerminalSession
    ? session.controller.connected && session.sftpEnabled
    : !session.disconnected;

/// Whether the session behind a drag / paste is still the one the files were
/// read from: in the workbench, connected, the same connection generation.
/// A refusal is told, never silent.
bool _sessionCurrent(
  BuildContext context,
  WorkbenchModel m,
  TerminalSession session,
  int? generation,
) {
  if (!m.sessions.contains(session) ||
      !sftpSessionReady(session) ||
      (generation != null && generation != session.connectionGeneration)) {
    notice(context, '源会话已断开或已改变，未入队；请重新选择', level: AppNoticeLevel.warning);
    return false;
  }
  return true;
}

/// "下载至本地面板当前目录" — the SFTP list's menu item, a drop on the icon
/// rail's 本地文件 entry and the panel's 粘贴 of a remote copy all land here:
/// [files] of [session] download into the directory the 本地文件 panel shows
/// now through the usual transfer queue — a folder is one recursive task,
/// like 下载. A panel that never opened this run, or one standing where no
/// filesystem path reaches, gets the default download directory instead and
/// the notice says so. 下载 (the folder picker) is untouched. Once every task
/// settled, the store announces it with 打开所在位置 (see
/// `LocalFilesController.watchDownloads`); the watch lives on the store, so
/// it outlives the panel that queued the tasks. [generation] is the
/// connection generation the selection was read under, when known.
///
/// Returns the task ids the queue took (empty when nothing was queued: a
/// disconnected session, a refused name, a mock).
Future<List<String>> downloadToLocalPanel(
  BuildContext context,
  WorkbenchModel m,
  TerminalSession session,
  List<DemoFile> files, {
  int? generation,
  bool? touch,
}) async {
  if (files.isEmpty) return const [];
  if (!_sessionCurrent(context, m, session, generation)) return const [];
  final touchShellOn = touch ?? touchShell;
  final store = m.localStore;
  final shown = store.directory;
  final path = shown?.path;
  // The panel's directory only counts where a path reaches it: the app
  // data directory on a desktop, never a URI-only tree. The mock has no
  // paths and queues by name only, so its shown directory counts too.
  final panelDirectory = shown != null && (m.isMock || path != null);
  final directory = path != null
      ? normalizeLocalPath(path)
      : await store.downloadDirectory();
  if (!context.mounted) return const [];
  final label = panelDirectory
      ? '本地文件 › ${shown.displayPath}'
      : '默认目录「${store.backend.appRoot.name}」';
  if (m.isMock) {
    for (final file in files) {
      m.addTransfer(file.name, upload: false, folder: file.folder);
    }
    notice(
      context,
      panelDirectory ? '已加入模拟下载队列 → $label' : '本地文件面板未打开；已加入模拟下载队列 → $label',
    );
    return const [];
  }
  // A refusal (a name the target cannot take, a session that changed, a
  // partial acceptance) is reported like every panel failure — the menu
  // item's future has no other listener — never an unhandled error.
  List<String> ids;
  try {
    for (final file in files) {
      if (file.name.isEmpty ||
          file.name == '.' ||
          file.name == '..' ||
          file.name.contains('/') ||
          file.name.contains('\\u0000') ||
          (Platform.isWindows &&
              (RegExp(r'[\\<>:"|?*]').hasMatch(file.name) ||
                  file.name.endsWith('.') ||
                  file.name.endsWith(' ')))) {
        throw StateError('远端文件名不能安全映射到本地，请先在远端重命名');
      }
    }
    ids = await m.submitFileTransfers(
      session,
      files
          .map(
            (file) => LocalTransferRequest(
              '$directory${Platform.pathSeparator}${file.name}',
              file.id,
            ),
          )
          .toList(growable: false),
      generation: session.connectionGeneration,
      upload: false,
    );
  } on LocalTransferSubmissionFailure catch (error) {
    if (context.mounted) {
      notice(
        context,
        '下载未全部入队：已接受 ${error.accepted} 项，其余未入队（会话已变化）',
        level: AppNoticeLevel.warning,
      );
    }
    return const [];
  } on Object catch (error) {
    if (context.mounted) {
      notice(context, '操作失败：$error', level: AppNoticeLevel.error);
    }
    return const [];
  }
  if (!context.mounted) return ids;
  final live = m;
  if (!touchShellOn && live is LiveWorkbenchModel) {
    store.watchDownloads(
      live,
      ids: ids,
      directory: directory,
      label: label,
      tasks: () => live.transferTasks,
      reveal: (path) {
        if (!live.isClosing) live.showLocalFiles(path);
      },
    );
  }
  notice(
    context,
    panelDirectory
        ? '已加入 ${ids.length} 个下载任务 → $label'
        : '本地文件面板未打开；已加入 ${ids.length} 个下载任务 → $label',
  );
  return ids;
}

/// "发送到 SFTP" / a drop on the icon rail's SFTP entry / the SFTP panel's
/// 粘贴 of a local copy: [entries] upload into [remoteDirectory] (the
/// current directory) of [session] — the focused, connected session when
/// null — through the transfer queue. Documents only reachable by URI are
/// copied to the cache first; the copy goes once the task finished.
///
/// Without a connected session with SFTP on, nothing is queued and the
/// notice says why (the app never connects on its own). Returns the task
/// ids the queue took (a mock queues its demo tasks and reports none).
Future<List<String>> uploadLocalEntries(
  BuildContext context,
  WorkbenchModel m,
  LocalFilesController store,
  List<LocalEntry> entries, {
  TerminalSession? session,
  String? remoteDirectory,
  bool? touch,
}) async {
  if (entries.isEmpty) return const [];
  final touchShellOn = touch ?? touchShell;
  final target = session ?? m.focus;
  if (target == null || !sftpSessionReady(target)) {
    notice(context, '没有已连接且已打开 SFTP 的会话；不会自动连接', level: AppNoticeLevel.warning);
    return const [];
  }
  if (!m.sessions.contains(target)) {
    notice(context, '目标会话已关闭，未上传', level: AppNoticeLevel.warning);
    return const [];
  }
  for (final entry in entries.where((e) => e.directory)) {
    if (!m.isMock && store.backend.directPath(entry) == null) {
      notice(
        context,
        '文件夹“${entry.name}”只能通过授权目录读取，无法整体上传；请进入后选择文件',
        level: AppNoticeLevel.warning,
      );
      return const [];
    }
  }
  final generation = target.connectionGeneration;
  final directory = remoteDirectory ?? target.path;
  final requests = await store.uploadRequests(entries, directory);
  if (!context.mounted ||
      !m.sessions.contains(target) ||
      !sftpSessionReady(target) ||
      generation != target.connectionGeneration) {
    store.trackUploads(const [], requests);
    throw StateError('目标会话或目录已改变，未上传');
  }
  if (m.isMock) {
    for (var i = 0; i < requests.length; i++) {
      final remote = requests[i].remote;
      m.addTransfer(
        remote.substring(remote.lastIndexOf('/') + 1),
        upload: true,
        folder: entries[i].directory,
      );
    }
    store.trackUploads(const [], requests);
    notice(
      context,
      touchShellOn
          ? '已加入 ${requests.length} 个模拟上传任务'
          : '模拟：已加入 ${requests.length} 个上传任务 → ${target.host.name} › $directory',
    );
    return const [];
  }
  try {
    final ids = await m.submitFileTransfers(
      target,
      requests,
      generation: generation,
      upload: true,
    );
    store.trackUploads(ids, requests);
    if (context.mounted) {
      notice(
        context,
        '已加入 ${ids.length} 个上传任务 → ${target.host.name} › $directory',
        level: AppNoticeLevel.success,
      );
    }
    return ids;
  } on LocalTransferSubmissionFailure catch (error) {
    store.trackUploads(const [], requests, accepted: error.accepted);
    rethrow;
  }
}

/// Runs [work] (a transfer submission) and reports a failure the way the
/// panels do: told to the user and recorded in the run log — never an
/// unhandled async error from a menu or a drop target.
Future<void> reportTransferSubmission(
  BuildContext context,
  Future<void> Function() work, {
  required String reason,
}) async {
  try {
    await work();
  } catch (error, stack) {
    AppRunLog.instance.event(
      AppLogEvent.operationFailed,
      error: error,
      stack: stack,
      fields: {'kind': 'local', 'reason': reason},
    );
    if (context.mounted) {
      notice(
        context,
        '$reason：${LocalFilesController.describe(error)}',
        level: AppNoticeLevel.warning,
      );
    }
  }
}
