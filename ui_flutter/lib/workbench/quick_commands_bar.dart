import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../prototype/design.dart';
import 'quick_commands.dart';
import 'quick_commands_dialog.dart';

/// Height of the title row of the quick-command area.
const quickCommandsHeaderHeight = 26.0;

/// Height of one row of command buttons: a folded group takes exactly
/// this much, and the area's height cap counts in these.
const quickCommandsRowHeight = 30.0;

/// The room above and below a chip's button.
const _chipVerticalPadding = 3.0;

/// A chip button's minimum height: one row less the padding around it,
/// so a row of buttons comes out exactly [quickCommandsRowHeight].
const _chipButtonMinHeight = quickCommandsRowHeight - 2 * _chipVerticalPadding;

/// Rows the command area shows at least before it scrolls, however small
/// the window is.
const quickCommandsMinRows = 3;

/// The share of the terminal column's height the command rows may take
/// at most.
const quickCommandsMaxHeightFraction = 0.4;

/// What the segment of the commands without a group is called on screen
/// (the stored group stays empty).
const quickCommandsUngroupedLabel = '未分组';

/// The desktop quick-command area under (or above) the terminal: a title
/// row with the collapse, layout and manage entries, and the commands of
/// the focused host as buttons. A click hands the expanded text to
/// [onSend], which routes it into the focused terminal's ordinary input
/// path — nothing is executed locally and no local shell exists here.
///
/// The buttons are laid out by group (plan A): every group owns one
/// segment of its own, its name fixed at the left and centered over the
/// rows the group's buttons wrap to. The buttons wrap as the width
/// allows and the segment grows with them; past a height cap (about
/// [quickCommandsMaxHeightFraction] of the column, at least
/// [quickCommandsMinRows] rows) the segments scroll inside the area. A
/// click on a name folds its group down to the name row plus a "folded
/// N" hint; the folded groups are remembered per device, like the rest
/// of the preferences. The title row folds the whole area.
class QuickCommandsBar extends StatelessWidget {
  const QuickCommandsBar({
    super.key,
    required this.controller,
    required this.onSend,
    this.hostId,
    this.variables = const {},
    this.canSend = true,
    this.hosts = const [],
    this.maxBodyHeight,
  });

  final QuickCommandsController controller;

  /// Receives the entry and its text with the placeholders replaced.
  final void Function(QuickCommand command, String text) onSend;

  /// The host whose terminal is focused; decides which entries show.
  final String? hostId;

  /// Placeholder values (see [expandQuickCommand]).
  final Map<String, String> variables;

  /// False while no connected terminal is focused: the buttons stay
  /// visible but inert, so the area does not change shape on disconnect.
  final bool canSend;

  /// Known hosts (id, name) for the manage dialog's scope choice.
  final List<(String id, String name)> hosts;

  /// The greatest height of the command rows before they scroll inside
  /// the area. Null derives it from the window (the terminal column is
  /// about as tall): [bodyCapFor].
  final double? maxBodyHeight;

  /// The commands grouped for display: each group where its first
  /// command sits in the display order, the commands themselves in
  /// that order.
  static Map<String, List<QuickCommand>> groupsOf(List<QuickCommand> commands) {
    final groups = <String, List<QuickCommand>>{};
    for (final command in commands) {
      groups.putIfAbsent(command.group, () => []).add(command);
    }
    return groups;
  }

  /// The height cap of the command rows for a column [columnHeight]
  /// tall: about [quickCommandsMaxHeightFraction] of it, never fewer
  /// than [quickCommandsMinRows] rows.
  static double bodyCapFor(double columnHeight) => math.max(
    quickCommandsRowHeight * quickCommandsMinRows,
    columnHeight * quickCommandsMaxHeightFraction,
  );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final theme = Theme.of(context);
      final prefs = controller.prefs.value;
      // Switched off in the settings: the terminal column gets the space.
      if (!prefs.enabled) return const SizedBox.shrink();
      final commands = controller.commandsFor(hostId);
      final areaCollapsed = prefs.mode == QuickCommandsBarMode.collapsed;
      // The command rows. Null while the area is folded: the title row
      // stays, the buttons go.
      final Widget? body;
      if (areaCollapsed) {
        body = null;
      } else if (commands.isEmpty) {
        body = _emptyRow(context, theme);
      } else {
        body = _GroupSegments(
          groups: groupsOf(commands),
          collapsedGroups: prefs.collapsedGroups,
          variables: variables,
          enabled: canSend,
          onSend: onSend,
          onToggle: (group) => unawaited(
            controller.setGroupCollapsed(
              group,
              !prefs.collapsedGroups.contains(group),
            ),
          ),
          maxHeight:
              maxBodyHeight ?? bodyCapFor(MediaQuery.sizeOf(context).height),
        );
      }
      return Container(
        key: const ValueKey('quick-commands-bar'),
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          border: Border(
            top: BorderSide(color: theme.dividerColor),
            bottom: BorderSide(color: theme.dividerColor),
          ),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _titleRow(context, theme, prefs, commands, areaCollapsed),
            ?body,
          ],
        ),
      );
    },
  );

  /// Nothing stored for this host: the sentence and the way to add one.
  Widget _emptyRow(BuildContext context, ThemeData theme) => SizedBox(
    key: const ValueKey('quick-commands-empty'),
    height: quickCommandsRowHeight,
    child: Row(
      children: [
        const SizedBox(width: 6),
        Text(
          hostId == null ? '还没有快捷命令' : '当前主机没有可用的快捷命令',
          style: TextStyle(fontSize: 10, color: theme.hintColor),
        ),
        TextButton(
          key: const ValueKey('quick-commands-add'),
          onPressed: () => unawaited(_manage(context)),
          style: TextButton.styleFrom(
            minimumSize: const Size(0, 22),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: const Text('添加', style: TextStyle(fontSize: 10)),
        ),
      ],
    ),
  );

  /// The title row: fold the whole area, choose the layout, manage.
  Widget _titleRow(
    BuildContext context,
    ThemeData theme,
    QuickCommandsPrefs prefs,
    List<QuickCommand> commands,
    bool areaCollapsed,
  ) => SizedBox(
    height: quickCommandsHeaderHeight,
    child: Row(
      children: [
        Icon(Icons.bolt_outlined, size: 14, color: theme.colorScheme.primary),
        const SizedBox(width: 6),
        Text('快捷命令', style: TextStyle(fontSize: 11, color: theme.hintColor)),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            areaCollapsed
                ? '${commands.length} 条 · 已折叠'
                : '点击发送到当前终端${canSend ? '' : '（未连接）'}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10, color: theme.hintColor),
          ),
        ),
        if (controller.error != null)
          Tooltip(
            message: controller.error!,
            child: Icon(Icons.error_outline, size: 14, color: Desk.warning),
          ),
        Tool(
          areaCollapsed ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down,
          areaCollapsed ? '展开快捷命令' : '折叠快捷命令',
          () => controller.setMode(
            areaCollapsed
                ? QuickCommandsBarMode.multi
                : QuickCommandsBarMode.collapsed,
          ),
          key: const ValueKey('quick-commands-toggle'),
          size: 14,
        ),
        PopupMenuButton<String>(
          key: const ValueKey('quick-commands-layout'),
          tooltip: '快捷命令布局',
          padding: EdgeInsets.zero,
          icon: Icon(
            Icons.view_agenda_outlined,
            size: 14,
            color: theme.colorScheme.onSurfaceVariant,
          ),
          initialValue: prefs.mode.name,
          onSelected: (value) => unawaited(
            controller.setMode(QuickCommandsBarMode.values.byName(value)),
          ),
          itemBuilder: (_) => [
            for (final (mode, label) in const [
              (QuickCommandsBarMode.collapsed, '折叠 · 仅标题栏'),
              (QuickCommandsBarMode.multi, '多行 · 按分类分段 · 自动换行'),
            ])
              DeskCheckedMenuItem<String>(
                key: ValueKey('quick-commands-layout-${mode.name}'),
                value: mode.name,
                checked: prefs.mode == mode,
                child: Text(label, style: const TextStyle(fontSize: 12)),
              ),
          ],
        ),
        Tool(
          Icons.tune,
          '管理快捷命令',
          () => unawaited(_manage(context)),
          key: const ValueKey('quick-commands-manage'),
          size: 14,
        ),
      ],
    ),
  );

  Future<void> _manage(BuildContext context) => showQuickCommandsDialog(
    context,
    controller,
    hosts: hosts,
    currentHostId: hostId,
  );
}

/// The command rows: one [_GroupSegment] per group, stacked, scrolling
/// once they outgrow [maxHeight].
class _GroupSegments extends StatelessWidget {
  const _GroupSegments({
    required this.groups,
    required this.collapsedGroups,
    required this.variables,
    required this.enabled,
    required this.onSend,
    required this.onToggle,
    required this.maxHeight,
  });

  /// From [QuickCommandsBar.groupsOf].
  final Map<String, List<QuickCommand>> groups;

  /// The groups folded down to their name row (device-local preference).
  final Set<String> collapsedGroups;
  final Map<String, String> variables;
  final bool enabled;
  final void Function(QuickCommand command, String text) onSend;
  final void Function(String group) onToggle;
  final double maxHeight;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    key: const ValueKey('quick-commands-multi'),
    constraints: BoxConstraints(maxHeight: maxHeight),
    child: SingleChildScrollView(
      key: const ValueKey('quick-commands-scroll'),
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final entry in groups.entries)
            _GroupSegment(
              key: ValueKey('quick-commands-segment-${entry.key}'),
              name: entry.key,
              commands: entry.value,
              collapsed: collapsedGroups.contains(entry.key),
              variables: variables,
              enabled: enabled,
              onSend: onSend,
              onToggle: () => onToggle(entry.key),
            ),
        ],
      ),
    ),
  );
}

/// One group's segment: the name column at the left, spanning the rows
/// the buttons wrap to (the name centered over them), the buttons to
/// its right. Folded: the name column over one row, a hint at the right.
///
/// The height comes from the layout itself ([IntrinsicHeight] sizes the
/// name column from the [Wrap]); nothing is measured in build, so a
/// rebuild that changes nothing lays nothing out again.
class _GroupSegment extends StatelessWidget {
  const _GroupSegment({
    super.key,
    required this.name,
    required this.commands,
    required this.collapsed,
    required this.variables,
    required this.enabled,
    required this.onSend,
    required this.onToggle,
  });

  /// The stored group; empty for the commands without one.
  final String name;
  final List<QuickCommand> commands;
  final bool collapsed;
  final Map<String, String> variables;
  final bool enabled;
  final void Function(QuickCommand command, String text) onSend;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final label = _GroupLabel(
      key: ValueKey('quick-command-group-$name'),
      name: name.isEmpty ? quickCommandsUngroupedLabel : name,
      muted: name.isEmpty,
      collapsed: collapsed,
      onToggle: onToggle,
    );
    final divider = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Container(width: 1, color: Theme.of(context).dividerColor),
    );
    if (collapsed) {
      return SizedBox(
        key: ValueKey('quick-commands-folded-$name'),
        height: quickCommandsRowHeight,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            label,
            divider,
            Expanded(
              child: Align(
                alignment: Alignment.centerRight,
                child: Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Text(
                    '已折叠 ${commands.length} 条',
                    style: TextStyle(
                      fontSize: 10,
                      color: Theme.of(context).hintColor,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }
    return IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          label,
          divider,
          Expanded(
            child: Wrap(
              spacing: 4,
              runSpacing: 2,
              children: [
                for (final command in commands)
                  _QuickCommandChip(
                    command: command,
                    text: expandQuickCommand(command.command, variables),
                    enabled: enabled,
                    onSend: onSend,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The name column of a segment: the name (and a chevron saying which
/// way it folds) centered over the segment's height. A click folds or
/// unfolds the group.
class _GroupLabel extends StatelessWidget {
  const _GroupLabel({
    super.key,
    required this.name,
    required this.muted,
    required this.collapsed,
    required this.onToggle,
  });

  final String name;

  /// The commands without a group: their label reads as a placeholder.
  final bool muted;
  final bool collapsed;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = muted ? theme.hintColor : theme.colorScheme.primary;
    return Tooltip(
      message: '${collapsed ? '展开' : '折叠'}「$name」',
      waitDuration: const Duration(milliseconds: 500),
      child: InkWell(
        onTap: onToggle,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                collapsed ? Icons.chevron_right : Icons.expand_more,
                size: 14,
                color: color,
              ),
              const SizedBox(width: 2),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 140),
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    color: color,
                    fontWeight: muted ? null : FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One command button. The tooltip carries the text that will be sent
/// (placeholders replaced) and whether Enter follows.
class _QuickCommandChip extends StatelessWidget {
  const _QuickCommandChip({
    required this.command,
    required this.text,
    required this.enabled,
    required this.onSend,
  });
  final QuickCommand command;
  final String text;
  final bool enabled;
  final void Function(QuickCommand command, String text) onSend;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: _chipVerticalPadding),
      child: Tooltip(
        message: [
          if (!enabled) '当前没有已连接的终端 · ',
          text,
          if (command.sendEnter) ' ⏎',
        ].join(),
        waitDuration: const Duration(milliseconds: 500),
        child: TextButton(
          key: ValueKey('quick-command-${command.id}'),
          onPressed: enabled ? () => onSend(command, text) : null,
          style: TextButton.styleFrom(
            minimumSize: const Size(0, _chipButtonMinHeight),
            padding: const EdgeInsets.symmetric(horizontal: 9),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            // Not the theme's density: compact (the desktop default, and
            // what this used to force) trims the minimum height by 8, so
            // a row of buttons came out 22 instead of 30 — shorter than
            // the row a folded group is pinned to, and folding a group
            // that fit on one row grew the area.
            visualDensity: VisualDensity.standard,
            foregroundColor: theme.colorScheme.onSurface,
            disabledForegroundColor: theme.hintColor,
          ),
          child: Text(
            command.label,
            maxLines: 1,
            style: const TextStyle(fontFamily: Desk.mono, fontSize: 11),
          ),
        ),
      ),
    );
  }
}
