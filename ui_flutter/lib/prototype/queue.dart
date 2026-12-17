import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../platform/touch_shell.dart';
import '../workbench/queue_groups.dart';
import 'design.dart';
import 'model.dart';

/// The queue category of a mock transfer (the mock keeps its finer states).
QueueGroup demoTransferGroup(TransferState state) => switch (state) {
  TransferState.active || TransferState.waiting => QueueGroup.active,
  TransferState.paused => QueueGroup.paused,
  TransferState.failed || TransferState.partial => QueueGroup.failed,
  TransferState.cancelled => QueueGroup.cancelled,
  TransferState.complete => QueueGroup.completed,
};

class TransferQueue extends StatefulWidget {
  const TransferQueue({super.key, required this.model});
  final WorkbenchModel model;
  @override
  State<TransferQueue> createState() => _TransferQueueState();
}

class _TransferQueueState extends State<TransferQueue> {
  final selected = <String>{};
  String? expanded, hovered, anchor;
  WorkbenchModel get m => widget.model;
  Color color(DemoTransfer t) => switch (t.state) {
    TransferState.failed || TransferState.partial => Desk.danger,
    TransferState.paused => Desk.warning,
    TransferState.complete => Desk.accent,
    TransferState.cancelled => Theme.of(context).colorScheme.outline,
    _ => Theme.of(context).colorScheme.primary,
  };

  /// Same rule as the live queue: "已完成" starts open, the rest closed, a
  /// hand toggle is remembered per category for the session, and "进行中"
  /// is open while it has tasks.
  bool groupOpen(QueueGroup group, int count) =>
      m.queueSectionsOpen[group.name] ??
      (group == QueueGroup.completed ||
          (group == QueueGroup.active && count > 0));
  void toggleGroup(QueueGroup group, int count) => setState(() {
    m.queueSectionsOpen[group.name] = !groupOpen(group, count);
  });
  Future<void> cancel(Iterable<String> ids) async {
    final values = ids.toList();
    if (await confirm(
          context,
          '取消 ${values.length} 个模拟任务？',
          '正式操作会停止剩余工作并删除本任务已产生的文件（本地已下载的部分文件、远端已上传的文件或临时文件），只删本任务创建的文件。\n本次不会操作真实文件。',
          accept: '取消并删除',
          danger: true,
        ) &&
        mounted) {
      m.setTransfer(values, TransferState.cancelled);
    }
  }

  void select(DemoTransfer t) {
    final all = m.visibleTransfers;
    if (HardwareKeyboard.instance.isShiftPressed &&
        all.any((t) => t.id == anchor)) {
      final a = all.indexWhere((t) => t.id == anchor), b = all.indexOf(t);
      selected.addAll(
        all.sublist(a < b ? a : b, (a > b ? a : b) + 1).map((t) => t.id),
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

  /// The mock task menu mirrors the live queue's: the items follow the
  /// task's category (进行中 → 暂停/取消, 等待中 → 取消, 已暂停 → 继续/取消,
  /// 失败 → 重试/取消并清理, 已完成 → 移除记录, 已取消 → 移除记录/重新开始)
  /// plus the demo state switches; a long-press on the touch shell opens it.
  Future<void> menu(Offset position, DemoTransfer t) async {
    if (!selected.contains(t.id)) select(t);
    final group = demoTransferGroup(t.state);
    // The overlay's own coordinates (the interface scale lays it out in a
    // smaller window than it paints).
    final at = overlayMenuPoint(context, position);
    final value = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx, at.dy),
      items: [
        if (group == QueueGroup.active && t.state != TransferState.waiting)
          const DeskMenuItem(value: 'pause', child: Text('暂停任务')),
        if (group == QueueGroup.paused)
          const DeskMenuItem(value: 'resume', child: Text('继续任务')),
        if (group == QueueGroup.failed)
          const DeskMenuItem(value: 'resume', child: Text('重试')),
        if (!groupEnded(group))
          DeskMenuItem(
            value: 'cancel',
            child: Text(group == QueueGroup.failed ? '取消并清理' : '取消任务'),
          ),
        if (group == QueueGroup.completed || group == QueueGroup.cancelled)
          const DeskMenuItem(value: 'remove', child: Text('移除记录')),
        if (group == QueueGroup.cancelled)
          const DeskMenuItem(value: 'restart', child: Text('重新开始')),
        const DeskMenuDivider(),
        const DeskMenuItem(value: 'complete', child: Text('演示：切换为已完成')),
        const DeskMenuItem(value: 'failed', child: Text('演示：切换为失败')),
        const DeskMenuItem(value: 'partial', child: Text('演示：切换为部分完成')),
      ],
    );
    if (!mounted || value == null) return;
    switch (value) {
      case 'pause':
        m.setTransfer(selected, TransferState.paused);
      case 'resume':
        m.setTransfer(selected, TransferState.active);
      case 'cancel':
        await cancel(selected);
      case 'remove':
        m.transfers.removeWhere((x) => selected.contains(x.id));
        m.changed();
      case 'restart':
        m.setTransfer([t.id], TransferState.waiting);
      case 'complete':
        m.setTransfer(selected, TransferState.complete);
      case 'failed':
        m.setTransfer(selected, TransferState.failed);
      case 'partial':
        m.setTransfer(selected, TransferState.partial);
    }
  }

  /// The status glyph before the name: a waiting task reads as waiting, a
  /// completed one carries a check; the tooltip spells it out.
  (IconData, String) statusIcon(DemoTransfer t) => switch (t.state) {
    TransferState.waiting => (Icons.hourglass_empty, '等待中'),
    TransferState.active => (Icons.sync, '传输中'),
    TransferState.paused => (Icons.pause_circle_outline, '已暂停'),
    TransferState.failed ||
    TransferState.partial => (Icons.error_outline, '失败'),
    TransferState.complete => (Icons.check_circle_outline, '已完成'),
    TransferState.cancelled => (Icons.cancel_outlined, '已取消'),
  };

  Widget item(DemoTransfer t) {
    final active = selected.contains(t.id),
        showActions = active || hovered == t.id;
    final (status, tip) = statusIcon(t);
    return Column(
      children: [
        MouseRegion(
          onEnter: (_) => setState(() => hovered = t.id),
          onExit: (_) => setState(() => hovered = null),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => select(t),
            onSecondaryTapDown: (d) => menu(d.globalPosition, t),
            onLongPressStart: touchShell
                ? (d) => menu(d.globalPosition, t)
                : null,
            child: Container(
              key: ValueKey('transfer-${t.name}'),
              // The row grows with its content like the live queue's tile:
              // a fixed height made the icon row plus the progress lines
              // overflow the 50px box by a few pixels. Horizontal padding
              // only; the icon buttons carry the vertical spacing.
              constraints: const BoxConstraints(minHeight: 50),
              padding: const EdgeInsets.only(left: 7, right: 6),
              color: active
                  ? Theme.of(context).colorScheme.primary.withValues(alpha: .09)
                  : null,
              child: Column(
                children: [
                  Row(
                    children: [
                      Tool(
                        expanded == t.id
                            ? Icons.expand_less
                            : Icons.expand_more,
                        '展开任务详情',
                        () => setState(
                          () => expanded = expanded == t.id ? null : t.id,
                        ),
                        key: ValueKey('expand-${t.id}'),
                        size: 14,
                      ),
                      Icon(
                        t.upload ? Icons.north_east : Icons.south_west,
                        size: 13,
                        color: color(t),
                      ),
                      const SizedBox(width: 5),
                      SizedBox(
                        width: 13,
                        height: 13,
                        child: Tooltip(
                          message: tip,
                          child: Icon(status, size: 13, color: color(t)),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          t.name,
                          maxLines: 1,
                          style: const TextStyle(fontSize: 11),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (showActions) ...[
                        Tool(
                          t.state == TransferState.active
                              ? Icons.pause
                              : Icons.play_arrow,
                          t.state == TransferState.active ? '暂停任务' : '继续任务',
                          () => m.setTransfer(
                            [t.id],
                            t.state == TransferState.active
                                ? TransferState.paused
                                : TransferState.active,
                          ),
                          key: ValueKey('pause-${t.id}'),
                          size: 14,
                        ),
                        Tool(
                          Icons.close,
                          '取消任务',
                          () => cancel([t.id]),
                          size: 13,
                        ),
                      ] else
                        Text(
                          t.label,
                          style: TextStyle(color: color(t), fontSize: 9),
                        ),
                    ],
                  ),
                  Padding(
                    padding: const EdgeInsets.only(left: 34),
                    child: Column(
                      children: [
                        Row(
                          children: [
                            Text(
                              t.state == TransferState.waiting
                                  ? '等待扫描 · —'
                                  : '${(t.progress * 100).round()}% · ${(t.progress * 48).toStringAsFixed(1)} / 48 MB',
                              style: TextStyle(
                                fontSize: 9,
                                color: Theme.of(context).hintColor,
                              ),
                            ),
                            const Spacer(),
                            Text(
                              t.state == TransferState.active
                                  ? '12.4 MB/s · 约 23 秒'
                                  : '—',
                              style: TextStyle(
                                fontSize: 9,
                                color: Theme.of(context).hintColor,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 3),
                        LinearProgressIndicator(
                          value: t.state == TransferState.waiting
                              ? 0
                              : t.progress,
                          minHeight: 2,
                          color: color(t),
                          backgroundColor: Theme.of(context).dividerColor,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (expanded == t.id)
          Container(
            key: ValueKey('details-${t.id}'),
            margin: const EdgeInsets.fromLTRB(37, 0, 10, 6),
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(
              color: Theme.of(context).scaffoldBackgroundColor,
              borderRadius: BorderRadius.circular(4),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  t.folder
                      ? '文件 128 · 目录 12 · 成功 119 · 失败 2'
                      : '单文件任务 · 偏移续传（原型）',
                  style: const TextStyle(fontSize: 10),
                ),
                const SizedBox(height: 4),
                Text(
                  '${t.upload ? '上传到' : '下载自'} /home/ubuntu/project',
                  style: TextStyle(
                    fontSize: 9,
                    color: Theme.of(context).hintColor,
                  ),
                ),
                if (t.folder) ...[
                  const SizedBox(height: 6),
                  const Text(
                    '当前传输  static/app.js  ·  74%',
                    style: TextStyle(fontSize: 10),
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    '失败  config/private.json · 权限不足',
                    style: TextStyle(fontSize: 10, color: Desk.danger),
                  ),
                  const Text(
                    '失败  assets/banner.png · 通道中断',
                    style: TextStyle(fontSize: 10, color: Desk.danger),
                  ),
                  TextButton(
                    onPressed: () =>
                        m.setTransfer([t.id], TransferState.active),
                    child: const Text(
                      '重试失败项 · 模拟',
                      style: TextStyle(fontSize: 10),
                    ),
                  ),
                ],
                Text(
                  '仅为模拟数据；无真实字节传输',
                  style: TextStyle(
                    fontSize: 9,
                    color: Theme.of(context).hintColor,
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    // Newest task first: demo transfers are appended oldest→newest, so the
    // queue renders the reversed list; a transfer added later shows on top.
    final tasks = m.visibleTransfers.reversed.toList();
    selected.removeWhere((id) => !tasks.any((t) => t.id == id));
    // The five categories of the live queue; 进行中 always shows (folded
    // when empty), the others only while they hold tasks.
    final byGroup = <QueueGroup, List<DemoTransfer>>{
      for (final group in QueueGroup.values)
        group: tasks.where((t) => demoTransferGroup(t.state) == group).toList(),
    };
    final activity = byGroup[QueueGroup.active]!;
    final errors = byGroup[QueueGroup.failed]!;
    Widget heading(QueueGroup group, List<DemoTransfer> list) => InkWell(
      key: ValueKey('queue-group-${group.name}'),
      onTap: () => toggleGroup(group, list.length),
      child: SectionHeading(
        groupTitle(group, list.length, open: groupOpen(group, list.length)),
        trailing: groupEnded(group) && list.isNotEmpty
            ? Tool(Icons.playlist_remove, '清理${groupLabel(group)}记录', () {
                m.transfers.removeWhere((t) => list.contains(t));
                m.changed();
              }, size: 14)
            : null,
      ),
    );
    return LayoutBuilder(
      builder: (context, box) => Column(
        children: [
          // A short panel (landscape at a large interface scale, under a
          // notice banner) drops its title row — the rail beside it has
          // the queue — so the tasks keep a usable height. The desktop
          // never gets that short.
          if (!touchShell ||
              !box.hasBoundedHeight ||
              box.maxHeight >= touchQueueCompactHeight)
            SizedBox(
              height: 30,
              child: Row(
                children: [
                  const SizedBox(width: 10),
                  const Icon(Icons.swap_vert, size: 16),
                  const SizedBox(width: 6),
                  const Text(
                    '传输队列',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: DeskBadge(
                      '${activity.length} 活动 · ${errors.length} 异常',
                      color: errors.isEmpty ? null : Desk.warning,
                    ),
                  ),
                  const Spacer(),
                  Tool(
                    m.queueMaximized ? Icons.fullscreen_exit : Icons.fullscreen,
                    '队列在侧栏内最大化',
                    m.queueToggle,
                    key: const ValueKey('maximize-queue'),
                  ),
                ],
              ),
            ),
          SizedBox(
            height: 26,
            child: Row(
              children: [
                const SizedBox(width: 8),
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
                  Text(
                    '已选 ${selected.length}',
                    style: const TextStyle(fontSize: 9),
                  ),
                  Tool(
                    Icons.pause,
                    '批量暂停',
                    () => m.setTransfer(selected, TransferState.paused),
                    key: const ValueKey('batch-pause'),
                    size: 14,
                  ),
                  Tool(
                    Icons.play_arrow,
                    '批量继续',
                    () => m.setTransfer(selected, TransferState.active),
                    size: 14,
                  ),
                  Tool(Icons.close, '批量取消', () => cancel(selected), size: 14),
                ] else
                  Tool(
                    Icons.play_arrow_outlined,
                    '继续所有暂停任务',
                    () => m.setTransfer(
                      tasks
                          .where((t) => t.state == TransferState.paused)
                          .map((t) => t.id),
                      TransferState.active,
                    ),
                    size: 14,
                  ),
              ],
            ),
          ),
          Expanded(
            child: tasks.isEmpty
                ? Center(
                    child: Text(
                      m.isMock ? '暂无模拟传输任务' : '暂无传输任务 · 任务系统接入中',
                      style: TextStyle(
                        fontSize: 11,
                        color: Theme.of(context).hintColor,
                      ),
                    ),
                  )
                : ListView(
                    children: [
                      heading(QueueGroup.active, activity),
                      if (groupOpen(QueueGroup.active, activity.length))
                        ...activity.map(item),
                      for (final group in QueueGroup.values.where(
                        (g) => g != QueueGroup.active,
                      ))
                        if (byGroup[group]!.isNotEmpty) ...[
                          heading(group, byGroup[group]!),
                          if (groupOpen(group, byGroup[group]!.length))
                            ...byGroup[group]!.map(item),
                        ],
                    ],
                  ),
          ),
        ],
      ),
    );
  }
}
