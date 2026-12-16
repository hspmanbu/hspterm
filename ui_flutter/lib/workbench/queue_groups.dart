import 'file_kinds.dart';
import '../prototype/model.dart' show terminalPasteOrigin;
import '../src/rust/transfers.dart' as jobs;

/// The five queue categories, in display order. Every task belongs to exactly
/// one. "进行中" also holds the tasks still waiting for a slot — their state
/// text and icon say 等待中 — instead of a category of their own, and
/// "已完成" merges the all-successful and the with-skipped outcomes (the
/// skipped ones carry a badge and a tooltip). There is no catch-all "已结束":
/// a task that stopped is either completed, cancelled or failed.
enum QueueGroup { active, paused, failed, cancelled, completed }

/// The one category [task] belongs to, from its engine state alone.
QueueGroup transferGroup(jobs.TransferTaskView task) => switch (task.state) {
  'Complete' || 'CompleteWithSkips' => QueueGroup.completed,
  'Cancelled' => QueueGroup.cancelled,
  'Failed' || 'Partial' => QueueGroup.failed,
  'Paused' => QueueGroup.paused,
  // Waiting, Scanning, Running, Stopping, Cleaning, RetiringSource and an
  // Explorer drag-out (enumerating, waiting for the drop, delivering) are
  // all in progress.
  _ => QueueGroup.active,
};

/// Section title of [group]; every category is collapsible, so the title
/// carries the open/closed marker and the task count.
String groupTitle(QueueGroup group, int count, {required bool open}) =>
    '${open ? '▾' : '▸'} ${groupLabel(group)} · $count';

String groupLabel(QueueGroup group) => switch (group) {
  QueueGroup.active => '进行中',
  QueueGroup.paused => '已暂停',
  QueueGroup.failed => '失败',
  QueueGroup.cancelled => '已取消',
  QueueGroup.completed => '已完成',
};

/// A task that stopped for good and only keeps a record in the queue.
bool groupEnded(QueueGroup group) =>
    group == QueueGroup.completed || group == QueueGroup.cancelled;

/// Queued behind the concurrency limit, not started yet: shown in 进行中 with
/// its own state text and icon, and (per design) only cancellable.
bool transferWaiting(jobs.TransferTaskView task) => task.state == 'Waiting';

/// A task the terminal's paste created from clipboard files: an ordinary
/// upload into the session's SFTP directory, grouped with every other task
/// by state — never in the 图片上传 section — and marked so the user can
/// tell it from a panel upload.
bool terminalPaste(jobs.TransferTaskView task) =>
    task.origin == terminalPasteOrigin;

/// Whether cancelling [task] already destroys transferred bytes (or touches a
/// server-to-server move whose source deletion cannot be undone): those ask
/// for a second confirmation that names the deletion. A small task that moved
/// nothing yet cancels directly.
bool cancelNeedsConfirmation(jobs.TransferTaskView task) =>
    task.acknowledged > 0 ||
    task.createdFiles > 0 ||
    task.completed > 0 ||
    task.files > 1 ||
    (task.total ?? 0) >= 64 * 1024 * 1024 ||
    task.sourceRemote != null;

/// Whether the file name's suffix is one the app cannot classify, so "打开
/// 文件" must ask how to open it instead of letting the system guess (the
/// Android installer is the usual wrong guess for an unknown suffix).
bool unknownFileSuffix(String name) =>
    sftpFileKind(name, folder: false, symlink: false) == '文件';
