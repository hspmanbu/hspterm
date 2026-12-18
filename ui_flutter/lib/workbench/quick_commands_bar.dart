import 'dart:async';

import 'package:flutter/material.dart';

import '../prototype/design.dart';
import 'quick_commands.dart';
import 'quick_commands_dialog.dart';

/// Height of the title row of the quick-command area.
const quickCommandsHeaderHeight = 26.0;

/// Height of one row of command buttons (the single-row mode).
const quickCommandsRowHeight = 30.0;

/// Rows the multi-row mode shows before it scrolls.
const quickCommandsMaxRows = 3;

/// The desktop quick-command area under (or above) the terminal: a title
/// row with the collapse, layout and manage entries, and the commands of
/// the focused host as buttons. A click hands the expanded text to
/// [onSend], which routes it into the focused terminal's ordinary input
/// path — nothing is executed locally and no local shell exists here.
/// Three shapes, remembered per device: collapsed (title row only), one
/// scrollable row, or every button wrapped over several rows.
class QuickCommandsBar extends StatelessWidget {
  const QuickCommandsBar({
    super.key,
    required this.controller,
    required this.onSend,
    this.hostId,
    this.variables = const {},
    this.canSend = true,
    this.hosts = const [],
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

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (context, _) {
      final theme = Theme.of(context);
      final prefs = controller.prefs.value;
      // Switched off in the settings: the terminal column gets the space.
      if (!prefs.enabled) return const SizedBox.shrink();
      final commands = controller.commandsFor(hostId);
      final groups = <String, List<QuickCommand>>{};
      for (final command in commands) {
        groups.putIfAbsent(command.group, () => []).add(command);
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
            SizedBox(
              height: quickCommandsHeaderHeight,
              child: Row(
                children: [
                  Icon(
                    Icons.bolt_outlined,
                    size: 14,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    '快捷命令',
                    style: TextStyle(fontSize: 11, color: theme.hintColor),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      prefs.mode == QuickCommandsBarMode.collapsed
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
                      child: Icon(
                        Icons.error_outline,
                        size: 14,
                        color: Desk.warning,
                      ),
                    ),
                  Tool(
                    prefs.mode == QuickCommandsBarMode.collapsed
                        ? Icons.keyboard_arrow_up
                        : Icons.keyboard_arrow_down,
                    prefs.mode == QuickCommandsBarMode.collapsed
                        ? '展开快捷命令'
                        : '折叠快捷命令',
                    () => controller.setMode(
                      prefs.mode == QuickCommandsBarMode.collapsed
                          ? QuickCommandsBarMode.single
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
                      controller.setMode(
                        QuickCommandsBarMode.values.byName(value),
                      ),
                    ),
                    itemBuilder: (_) => [
                      for (final (mode, label) in const [
                        (QuickCommandsBarMode.collapsed, '折叠 · 仅标题栏'),
                        (QuickCommandsBarMode.single, '一行 · 横向滚动'),
                        (QuickCommandsBarMode.multi, '多行 · 自动换行'),
                      ])
                        DeskCheckedMenuItem<String>(
                          key: ValueKey('quick-commands-layout-${mode.name}'),
                          value: mode.name,
                          checked: prefs.mode == mode,
                          child: Text(
                            label,
                            style: const TextStyle(fontSize: 12),
                          ),
                        ),
                    ],
                  ),
                  Tool(
                    Icons.tune,
                    '管理快捷命令',
                    () => unawaited(
                      showQuickCommandsDialog(
                        context,
                        controller,
                        hosts: hosts,
                        currentHostId: hostId,
                      ),
                    ),
                    key: const ValueKey('quick-commands-manage'),
                    size: 14,
                  ),
                ],
              ),
            ),
            if (prefs.mode != QuickCommandsBarMode.collapsed)
              if (commands.isEmpty)
                SizedBox(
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
                        onPressed: () => unawaited(
                          showQuickCommandsDialog(
                            context,
                            controller,
                            hosts: hosts,
                            currentHostId: hostId,
                          ),
                        ),
                        style: TextButton.styleFrom(
                          minimumSize: const Size(0, 22),
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                        child: const Text('添加', style: TextStyle(fontSize: 10)),
                      ),
                    ],
                  ),
                )
              else if (prefs.mode == QuickCommandsBarMode.single)
                SizedBox(
                  key: const ValueKey('quick-commands-single'),
                  height: quickCommandsRowHeight,
                  child: ListView(
                    scrollDirection: Axis.horizontal,
                    children: [
                      for (final entry in groups.entries) ...[
                        if (entry.key.isNotEmpty)
                          _GroupLabel(entry.key)
                        else
                          const SizedBox(width: 4),
                        for (final command in entry.value)
                          _QuickCommandChip(
                            command: command,
                            text: expandQuickCommand(
                              command.command,
                              variables,
                            ),
                            enabled: canSend,
                            onSend: onSend,
                          ),
                      ],
                    ],
                  ),
                )
              else
                ConstrainedBox(
                  key: const ValueKey('quick-commands-multi'),
                  constraints: BoxConstraints(
                    maxHeight:
                        quickCommandsRowHeight * quickCommandsMaxRows + 4,
                  ),
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Wrap(
                      spacing: 4,
                      runSpacing: 2,
                      children: [
                        for (final entry in groups.entries) ...[
                          if (entry.key.isNotEmpty) _GroupLabel(entry.key),
                          for (final command in entry.value)
                            _QuickCommandChip(
                              command: command,
                              text: expandQuickCommand(
                                command.command,
                                variables,
                              ),
                              enabled: canSend,
                              onSend: onSend,
                            ),
                        ],
                      ],
                    ),
                  ),
                ),
          ],
        ),
      );
    },
  );
}

/// The name of a tag between its buttons; untagged commands sit first
/// without a label.
class _GroupLabel extends StatelessWidget {
  const _GroupLabel(this.name);
  final String name;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      key: ValueKey('quick-command-group-$name'),
      padding: const EdgeInsets.fromLTRB(6, 0, 6, 0),
      child: Center(
        child: Text(
          name,
          style: TextStyle(fontSize: 10, color: theme.colorScheme.primary),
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
      padding: const EdgeInsets.symmetric(vertical: 3),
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
            minimumSize: const Size(0, 24),
            padding: const EdgeInsets.symmetric(horizontal: 9),
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            visualDensity: VisualDensity.compact,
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
