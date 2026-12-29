import 'image_upload_task.dart';
import 'transfer_eta.dart';
import 'local_file_actions.dart';
import 'staging_cleanup.dart';
import 'transfer_connections.dart';
import 'queue_groups.dart';

import 'dart:async';
import 'dart:io';

import 'package:collection/collection.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../platform/android_file.dart';
import '../platform/touch_shell.dart';
import '../prototype/design.dart';
import '../prototype/model.dart' show DemoFile, RemoteDeleteResult;

import '../run_log.dart';
import '../src/rust/api.dart' as rust;
import '../src/rust/transfers.dart' as jobs;
import 'file_preview.dart' show openAsMimes, openCachedFileAs;
import 'local_edit_launch.dart';
import 'model.dart';
import 'move_resolution.dart';
import '../app_notice.dart';

class LiveTransferQueue extends StatefulWidget {
  const LiveTransferQueue({super.key, required this.model, this.launchLocal});
  final Future<bool> Function(Uri)? launchLocal;
  final LiveWorkbenchModel model;
  @override
  State<LiveTransferQueue> createState() => _LiveTransferQueueState();
}

class _LiveTransferQueueState extends State<LiveTransferQueue> {
  final selected = <String>{};
  String? expanded, anchor;
  bool imagesOpen = true, editsOpen = true;

  /// Whether a category shows its tasks. A hand toggle is remembered per
  /// category for the session (the model owns the memory, so it survives pane
  /// switches); otherwise "已完成" starts open and the rest closed, and
  /// "进行中" is open exactly while it has tasks (it folds itself when the
  /// last active task leaves, and opens again when the next one arrives).
  bool groupOpen(QueueGroup group, int count) =>
      m.queueSectionsOpen[group.name] ??
      (group == QueueGroup.completed ||
          (group == QueueGroup.active && count > 0));
  void toggleGroup(QueueGroup group, int count) => setState(() {
    m.queueSectionsOpen[group.name] = !groupOpen(group, count);
  });
  LiveWorkbenchModel get m => widget.model;

  /// Last-activity stamps (microseconds) driving the dynamic section order:
  /// whichever category (image uploads / local edits / transfer tasks) most
  /// recently gained a new item, progress or state change renders first.
  /// Equal stamps keep the default order below.
  int _imagesTouched = 0, _editsTouched = 0, _transfersTouched = 0;
  String? _transferSignature;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now().microsecondsSinceEpoch;
    _imagesTouched = _editsTouched = _transfersTouched = now;
    m.localEdits.addListener(_editsChanged);
    m.imageUploadRevision.addListener(_imagesChanged);
  }

  @override
  void dispose() {
    m.localEdits.removeListener(_editsChanged);
    m.imageUploadRevision.removeListener(_imagesChanged);
    super.dispose();
  }

  void _editsChanged() {
    _editsTouched = DateTime.now().microsecondsSinceEpoch;
    if (mounted) setState(() {});
  }

  void _imagesChanged() {
    _imagesTouched = DateTime.now().microsecondsSinceEpoch;
    if (mounted) setState(() {});
  }

  /// Queue action "close all local-edit sessions": repeatable, waits for
  /// in-flight uploads, and explains what happens to unsynced drafts.
  Future<void> _closeAllEdits(List<LocalEditSession> edits) async {
    final unsynced = edits
        .where(
          (e) =>
              e.status == LocalEditStatus.conflicted ||
              e.status == LocalEditStatus.failed ||
              e.status == LocalEditStatus.cancelled,
        )
        .length;
    final context = this.context;
    if (unsynced > 0) {
      final confirmed = await showAppDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          scrollable: true,
          title: const Text('关闭所有本地编辑会话？'),
          content: Text(
            '将关闭全部 ${edits.length} 个编辑会话；其中 $unsynced 个存在未同步的修改，'
            '对应本地草稿会保留在原位置，不再自动同步。正在上传的任务会先完成或安全停止。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('全部关闭'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    await m.localEdits.closeAllActive();
    if (context.mounted) {
      showAppNotice(context, '已关闭全部本地编辑会话', level: AppNoticeLevel.info);
    }
  }

  /// A local-edit task is NOT a download to a user-chosen directory: it is
  /// its own lightweight tile with the edit lifecycle, never the Rust
  /// transfer engine.
  Widget _imageTile(ImageUploadTask task) {
    final total = task.total;
    final progress = total == null
        ? null
        : total == 0
        ? 1.0
        : (task.done / total).clamp(0.0, 1.0);
    final detail =
        '${task.host} · ${task.state}\n${task.path ?? (task.name == null ? '等待远端安全临时目录' : '等待远端目录')}';
    final kept = task.succeeded && task.localPath != null;
    return ListTile(
      dense: true,
      visualDensity: VisualDensity.compact,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10),
      leading: const Icon(Icons.image_outlined, size: 18),
      title: Text(
        '${task.path?.split('/').last ?? task.name ?? '剪贴板图片'} · ${task.state}',
        style: const TextStyle(fontSize: 12),
      ),
      subtitle: Tooltip(
        message: detail,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '${task.host} · ${task.path ?? '准备远端路径'}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10),
            ),
            const SizedBox(height: 3),
            LinearProgressIndicator(
              value: task.ended ? (task.succeeded ? 1 : 0) : progress,
              minHeight: 3,
            ),
            const SizedBox(height: 3),
            Text(
              '${progress == null ? '—' : '${(progress * 100).round()}%'} · ${bytes(task.done)} / ${total == null ? '未知大小' : bytes(total)}',
              style: const TextStyle(fontSize: 10),
            ),
          ],
        ),
      ),
      // Finished uploads keep their local copy: "定位文件" locates the
      // uploaded file in the SFTP panel of the task's own session (exactly
      // like a file-paste task), the folder tool reveals the kept local copy,
      // delete removes only this app's temp file (the model refuses anything
      // outside the hspterm-clipboard-image-* directory).
      trailing: kept
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Tool(
                  Icons.folder_open,
                  '定位文件',
                  () => run(locateImageUploaded(task)),
                ),
                Tool(
                  Icons.folder_zip_outlined,
                  '打开本地位置',
                  () => run(_revealFile(File(task.localPath!))),
                ),
                Tool(
                  Icons.delete_outline,
                  '删除图片',
                  () => run(m.deleteImageUploadLocal(task)),
                ),
              ],
            )
          : !task.ended
          ? Tool(
              Icons.close,
              task.name == null
                  ? (task.cancelRequested ? '正在取消图片上传' : '取消图片上传')
                  : (task.cancelRequested ? '正在取消文件上传' : '取消文件上传'),
              task.cancelRequested ? null : () => run(task.cancel()),
            )
          : null,
    );
  }

  Widget _editTile(LocalEditSession edit) {
    final transferring =
        edit.status == LocalEditStatus.downloading ||
        edit.status == LocalEditStatus.uploading;
    final total = edit.progressTotal;
    final progress = total == null
        ? null
        : total == 0
        ? 1.0
        : (edit.progressDone / total).clamp(0.0, 1.0);
    final failed =
        edit.status == LocalEditStatus.cancelled ||
        edit.status == LocalEditStatus.failed ||
        edit.status == LocalEditStatus.conflicted;
    // Subtitle carries only host + full remote path (task 3a); the same
    // string doubles as the hover Tooltip so a truncated address stays
    // readable (task 3b).
    final subtitle = '${edit.hostLabel} · ${edit.remotePath}';
    return ListTile(
      dense: true,
      visualDensity: VisualDensity.compact,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10),
      leading: const Icon(Icons.edit_document, size: 18),
      title: Text(
        '${edit.displayName}${edit.status == LocalEditStatus.cancelled ? ' · 已取消上传' : ''}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 12),
      ),
      subtitle: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Tooltip(
            message: subtitle,
            child: Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10),
            ),
          ),
          if (transferring) ...[
            const SizedBox(height: 3),
            LinearProgressIndicator(value: progress, minHeight: 3),
            const SizedBox(height: 3),
            Text(
              '${progress == null ? '进度 —' : '${(progress * 100).round()}%'} · '
              '${bytes(edit.progressDone)} / ${total == null ? '未知大小' : bytes(total)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10),
            ),
          ],
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (edit.status == LocalEditStatus.uploading)
            Tool(
              Icons.close,
              edit.cancellingUpload ? '正在取消上传' : '取消上传',
              edit.cancellingUpload ? null : () => run(edit.cancelUpload()),
            ),
          if (failed) Tool(Icons.refresh, '重试上传', () => run(edit.retry())),
          Tool(
            Icons.open_in_new,
            '打开本地文件',
            () => run(_launchLocal(localFileUri(edit.localFile.path))),
          ),
          Tool(
            Icons.folder_open,
            '打开所在文件夹',
            () => run(_revealFile(edit.localFile)),
          ),
          // Direct "end session" action (task 3c): the old overflow menu only
          // repeated the two open actions above plus this close, so it is
          // merged into a single icon reusing the same dispose path.
          Tool(Icons.power_settings_new, '结束编辑会话', () => run(edit.dispose())),
        ],
      ),
    );
  }

  /// Selects the actual file through the runner's Unicode shell API. A failed
  /// selection is reported rather than silently opening an unrelated folder.
  /// Android: a folder on shared storage opens in the system file manager;
  /// an app-private one is invisible to every file manager, so the "本地
  /// 文件" pane shows it instead of a dead error.
  Future<void> _revealFile(File file) async {
    final dir = file.parent.path;
    if (widget.launchLocal != null) {
      await _launchLocal(localFileUri(dir, directory: true));
      return;
    }
    if (Platform.isWindows) {
      if (!file.existsSync()) throw StateError('本地文件已不存在，无法定位');
      await const MethodChannel(
        'hspterm/prototype_window',
      ).invokeMethod<void>('reveal', {'path': normalizeLocalPath(file.path)});
      return;
    }
    await _openLocalDirectory(dir);
  }

  /// Opens a local folder with the system; on the touch shell the "本地文件"
  /// pane shows the folder directly — the phone has no desktop to reveal
  /// into, and an app-private folder is invisible to every file manager.
  Future<void> _openLocalDirectory(String path) async {
    if (touchShell) {
      if (mounted && !m.isClosing) m.showLocalFiles(path);
      return;
    }
    if (androidSafSupported) {
      bool opened;
      try {
        opened = await openLocalUri(
          localFileUri(path, directory: true),
          directory: true,
        );
      } on StateError catch (error) {
        opened = false;
        if (mounted) {
          notice(context, '${error.message}；改为在“本地文件”中打开');
        }
      }
      if (opened) return;
      if (mounted && !m.isClosing) m.showLocalFiles(path);
      return;
    }
    await _launchLocal(localFileUri(path, directory: true));
  }

  Future<void> _launchLocal(Uri uri) async {
    final opened = await (widget.launchLocal?.call(uri) ?? openLocalUri(uri));
    if (!opened) throw StateError('系统未打开本地文件或目录');
  }

  /// "打开文件" of a downloaded file. A suffix the app can classify opens
  /// with its association; an unknown one never goes to the system's guess
  /// (Android would hand it to the package installer): the touch shell asks
  /// "打开为" (text / audio-video / package / other) and reuses the preview
  /// opener's MIME candidates, Windows shows the system "打开方式" picker.
  Future<void> _openLocalFile(String path) async {
    if (unknownFileSuffix(path.split(RegExp(r'[\\/]')).last)) {
      if (touchShell && androidSafSupported) {
        final choice = await _chooseOpenAs(path);
        if (choice == null || !mounted) return;
        await openCachedFileAs(
          path,
          openAsMimes(choice, DemoFile('', path.split(RegExp(r'[\\/]')).last)),
        );
        return;
      }
      if (Platform.isWindows) {
        await showSystemOpenWith(path);
        return;
      }
    }
    await _launchLocal(localFileUri(path));
  }

  /// The touch shell's "打开为" chooser for a file the system cannot
  /// classify; null when dismissed.
  Future<String?> _chooseOpenAs(String path) => showAppDialog<String>(
    context: context,
    builder: (dialog) => AlertDialog(
      scrollable: true,
      title: Text('打开为…'),
      content: Text(
        '不知道该用什么应用打开“${path.split(RegExp(r'[\\/]')).last}”。请选择一种类型：',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog),
          child: const Text('取消'),
        ),
        for (final (value, label) in const [
          ('text', '文本文件'),
          ('media', '音视频文件'),
          ('package', '安装包'),
          ('other', '其他'),
        ])
          TextButton(
            key: ValueKey('queue-open-as-$value'),
            onPressed: () => Navigator.pop(dialog, value),
            child: Text(label),
          ),
      ],
    ),
  );

  bool _canOpenDownload(jobs.TransferTaskView task) =>
      !task.upload &&
      !task.busy &&
      task.sourceRemote == null &&
      task.remoteTransport != 'explorer_drag' &&
      (task.state == 'Complete' ||
          task.folder && task.state == 'CompleteWithSkips');

  Future<void> _openDownload(
    jobs.TransferTaskView task, {
    bool reveal = false,
  }) async {
    if (!_canOpenDownload(task)) throw StateError('当前任务尚未完成本地下载');
    final type = await FileSystemEntity.type(task.local, followLinks: false);
    if (task.folder
        ? type != FileSystemEntityType.directory
        : type != FileSystemEntityType.file) {
      throw StateError('下载文件或目录已不存在，或已被替换');
    }
    if (task.folder) {
      await _openLocalDirectory(task.local);
    } else if (reveal) {
      await _revealFile(File(task.local));
    } else {
      await _openLocalFile(task.local);
    }
  }

  final _operations = <String>{};

  /// Task IDs that already had their conflict dialog auto-opened once; a
  /// later task refresh with conflicts resolves through the same dialog.
  final _conflictPrompted = <String>{};
  bool _autoPromptRunning = false;
  List<jobs.TransferTaskView> get tasks {
    final native = (m.focus as LiveTerminalSession?)?.controller.id;
    final mine = m.transferTasks
        .where(
          (t) =>
              m.allTasks ||
              (native != null &&
                  (t.terminalId == native || t.sourceTerminalId == native)),
        )
        .toList();
    // Newest task first (task 1): the engine reports jobs oldest→newest, so
    // the queue renders the reversed list — a task enqueued later shows on
    // top within every section. Reversal is deterministic per snapshot, so
    // ordering stays stable across refreshes.
    return mine.reversed.toList();
  }

  bool ended(jobs.TransferTaskView t) => groupEnded(transferGroup(t));
  bool uncertainMove(jobs.TransferTaskView t) =>
      t.remoteMovePhase == 'Intent' && !t.busy;
  String label(jobs.TransferTaskView t) {
    if (t.remoteTransport == 'explorer_drag') {
      return switch (t.state) {
        'Scanning' => '正在枚举目录',
        'Waiting' => '描述符就绪 · 等待放置',
        'Running' => '交付中 · 资源管理器控制',
        'Complete' => '已交付 · 目标由Explorer确认',
        'Cancelled' => '已取消 · 目标由Explorer管理',
        'Failed' => '交付失败',
        _ => t.state,
      };
    }
    if (t.remoteMovePhase == 'UserEnded') return '已人工结束 · 结果未判定';
    if (uncertainMove(t)) {
      return t.remoteOperation == 'relocate' ? '来源删除结果未确认' : '移动结果未确认';
    }
    final base = switch (t.state) {
      'Waiting' => '等待中',
      'Scanning' => '正在扫描',
      'Running' => '传输中',
      'Paused' => '已暂停',
      'Failed' => '失败',
      'Partial' => '部分完成 / 待处理',
      'Complete' => '已完成',
      // Completed with skipped items is still completed; the badge icon and
      // its tooltip carry the skipped count.
      'CompleteWithSkips' => '已完成',
      'Cancelled' => '已取消',
      'Stopping' => '正在停止',
      'Cleaning' => '检查 / 清理暂存',
      'RetiringSource' => '清理已复制来源',
      _ => t.state,
    };
    if (t.state == 'Cancelled' && t.discarded > 0) {
      return '$base · 已删除 ${t.discarded} 个文件';
    }
    return base;
  }

  /// The status icon before the name: one glyph per state so a waiting task
  /// reads as waiting inside 进行中, a completed-with-skips task carries a
  /// badge, and the tooltip spells out what the glyph means.
  (IconData, IconData?, String) statusIcon(jobs.TransferTaskView t) {
    if (t.state == 'CompleteWithSkips') {
      return (
        Icons.check_circle_outline,
        Icons.redo,
        '已完成 · 跳过 ${t.skipped} 项',
      );
    }
    if (t.state == 'Cancelled' && t.discarded > 0) {
      return (
        Icons.cancel_outlined,
        Icons.delete_outline,
        '已取消 · 已删除 ${t.discarded} 个文件',
      );
    }
    return switch (t.state) {
      'Waiting' => (Icons.hourglass_empty, null, '等待中'),
      'Scanning' => (Icons.manage_search, null, '正在扫描'),
      'Running' => (Icons.sync, null, '传输中'),
      'Stopping' => (Icons.sync, null, '正在停止'),
      'Paused' => (Icons.pause_circle_outline, null, '已暂停'),
      'Failed' || 'Partial' => (Icons.error_outline, null, '失败'),
      'Complete' => (Icons.check_circle_outline, null, '已完成'),
      'Cancelled' => (Icons.cancel_outlined, null, '已取消'),
      'Cleaning' => (Icons.cleaning_services_outlined, null, '检查 / 清理暂存'),
      'RetiringSource' => (Icons.cleaning_services_outlined, null, '清理已复制来源'),
      _ => (Icons.help_outline, null, t.state),
    };
  }

  Widget _statusGlyph(jobs.TransferTaskView t, Color color) {
    final (icon, badge, tip) = statusIcon(t);
    return Tooltip(
      message: tip,
      child: SizedBox(
        width: 14,
        height: 14,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Icon(icon, size: 13, color: color),
            if (badge != null)
              Positioned(
                right: -4,
                bottom: -3,
                child: Container(
                  padding: const EdgeInsets.all(1),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surface,
                    shape: BoxShape.circle,
                  ),
                  child: Icon(badge, size: 8, color: color),
                ),
              ),
          ],
        ),
      ),
    );
  }

  String bytes(int n) => n < 1024
      ? '$n B'
      : n < 1048576
      ? '${(n / 1024).toStringAsFixed(1)} KiB'
      : '${(n / 1048576).toStringAsFixed(1)} MiB';
  void run(Future<void> work) => unawaited(
    work.catchError((Object error) {
      if (mounted) {
        notice(context, '传输操作失败：$error', level: AppNoticeLevel.error);
      }
    }),
  );
  Future<void> action(
    jobs.TransferTaskView t,
    String command, {
    int? node,
    String? rename,
  }) async {
    if (!_operations.add(t.id)) return;
    if (mounted) setState(() {});
    try {
      await m.controlTransfer(t, command, node: node, rename: rename);
    } finally {
      _operations.remove(t.id);
      if (mounted) setState(() {});
    }
  }

  Future<void> chooseConnections(jobs.TransferTaskView task) async {
    if (!_operations.add(task.id)) return;
    if (mounted) setState(() {});
    try {
      final chosen = await showTransferConnections(context, m, task);
      if (!mounted || chosen == null || m.isClosing) return;
      await m.controlTransfer(
        task,
        'continue',
        sourceConnection: chosen.source,
        targetConnection: chosen.target,
      );
    } finally {
      _operations.remove(task.id);
      if (mounted) setState(() {});
    }
  }

  Future<void> inspectMove(jobs.TransferTaskView task) async {
    if (!_operations.add(task.id)) return;
    if (mounted) setState(() {});
    try {
      await showMoveResolution(context, m, task);
    } finally {
      _operations.remove(task.id);
      if (mounted) setState(() {});
    }
  }

  /// "全部重试" of the 失败 category: every failed task retries its failed
  /// items (a relocate continues its source retirement); an unconfirmed move
  /// result is never resent, and one task's refusal (no connected session)
  /// does not stop the others — the first failure is reported at the end.
  Future<void> _retryAll(List<jobs.TransferTaskView> failed) async {
    Object? failure;
    var unchecked = 0;
    for (final t in failed) {
      if (t.busy) continue;
      if (uncertainMove(t)) {
        unchecked++;
        continue;
      }
      try {
        await action(
          t,
          t.remoteOperation == 'relocate' && t.sourceDeletionsTotal != null
              ? 'continue'
              : 'retry',
        );
      } catch (error) {
        failure ??= error;
      }
    }
    if (unchecked > 0 && mounted) {
      notice(
        context,
        '$unchecked 个移动结果未确认，请单独检查；未重发',
        level: AppNoticeLevel.warning,
      );
    }
    if (failure != null) throw failure;
  }

  /// The tasks a menu or header command applies to: the whole selection when
  /// the clicked task is part of it, otherwise that one task.
  List<jobs.TransferTaskView> selectionFor(jobs.TransferTaskView t) {
    if (!selected.contains(t.id)) return [t];
    return tasks.where((x) => selected.contains(x.id)).toList();
  }

  /// [list] with the tasks still waiting for a slot first, keeping the
  /// given order inside each part. A pause or cancel of a waiter is one
  /// engine call that returns once the waiter has left the queue, so the
  /// slot a running task frees afterwards cannot start a task the same
  /// command was about to stop anyway (uploads and downloads share the
  /// queue, so the rule covers both).
  List<jobs.TransferTaskView> waitingFirst(List<jobs.TransferTaskView> list) =>
      [
        ...list.where(transferWaiting),
        ...list.where((t) => !transferWaiting(t)),
      ];

  /// Cancel ends tasks for good: the core deletes every destination the task
  /// created (partially downloaded local files, uploaded remote files and
  /// their directories; never a file that existed before). A task that
  /// already moved bytes — or is big enough to, or is a server-to-server move
  /// — asks first and names the deletion; a small task that moved nothing
  /// cancels directly. Pause keeps the transferred part for a resume.
  /// Returns whether the cancel was issued (a declined confirmation issues
  /// nothing).
  Future<bool> cancelTasks(List<jobs.TransferTaskView> targets) async {
    if (targets.isEmpty) return false;
    if (targets.any(cancelNeedsConfirmation)) {
      final created = targets.fold(0, (sum, t) => sum + t.createdFiles);
      final confirmed = await confirm(
        context,
        '取消 ${targets.length} 个任务并删除已传输的文件？',
        '将停止传输并删除本任务已产生的文件：本地已下载的部分文件、远端已上传的文件或临时文件'
            '${created > 0 ? '（本任务已创建 $created 个文件）' : ''}。只删除本任务创建的文件，不改动其他文件。'
            '如需保留已传部分以便续传，请改用“暂停”。跨服务器移动已经确认删除的来源不会恢复；未知删除须单独检查，不能重发。',
        accept: '取消并删除',
        danger: true,
      );
      if (!confirmed || !mounted) return false;
    }
    var issued = false;
    // Waiting tasks go first: one that started on the slot a cancelled
    // running task frees would have created files to delete as well.
    for (final t in waitingFirst(targets.where((t) => !ended(t)).toList())) {
      if (mounted) await action(t, 'cancel');
      issued = true;
    }
    return issued;
  }

  /// "移除记录" of a menu selection. A failed task keeps its checkpoint until
  /// it is cancelled, so those cancel first — which also deletes the files the
  /// task created, after the usual confirmation — and only then go; an ended
  /// record simply drops.
  Future<void> removeRecords(List<jobs.TransferTaskView> targets) async {
    final pending = targets.where((t) => !ended(t)).toList();
    if (pending.isNotEmpty && !await cancelTasks(pending)) return;
    if (mounted) await m.removeTransferTasks(targets);
  }

  /// The connected original session of a terminal paste task; its SFTP panel
  /// locates or deletes the uploaded files. Never another host, never a
  /// connection of our own.
  LiveTerminalSession? _pasteSession(jobs.TransferTaskView t) =>
      chooseTransferConnection(
        m.sessions.cast<LiveTerminalSession>(),
        focus: m.focus as LiveTerminalSession?,
        hostId: t.hostId,
        preferredId: t.terminalId,
        preferredGeneration: t.terminalGeneration,
      );

  /// A finished terminal paste whose remote destination can be located: the
  /// whole task succeeded (a skipped item means a same-named file existed
  /// before and was left alone, so there is nothing of this task's to find).
  bool _canLocateUploaded(jobs.TransferTaskView t) =>
      terminalPaste(t) &&
      t.sourceRemote == null &&
      transferGroup(t) == QueueGroup.completed &&
      !t.busy;

  /// A finished terminal paste whose uploaded destination can be deleted from
  /// the queue: only a task that wrote every item — one that skipped a
  /// same-named file leaves a destination the task never created, which must
  /// not go with "删除已上传文件".
  bool _canDeleteUploaded(jobs.TransferTaskView t) =>
      _canLocateUploaded(t) && t.state == 'Complete' && t.skipped == 0;

  /// "定位文件" of a finished terminal paste: the SFTP panel of the task's own
  /// connected session navigates to the uploaded file and selects it.
  Future<void> locateUploaded(jobs.TransferTaskView t) async {
    if (!_operations.add(t.id)) return;
    if (mounted) setState(() {});
    try {
      if (!_canLocateUploaded(t)) {
        throw StateError('只有已完成的终端粘贴任务可以定位已上传的文件');
      }
      final s = _pasteSession(t);
      if (s == null || !s.controller.connected) {
        throw StateError('请先手动连接原主机，再定位已上传的文件；不会自动连接');
      }
      await m.locateTerminalPath(s, t.remote);
    } finally {
      _operations.remove(t.id);
      if (mounted) setState(() {});
    }
  }

  /// The connected session a finished clipboard-image upload belongs to: its
  /// original tab, else any connected tab of the same saved host (the
  /// transfer tasks' rule). Never another host, never a new connection.
  LiveTerminalSession? _imageSession(ImageUploadTask task) {
    final sessions = m.sessions.cast<LiveTerminalSession>();
    final original = sessions
        .where(
          (s) =>
              s.id == task.session &&
              s.controller.id != null &&
              s.controller.connected,
        )
        .firstOrNull;
    if (original != null) return original;
    final hostId = task.hostId;
    return hostId == null
        ? null
        : chooseTransferConnection(
            sessions,
            focus: m.focus as LiveTerminalSession?,
            hostId: hostId,
            preferredId: null,
            preferredGeneration: null,
          );
  }

  /// "定位文件" of a finished clipboard-image upload: the SFTP panel of the
  /// task's own connected session reloads the uploaded file's directory and
  /// selects the file, exactly like a file-paste task's locate.
  Future<void> locateImageUploaded(ImageUploadTask task) async {
    final path = task.path;
    if (!task.succeeded || path == null) {
      throw StateError('只有已完成的图片上传任务可以定位已上传的文件');
    }
    final s = _imageSession(task);
    if (s == null) {
      throw StateError('请先手动连接原主机，再定位已上传的图片；不会自动连接');
    }
    await m.locateTerminalPath(s, path);
  }

  /// "删除已上传文件" of finished terminal paste tasks (one or many): after a
  /// confirmation naming every destination, each task's own connected session
  /// deletes what the task uploaded through the SFTP panel's batched delete,
  /// then the records whose files actually went are removed. A destination
  /// the server refused keeps its record and is reported.
  Future<void> deleteUploaded(List<jobs.TransferTaskView> targets) async {
    final list = targets.where(_canDeleteUploaded).toList();
    if (list.isEmpty) return;
    final bySession = <LiveTerminalSession, List<jobs.TransferTaskView>>{};
    for (final t in list) {
      final s = _pasteSession(t);
      if (s == null || !s.controller.connected) {
        throw StateError('请先手动连接原主机，再删除已上传的文件；不会自动连接');
      }
      bySession.putIfAbsent(s, () => []).add(t);
    }
    final paths = list.map((t) => t.remote).toList();
    final confirmed = await confirm(
      context,
      list.length > 1
          ? '删除 ${list.length} 个任务已上传的文件？'
          : '删除已上传的“${list.single.name}”？',
      '将通过原会话永久删除这些远端文件：\n${paths.take(8).join('\n')}${paths.length > 8 ? '\n…等共 ${paths.length} 项' : ''}\n'
      '此操作不可撤销，不会移入回收站；删除后移除对应的任务记录。',
      accept: '删除并移除记录',
      danger: true,
      autofocusAccept: true,
    );
    if (!confirmed || !mounted) return;
    final removed = <jobs.TransferTaskView>[];
    final refused = <String>[];
    for (final entry in bySession.entries) {
      final RemoteDeleteResult result;
      try {
        result = await m.deleteRemotePaths(
          entry.key,
          entry.value.map((t) => t.remote).toList(),
        );
      } catch (error, stack) {
        // One session's refusal (its connection changed before the batch)
        // must not abandon the other sessions' files; its records stay and
        // its paths count as not deleted.
        AppRunLog.instance.event(
          AppLogEvent.fileDeleteFailed,
          terminal: entry.key.controller.id,
          generation: entry.key.controller.generation,
          count: entry.value.length,
          error: error,
          stack: stack,
          fields: {'kind': 'uploaded', 'result': 'refused'},
        );
        refused.addAll(entry.value.map((t) => t.remote));
        continue;
      }
      AppRunLog.instance.event(
        AppLogEvent.fileDelete,
        terminal: entry.key.controller.id,
        generation: entry.key.controller.generation,
        count: entry.value.length,
        fields: {
          'kind': 'uploaded',
          'succeeded': result.succeeded.length,
          'failed': result.failed.length,
          'result': result.fullySucceeded ? 'ok' : 'partial',
        },
      );
      final gone = result.succeeded.toSet();
      removed.addAll(entry.value.where((t) => gone.contains(t.remote)));
      refused.addAll(result.failed.map((failure) => failure.path));
    }
    if (removed.isNotEmpty) await m.removeTransferTasks(removed);
    final message = refused.isEmpty
        ? '已删除 ${removed.length} 个已上传文件并移除记录'
        : '删除了 ${removed.length} 个已上传文件，${refused.length} 项未能删除（记录已保留）：${refused.take(3).join('、')}${refused.length > 3 ? '…' : ''}';
    final level = refused.isEmpty
        ? AppNoticeLevel.success
        : AppNoticeLevel.warning;
    if (!mounted) {
      // The queue view moved on while the batch ran; the outcome must still
      // reach the user through the process-wide quiet channel, never a
      // silent "nothing happened" after a confirmed destructive operation.
      quietNoticeNotifier.value = QuietNotice(
        message,
        level,
        DateTime.now(),
        null,
      );
      return;
    }
    notice(context, message, level: level, popup: refused.isEmpty);
  }

  /// [targets] defaults to the multi-selection. A category header passes its
  /// own tasks instead: "全部暂停" (进行中), "全部继续" (已暂停) and "全部取消"
  /// then act on that one category, whatever the selection is, and the
  /// category's existing per-task rules (Explorer-paced drag-outs are
  /// neither paused nor continued) still apply to each member.
  ///
  /// "全部暂停" covers the tasks still waiting for a slot exactly like the
  /// running ones, and reaches them first (see [waitingFirst]): each pause
  /// is one engine call that completes before the next, and pausing a
  /// waiter removes its queue ticket, so the slot a running task frees on
  /// its own pause has nothing left to start. Paused the other way round,
  /// the first running task to stop would hand its slot to a waiter that
  /// was never paused, and that task would upload.
  Future<void> batch(
    String command, [
    List<jobs.TransferTaskView>? targets,
  ]) async {
    final list = (targets ?? tasks)
        .where(
          (t) =>
              (targets != null || selected.contains(t.id)) &&
              (command == 'cancel' || command == 'remove'
                  ? true
                  : !ended(t) &&
                        // Explorer-paced drag-outs are never paused/continued.
                        (command != 'pause' &&
                                command != 'continue' &&
                                command != 'retry' ||
                            t.remoteTransport != 'explorer_drag')),
        )
        .toList();
    if (command == 'cancel') {
      await cancelTasks(list);
      return;
    }
    if (command == 'remove') return run(m.removeTransferTasks(list));
    var unchecked = 0;
    for (final t in command == 'pause' ? waitingFirst(list) : list) {
      if (uncertainMove(t) && (command == 'continue' || command == 'retry')) {
        unchecked++;
        continue;
      }
      if ((command == 'pause' && !t.busy) ||
          (command != 'pause' && command != 'cancel' && t.busy)) {
        continue;
      }
      await action(
        t,
        command == 'retry' &&
                t.remoteOperation == 'relocate' &&
                t.sourceDeletionsTotal != null
            ? 'continue'
            : command,
      );
    }
    if (unchecked > 0 && mounted) {
      notice(
        context,
        '$unchecked 个移动结果未确认，请单独检查；未重发',
        level: AppNoticeLevel.warning,
      );
    }
  }

  void select(jobs.TransferTaskView t) {
    final list = tasks;
    if (HardwareKeyboard.instance.isShiftPressed &&
        list.any((t) => t.id == anchor)) {
      final a = list.indexWhere((t) => t.id == anchor), b = list.indexOf(t);
      selected.addAll(
        list.sublist(a < b ? a : b, (a > b ? a : b) + 1).map((t) => t.id),
      );
    } else if (HardwareKeyboard.instance.isControlPressed) {
      if (!selected.add(t.id)) selected.remove(t.id);
      anchor = t.id;
    } else {
      selected
        ..clear()
        ..add(t.id);
      anchor = t.id;
    }
    setState(() {});
  }

  /// The task menu follows the task's category (and acts on the whole
  /// selection when the task is part of one): 进行中 → 暂停/取消 (a task still
  /// waiting for a slot pauses like a running one and then shows under
  /// 已暂停), 已暂停 → 继续/取消, 失败 → 重试/取消并清理, 已完成 →
  /// 打开文件/打开所在位置/移除记录, 已取消 → 移除记录/重新开始. Right-click
  /// on the desktop; a long-press on the touch shell.
  ///
  /// A terminal paste's upload (marked 终端粘贴) is an ordinary task in the
  /// same categories, with its own operations: no pause or cross-session
  /// continue (the paste waits for the task), 进行中 → 取消, 已完成 → 定位文件/
  /// 删除已上传文件/移除记录, 失败 → 重试/移除记录.
  Future<void> menu(Offset at, jobs.TransferTaskView t) async {
    if (!selected.contains(t.id)) select(t);
    final count = selectionFor(t).length;
    final many = count > 1 ? '（$count 个）' : '';
    final group = transferGroup(t);
    final paste = terminalPaste(t) && t.sourceRemote == null;
    final deletable = selectionFor(t).where(_canDeleteUploaded).toList();
    final items = <PopupMenuEntry<String>>[
      if (uncertainMove(t))
        DeskMenuItem(
          value: 'inspect-move',
          child: Text(
            t.remoteOperation == 'relocate' ? '检查未确认的来源删除…' : '检查未确认移动…',
          ),
        ),
      if (t.remoteTransport == 'explorer_drag' && m.hasPendingExternalDelivery)
        const DeskMenuItem(
          value: 'end-explorer',
          child: Text('结束所有Explorer交付…'),
        ),
      if (group == QueueGroup.active) ...[
        // A shell-paced drag cannot be paused; Explorer owns its progress.
        // A waiting task pauses like a running one: its queue ticket goes
        // with the pause, so no later free slot starts it.
        if (!paste && t.remoteTransport != 'explorer_drag')
          DeskMenuItem(value: 'pause', child: Text('暂停$many')),
        if (!paste &&
            !t.busy &&
            !uncertainMove(t) &&
            t.remoteTransport != 'explorer_drag')
          const DeskMenuItem(
            value: 'choose-connections',
            child: Text('选择连接继续此任务…'),
          ),
        DeskMenuItem(value: 'cancel', child: Text('取消$many')),
      ],
      if (group == QueueGroup.paused) ...[
        if (!uncertainMove(t))
          DeskMenuItem(value: 'continue', child: Text('继续$many')),
        if (!paste &&
            !t.busy &&
            !uncertainMove(t) &&
            t.remoteTransport != 'explorer_drag')
          const DeskMenuItem(
            value: 'choose-connections',
            child: Text('选择连接继续此任务…'),
          ),
        DeskMenuItem(value: 'cancel', child: Text('取消$many')),
      ],
      if (group == QueueGroup.failed) ...[
        if (!uncertainMove(t))
          DeskMenuItem(value: 'retry', child: Text('重试$many')),
        if (t.conflicts > 0 && !t.busy)
          const DeskMenuItem(value: 'conflicts', child: Text('处理本任务同名冲突…')),
        if (paste)
          DeskMenuItem(value: 'remove', child: Text('移除记录$many'))
        else
          DeskMenuItem(value: 'cancel', child: Text('取消并清理$many')),
      ],
      if (group == QueueGroup.completed) ...[
        if (_canOpenDownload(t)) ...[
          DeskMenuItem(
            value: 'open-local',
            child: Text(t.folder ? '打开目录' : '打开文件'),
          ),
          if (!t.folder)
            const DeskMenuItem(value: 'reveal-local', child: Text('打开所在位置')),
        ],
        if (_canLocateUploaded(t))
          const DeskMenuItem(value: 'locate-remote', child: Text('定位文件')),
        if (deletable.isNotEmpty)
          DeskMenuItem(
            value: 'delete-uploaded',
            child: Text(
              deletable.length > 1
                  ? '删除已上传文件（${deletable.length} 个）'
                  : '删除已上传文件',
            ),
          ),
        DeskMenuItem(value: 'remove', child: Text('移除记录$many')),
      ],
      if (group == QueueGroup.cancelled) ...[
        DeskMenuItem(value: 'remove', child: Text('移除记录$many')),
        if (count == 1 &&
            t.sourceRemote == null &&
            t.remoteTransport != 'explorer_drag')
          const DeskMenuItem(value: 'restart', child: Text('重新开始')),
      ],
    ];
    final command = await showMenu<String>(
      context: context,
      // The overlay's own coordinates (the interface scale lays it out in
      // a smaller window than it paints).
      position: () {
        final point = overlayMenuPoint(context, at);
        return RelativeRect.fromLTRB(point.dx, point.dy, point.dx, point.dy);
      }(),
      items: items,
    );
    if (command == null || !mounted) return;
    final targets = selectionFor(t);
    switch (command) {
      case 'open-local' || 'reveal-local':
        await _openDownload(t, reveal: command == 'reveal-local');
      case 'end-explorer':
        if (await confirm(
          context,
          '结束所有当前Explorer交付？',
          '停止源读取，正在交付的任务记为已取消。Explorer已写入的目标文件由其自行管理，不删除远端来源，也不留下本机副本。',
          accept: '结束交付',
        )) {
          await m.endExplorerDeliveries();
        }
      case 'inspect-move':
        await inspectMove(t);
      case 'choose-connections':
        await chooseConnections(t);
      case 'conflicts':
        await resolveBatch(t);
      case 'cancel':
        await cancelTasks(targets);
      case 'locate-remote':
        await locateUploaded(t);
      case 'delete-uploaded':
        await deleteUploaded(deletable);
      case 'remove':
        await removeRecords(targets);
      case 'restart':
        await m.restartTransfer(t);
      default:
        await batch(command);
    }
  }

  Future<void> resolveBatch(jobs.TransferTaskView t) async {
    final command = await showAppDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        constraints: const BoxConstraints(maxWidth: 560),
        scrollable: true,
        title: Text('处理 ${t.conflicts} 个同名冲突？'),
        content: Text(
          '仅对任务“${t.name}”当前等待决定的同名文件生效。'
          '已成功文件和其他失败项不受影响；不修改全局默认策略。'
          '从头覆盖会替换目标内容；批量更名另存会保留旧目标，自动选择未占用名称。',
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(c),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, 'skip_conflicts'),
            child: const Text('全部跳过'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, 'rename_conflicts'),
            child: const Text('全部更名另存'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, 'overwrite_conflicts'),
            child: const Text('全部明确从头覆盖'),
          ),
        ],
      ),
    );
    if (command != null && mounted) await action(t, command);
  }

  Future<void> resolve(
    jobs.TransferTaskView t,
    jobs.TransferFailure failure,
  ) async {
    if (failure.rescan) {
      if (await confirm(
            context,
            '重新扫描此失败目录？',
            '${failure.path.isEmpty ? t.name : failure.path}\n${failure.error}\n\n'
                '仅重扫此失败子树，合并新发现项目后继续。保留已成功文件和已确认偏移；'
                '扫描中取消将保留原检查点，不删除目标文件。',
            accept: '重扫并继续',
          ) &&
          mounted) {
        await action(t, 'rescan', node: failure.node);
      }
      return;
    }
    final command = await showAppDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        scrollable: true,
        title: Text(failure.conflict ? '目标已存在' : '文件传输失败'),
        content: SelectableText(
          '${failure.path}\n${failure.error}\n\n普通重试按已确认偏移继续。选择从头覆盖将替换已有目标文件内容。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('返回'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, 'skip'),
            child: const Text('跳过此项'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, 'rename'),
            child: const Text('更名另存'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(c, 'overwrite'),
            child: const Text('明确从头覆盖'),
          ),
          if (!failure.conflict)
            TextButton(
              onPressed: () => Navigator.pop(c, 'retry'),
              child: const Text('按断点重试'),
            ),
        ],
      ),
    );
    if (command == null || !mounted) return;
    String? name;
    if (command == 'rename') {
      name = await showAppDialog<String>(
        context: context,
        builder: (_) => _DestinationName(initial: failure.path.split('/').last),
      );
      if (name == null || !mounted) return;
    }
    await action(
      t,
      command == 'rename' ? 'retry' : command,
      node: failure.node,
      rename: name,
    );
  }

  Widget details(jobs.TransferTaskView t) => Padding(
    padding: const EdgeInsets.fromLTRB(35, 3, 8, 7),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (t.remoteTransport == 'explorer_drag')
          const Text(
            '拖出到Windows资源管理器的虚拟文件：放置前只提供名称和大小，内容由资源管理器按需拉取并边下载边落盘；进度和取消在资源管理器的复制对话框中，这里不能暂停。本应用不产生本机副本。',
            style: TextStyle(fontSize: 10),
          ),
        if (terminalPaste(t))
          const Text(
            '来源：终端粘贴 · 剪贴板文件按原名上传到该会话当前的SFTP目录；完成后路径填入终端，不会自动执行。',
            style: TextStyle(fontSize: 10),
          ),
        if (t.remoteOperation == 'move')
          const Text('服务器直接移动；未扫描内部目录，不统计传输字节', style: TextStyle(fontSize: 10))
        else
          Text(
            '文件 ${t.files} · 目录 ${t.directories} · 完成项目 ${t.completed} · 失败 ${t.failed} · 冲突 ${t.conflicts} · 跳过 ${t.skipped}',
            style: const TextStyle(fontSize: 10),
          ),
        SelectableText(
          t.remoteTransport == 'explorer_drag'
              ? '→ Windows资源管理器（虚拟文件）\n↓ ${t.remote}'
              : t.sourceRemote == null
              ? '${t.local}\n${t.upload ? '↑' : '↓'} ${t.remote}'
              : '${t.remoteOperation == 'move'
                    ? '远端移动'
                    : t.remoteOperation == 'relocate'
                    ? '跨服务器移动'
                    : '远端复制'}：${t.sourceRemote}\n→ ${t.remote}',
          style: TextStyle(fontSize: 10, color: Theme.of(context).hintColor),
        ),
        if (t.remoteTransport == 'direct' || t.remoteTransport == 'mixed')
          const Text(
            '正文由服务器直接传输，本机不能准确限速；仅在完整远端回执后确认字节。中断结果未知时保留暂存意图，不自动转为中继。',
          ),
        if (t.remoteOperation == 'relocate')
          Text(
            t.sourceDeletionsTotal == null
                ? '仅整树复制确认后删除来源；失败/跳过不开始删除，未结束任务保留来源编辑保护。'
                : '复制已确认；来源清理确认 ${t.sourceDeletionsConfirmed ?? 0} / ${t.sourceDeletionsTotal} 项。暂停/取消不恢复已删除项；未知请求不重发。',
            style: const TextStyle(fontSize: 10),
          ),
        if (t.activeFiles?.isNotEmpty ?? false)
          for (final file in t.activeFiles!)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '当前文件：${file.path.isEmpty ? t.name : file.path}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 10),
                  ),
                  Text(
                    '${bytes(file.acknowledged)} / ${bytes(file.total)}',
                    style: const TextStyle(fontSize: 10),
                  ),
                  LinearProgressIndicator(
                    value: file.total == 0
                        ? null
                        : (file.acknowledged / file.total).clamp(0.0, 1.0),
                    minHeight: 2,
                  ),
                ],
              ),
            )
        else if (t.current != null)
          Text(
            '当前文件：${t.current!.isEmpty ? t.name : t.current}',
            style: const TextStyle(fontSize: 10),
          ),
        if (t.error != null)
          SelectableText(
            t.error!,
            style: const TextStyle(color: Desk.danger, fontSize: 10),
          ),
        if (t.conflicts > 0 && !t.busy)
          TextButton(
            onPressed: () => run(resolveBatch(t)),
            child: const Text('批次处理同名冲突…'),
          ),
        if (t.failed + t.conflicts > 0 && !t.busy)
          _Failures(
            key: ValueKey('${t.id}/${t.state}/${t.failed}/${t.conflicts}'),
            task: t,
            resolve: (failure) => run(resolve(t, failure)),
          ),
      ],
    ),
  );
  Widget item(jobs.TransferTaskView t) {
    final rate = m.transferRates[t.id];
    final speed = rate?.bytesPerSecond;
    final speedLabel = t.remoteTransport == 'direct'
        ? '服务器直传 · 按文件确认'
        : t.remoteTransport == 'mixed'
        ? '直传/中转混合 · 速度 —'
        : speed == null
        ? '速度/剩余 —'
        : '${bytes(speed.round())}/s · ${transferEta(rate?.remainingSeconds)}';
    final blocked = _operations.contains(t.id) || t.state == 'Stopping';
    final error = t.state == 'Failed' || t.state == 'Partial';
    // A terminal paste's upload: marked here, grouped like any other task.
    final paste = terminalPaste(t) && t.sourceRemote == null;
    final uploaded = _canLocateUploaded(t);
    final color = error
        ? Desk.danger
        : t.state == 'Complete'
        ? Desk.accent
        : t.state == 'Cancelled'
        ? Theme.of(context).colorScheme.outline
        : Theme.of(context).colorScheme.primary;
    final progress = t.total == null || t.total == 0
        ? null
        : (t.acknowledged / t.total!).clamp(0.0, 1.0);
    final result = Column(
      children: [
        GestureDetector(
          key: ValueKey('live-transfer-${t.id}'),
          behavior: HitTestBehavior.opaque,
          onTap: () => select(t),
          onSecondaryTapDown: (d) => run(menu(d.globalPosition, t)),
          // Touch shell: no right-click; a long-press on one task opens the
          // same state menu the desktop's right-click gives it.
          onLongPressStart: touchShell
              ? (d) => run(menu(d.globalPosition, t))
              : null,
          child: Container(
            constraints: BoxConstraints(
              minHeight: 38 + MediaQuery.textScalerOf(context).scale(14),
            ),
            padding: const EdgeInsets.symmetric(horizontal: 5),
            color: selected.contains(t.id)
                ? color.withValues(alpha: .08)
                : null,
            child: Column(
              children: [
                Row(
                  children: [
                    Tool(
                      expanded == t.id ? Icons.expand_less : Icons.expand_more,
                      '展开任务详情',
                      () => setState(
                        () => expanded = expanded == t.id ? null : t.id,
                      ),
                      size: 14,
                    ),
                    if (paste)
                      Tooltip(
                        message: '终端粘贴 · 剪贴板文件上传到会话当前的SFTP目录',
                        child: Icon(
                          Icons.content_paste_outlined,
                          size: 13,
                          color: color,
                        ),
                      )
                    else
                      Icon(
                        (t.remoteOperation == 'move' ||
                                t.remoteOperation == 'relocate')
                            ? Icons.drive_file_move_outlined
                            : t.sourceRemote != null
                            ? Icons.copy
                            : t.upload
                            ? Icons.north_east
                            : Icons.south_west,
                        size: 13,
                        color: color,
                      ),
                    const SizedBox(width: 2),
                    _statusGlyph(t, color),
                    const SizedBox(width: 3),
                    Expanded(
                      child: Text(
                        t.name,
                        maxLines: 1,
                        style: const TextStyle(fontSize: 11),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Text(label(t), style: TextStyle(fontSize: 9, color: color)),
                    if (_canOpenDownload(t)) ...[
                      Tool(
                        t.folder ? Icons.folder_open : Icons.open_in_new,
                        t.folder ? '打开目录' : '打开文件',
                        () => run(_openDownload(t)),
                        size: 13,
                      ),
                      if (!t.folder)
                        Tool(
                          Icons.folder_open,
                          '打开所在位置',
                          () => run(_openDownload(t, reveal: true)),
                          size: 13,
                        ),
                    ],
                    if (t.upload && !ended(t) && !(paste && error))
                      Tool(
                        Icons.close,
                        '取消上传',
                        blocked ? null : () => run(cancelTasks([t])),
                        size: 13,
                      ),
                    // Explorer paces a drag-out: no pause/continue here, and
                    // cancelling the copy belongs to the Explorer window.
                    if (t.remoteTransport == 'explorer_drag' && !ended(t))
                      Tool(
                        Icons.info_outline,
                        t.state == 'Running'
                            ? '进度与取消在资源管理器的复制对话框中；如需停止请使用右键菜单取消任务'
                            : '请在资源管理器窗口中取消',
                        null,
                        size: 13,
                      ),
                    if (uncertainMove(t))
                      Tool(
                        Icons.fact_check_outlined,
                        t.remoteOperation == 'relocate'
                            ? '检查未确认的来源删除'
                            : '检查未确认移动',
                        blocked ? null : () => run(inspectMove(t)),
                        size: 13,
                      )
                    // A terminal paste is never paused from its row (a
                    // failed one retries instead of continuing); a paused
                    // one — after a disconnect — still continues.
                    else if (!ended(t) &&
                        t.remoteTransport != 'explorer_drag' &&
                        !(paste && (t.busy || error)))
                      Tool(
                        t.busy ? Icons.pause : Icons.play_arrow,
                        t.busy ? '暂停任务' : '继续任务',
                        blocked
                            ? null
                            : () =>
                                  run(action(t, t.busy ? 'pause' : 'continue')),
                        size: 13,
                      ),
                    if (paste && error) ...[
                      Tool(
                        Icons.refresh,
                        '重试',
                        blocked ? null : () => run(action(t, 'retry')),
                        size: 13,
                      ),
                      Tool(
                        Icons.playlist_remove,
                        '移除记录',
                        blocked ? null : () => run(removeRecords([t])),
                        size: 13,
                      ),
                    ],
                    if (uploaded) ...[
                      Tool(
                        Icons.folder_open,
                        '定位文件',
                        blocked ? null : () => run(locateUploaded(t)),
                        size: 13,
                      ),
                      if (_canDeleteUploaded(t))
                        Tool(
                          Icons.delete_outline,
                          '删除已上传文件',
                          blocked ? null : () => run(deleteUploaded([t])),
                          size: 13,
                        ),
                    ],
                  ],
                ),
                Padding(
                  padding: const EdgeInsets.only(left: 33, right: 4),
                  child: Column(
                    children: [
                      Row(
                        children: [
                          Expanded(
                            flex: 3,
                            child: Text(
                              t.remoteOperation == 'move'
                                  ? '服务器直接移动 · 无正文中转'
                                  : t.remoteOperation == 'relocate' &&
                                        t.sourceDeletionsTotal != null
                                  ? '来源清理 ${t.sourceDeletionsConfirmed ?? 0} / ${t.sourceDeletionsTotal ?? 0} 项 · 副本已确认'
                                  : t.state == 'Scanning'
                                  ? '已发现 ${t.discovered} 项 · 总量未知'
                                  : '${bytes(t.acknowledged)} / ${t.total == null ? '—' : bytes(t.total!)}${progress == null ? '' : ' · ${(progress * 100).round()}%'}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 9,
                                color: Theme.of(context).hintColor,
                              ),
                            ),
                          ),
                          Flexible(
                            flex: 2,
                            child: Tooltip(
                              message: speedLabel,
                              child: Text(
                                speedLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                textAlign: TextAlign.end,
                                style: const TextStyle(fontSize: 9),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 3),
                      LinearProgressIndicator(
                        value: t.state == 'RetiringSource'
                            ? (t.sourceDeletionsTotal == null ||
                                      t.sourceDeletionsTotal == 0
                                  ? null
                                  : ((t.sourceDeletionsConfirmed ?? 0) /
                                            t.sourceDeletionsTotal!)
                                        .clamp(0.0, 1.0))
                            : t.remoteOperation == 'move'
                            ? (t.busy
                                  ? null
                                  : t.state == 'Complete'
                                  ? 1
                                  : 0)
                            : progress ?? (t.busy ? null : 0),
                        minHeight: 2,
                        color: color,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        if (expanded == t.id) details(t),
      ],
    );
    return result;
  }

  /// A transfer that just hit same-name conflicts asks for a decision by
  /// itself instead of waiting for the user to open its menu. Only one dialog
  /// per task; user-cancelled prompts are not forced open again.
  void _scheduleConflictPrompt(List<jobs.TransferTaskView> list) {
    if (_autoPromptRunning) return;
    final candidate = list
        .where(
          (t) =>
              t.conflicts > 0 &&
              !t.busy &&
              !_conflictPrompted.contains(t.id) &&
              !_operations.contains(t.id),
        )
        .firstOrNull;
    if (candidate == null) return;
    _conflictPrompted.add(candidate.id);
    _autoPromptRunning = true;
    AppRunLog.instance.event(
      AppLogEvent.transferConflictPrompt,
      terminal: candidate.terminalId,
      count: candidate.conflicts,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (mounted) await resolveBatch(candidate);
        AppRunLog.instance.event(
          AppLogEvent.transferConflictResolved,
          terminal: candidate.terminalId,
        );
      } finally {
        _autoPromptRunning = false;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final list = tasks;
    selected.removeWhere((id) => !list.any((t) => t.id == id));
    _scheduleConflictPrompt(list);
    // Five categories in a fixed order; every task is in exactly one.
    final byGroup = <QueueGroup, List<jobs.TransferTaskView>>{
      for (final group in QueueGroup.values)
        group: list.where((t) => transferGroup(t) == group).toList(),
    };
    final activity = byGroup[QueueGroup.active]!;
    final errors = byGroup[QueueGroup.failed]!;
    final edits = m.localEdits.sessions
        .where((s) => s.status != LocalEditStatus.closed)
        .toList()
        .reversed
        .toList();
    final images = m.imageUploads
        .where((t) => m.allTasks || t.session == m.focus?.id)
        .toList()
        .reversed
        .toList();
    // Any visible change in the transfer snapshot (new task, progress or
    // state movement) refreshes this category's activity stamp.
    final signature = [
      for (final t in list)
        '${t.id}|${t.state}|${t.busy}|${t.acknowledged}|${t.completed}'
            '|${t.failed}|${t.conflicts}|${t.skipped}'
            '|${t.sourceDeletionsConfirmed}',
    ].join();
    if (signature != _transferSignature) {
      _transferSignature = signature;
      if (list.isNotEmpty) {
        _transfersTouched = DateTime.now().microsecondsSinceEpoch;
      }
    }
    final imageRows = <Object>[
      if (images.isNotEmpty) ...[
        InkWell(
          onTap: () => setState(() => imagesOpen = !imagesOpen),
          child: SectionHeading(
            '${imagesOpen ? '▾' : '▸'} 图片上传 · ${images.length}',
            trailing: Tool(
              Icons.playlist_remove,
              '清理已结束图片任务',
              m.clearFinishedImageUploads,
              size: 14,
            ),
          ),
        ),
        if (imagesOpen) ...images,
      ],
    ];
    final editRows = <Object>[
      if (edits.isNotEmpty) ...[
        // Collapsible group (task 2), expanded by default; the open/closed
        // choice lives in this run's widget state only.
        InkWell(
          onTap: () => setState(() => editsOpen = !editsOpen),
          child: SectionHeading(
            '${editsOpen ? '▾' : '▸'} 本地编辑 · ${edits.length}',
            trailing: Tool(
              Icons.layers_clear,
              '关闭所有本地编辑会话',
              () => run(_closeAllEdits(edits)),
              size: 14,
            ),
          ),
        ),
        if (editsOpen) ...edits,
      ],
    ];
    // Category headers: 进行中 always shows (folded when it has nothing, so
    // the queue keeps its shape), the other four only while they hold tasks.
    // Each is collapsible; a hand toggle is remembered for the session.
    // Category-wide controls. Pause only means anything for 进行中 and
    // continue for 已暂停; "全部取消" sits on every category whose tasks have
    // not ended (进行中, 已暂停, 失败), so the user sees and confirms exactly
    // which tasks it will hit, and it reuses the per-task cancel: the same
    // confirmation rule, the same deletion of the files a task created.
    // "全部" follows the panel's own scope (全部会话 / 当前会话).
    List<Widget> batchTools(
      QueueGroup group,
      List<jobs.TransferTaskView> tasks,
    ) {
      if (tasks.isEmpty || groupEnded(group)) return const [];
      final cancel = Tool(
        Icons.close,
        '全部取消',
        () => run(cancelTasks(tasks)),
        size: 14,
      );
      switch (group) {
        case QueueGroup.active:
          // The per-task rule: Explorer-paced drag-outs cannot be paused,
          // and a terminal paste is never paused from the queue. A task
          // still waiting for a slot is paused like a running one — the
          // header would otherwise stop the running tasks only, and the
          // first slot they free would start the next waiter. With
          // nothing pausable the control stays out of the header.
          final pauseable = tasks
              .where(
                (t) =>
                    t.remoteTransport != 'explorer_drag' && !terminalPaste(t),
              )
              .toList();
          return [
            if (pauseable.isNotEmpty)
              Tool(
                Icons.pause,
                '全部暂停',
                () => run(batch('pause', pauseable)),
                size: 14,
              ),
            cancel,
          ];
        case QueueGroup.paused:
          return [
            Tool(
              Icons.play_arrow,
              '全部继续',
              () => run(batch('continue', tasks)),
              size: 14,
            ),
            cancel,
          ];
        case QueueGroup.failed:
          return [cancel];
        case QueueGroup.cancelled:
        case QueueGroup.completed:
          return const [];
      }
    }

    Widget heading(QueueGroup group, List<jobs.TransferTaskView> tasks) {
      final open = groupOpen(group, tasks.length);
      return InkWell(
        key: ValueKey('queue-group-${group.name}'),
        onTap: () => toggleGroup(group, tasks.length),
        child: SectionHeading(
          groupTitle(group, tasks.length, open: open),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (group == QueueGroup.failed && tasks.isNotEmpty)
                Tool(
                  Icons.refresh,
                  '全部重试',
                  () => run(_retryAll(tasks)),
                  size: 14,
                ),
              ...batchTools(group, tasks),
              if (groupEnded(group) && tasks.isNotEmpty)
                Tool(
                  Icons.playlist_remove,
                  '清理${groupLabel(group)}记录',
                  () => run(m.removeTransferTasks(tasks)),
                  size: 14,
                ),
            ],
          ),
        ),
      );
    }

    final transferRows = <Object>[
      heading(QueueGroup.active, activity),
      if (groupOpen(QueueGroup.active, activity.length)) ...activity,
      for (final group in QueueGroup.values.where(
        (g) => g != QueueGroup.active,
      ))
        if (byGroup[group]!.isNotEmpty) ...[
          heading(group, byGroup[group]!),
          if (groupOpen(group, byGroup[group]!.length)) ...byGroup[group]!,
        ],
    ];
    // Most recently active category first; ties keep the default order
    // (images, edits, transfers) so the panel never flickers on equal stamps.
    final groups = [imageRows, editRows, transferRows];
    final stamps = [_imagesTouched, _editsTouched, _transfersTouched];
    final order = [0, 1, 2]
      ..sort((a, b) {
        final difference = stamps[b].compareTo(stamps[a]);
        return difference != 0 ? difference : a.compareTo(b);
      });
    final rows = <Object>[for (final index in order) ...groups[index]];
    return Column(
      children: [
        SizedBox(
          height: 30,
          child: Row(
            children: [
              const SizedBox(width: 8),
              const Text(
                '传输队列',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  '${activity.length + images.where((t) => !t.ended).length} 活动 · ${errors.length + images.where((t) => t.error.isNotEmpty).length} 异常',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    color: errors.isNotEmpty
                        ? Desk.warning
                        : Theme.of(context).hintColor,
                  ),
                ),
              ),
              Tool(
                Icons.cleaning_services_outlined,
                '远端暂存清理',
                () => run(showStagingCleanup(context, m)),
                size: 15,
              ),
              Tool(
                m.queueMaximized ? Icons.fullscreen_exit : Icons.fullscreen,
                '队列在侧栏内最大化',
                m.queueToggle,
                size: 15,
              ),
            ],
          ),
        ),
        SizedBox(
          height: 26,
          child: Row(
            children: [
              TextButton(
                onPressed: () {
                  m.allTasks = !m.allTasks;
                  m.changed();
                },
                child: Text(
                  m.allTasks ? '全部会话 ▾' : '当前会话 ▾',
                  style: const TextStyle(fontSize: 10),
                ),
              ),
              const Spacer(),
              if (selected.isNotEmpty) ...[
                Tool(Icons.pause, '批量暂停', () => run(batch('pause')), size: 14),
                Tool(
                  Icons.play_arrow,
                  '批量继续',
                  () => run(batch('continue')),
                  size: 14,
                ),
                Tool(Icons.close, '批量取消', () => run(batch('cancel')), size: 14),
              ] else
                Tool(
                  Icons.refresh,
                  '刷新任务',
                  () => run(m.refreshTransfers()),
                  size: 14,
                ),
            ],
          ),
        ),
        Expanded(
          child: list.isEmpty && edits.isEmpty && images.isEmpty
              ? Center(
                  child: Text(
                    m.allTasks ? '暂无传输任务' : '当前会话无任务 · 可切换全部任务',
                    style: const TextStyle(fontSize: 10),
                  ),
                )
              : ListView.builder(
                  itemCount: rows.length,
                  itemBuilder: (_, i) {
                    final row = rows[i];
                    if (row is LocalEditSession) return _editTile(row);
                    if (row is ImageUploadTask) return _imageTile(row);
                    return row is jobs.TransferTaskView
                        ? item(row)
                        : row as Widget;
                  },
                ),
        ),
      ],
    );
  }
}

class _Failures extends StatefulWidget {
  const _Failures({super.key, required this.task, required this.resolve});
  final jobs.TransferTaskView task;
  final void Function(jobs.TransferFailure) resolve;
  @override
  State<_Failures> createState() => _FailuresState();
}

class _DestinationName extends StatefulWidget {
  const _DestinationName({required this.initial});
  final String initial;
  @override
  State<_DestinationName> createState() => _DestinationNameState();
}

class _DestinationNameState extends State<_DestinationName> {
  late final name = TextEditingController(text: widget.initial);
  String? error;
  void submit() {
    final value = name.text;
    if (value.isEmpty ||
        value == '.' ||
        value == '..' ||
        value.contains('/') ||
        value.contains('\\') ||
        value.contains('\u0000')) {
      setState(() => error = '请输入单个有效文件名');
      return;
    }
    Navigator.pop(context, value);
  }

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('目标新文件名'),
    content: SizedBox(
      width: 330,
      child: TextField(
        autofocus: true,
        controller: name,
        onSubmitted: (_) => submit(),
        decoration: InputDecoration(errorText: error),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: submit, child: const Text('另存为新文件')),
    ],
  );
}

class _FailuresState extends State<_Failures> {
  late final List<jobs.TransferFailure> failures = [];
  String? error;
  bool loading = false, more = true;
  @override
  void initState() {
    super.initState();
    unawaited(load());
  }

  Future<void> load() async {
    if (loading) return;
    setState(() => loading = true);
    try {
      final batch = widget.task.sourceRemote == null
          ? await rust.transferFailures(
              taskId: widget.task.id,
              offset: failures.length,
              limit: 50,
            )
          : await rust.remoteCopyFailures(
              taskId: widget.task.id,
              offset: failures.length,
              limit: 50,
            );
      if (!mounted) return;
      setState(() {
        failures.addAll(batch);
        more = batch.length == 50;
        error = null;
      });
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      if (mounted) setState(() => loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      for (final f in failures)
        InkWell(
          onTap: () => widget.resolve(f),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 3),
            child: Text(
              '${f.path.isEmpty ? widget.task.name : f.path} · ${f.error}',
              style: const TextStyle(fontSize: 10, color: Desk.danger),
            ),
          ),
        ),
      if (error != null)
        Text(error!, style: const TextStyle(fontSize: 10, color: Desk.danger)),
      if (more)
        TextButton(
          onPressed: loading ? null : load,
          child: Text(
            loading ? '正在读取…' : '加载更多失败项',
            style: const TextStyle(fontSize: 10),
          ),
        ),
    ],
  );
}
