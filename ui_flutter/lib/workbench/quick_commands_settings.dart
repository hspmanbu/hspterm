import 'dart:async';

import 'package:flutter/material.dart';

import '../prototype/settings_style.dart';
import 'quick_commands.dart';
import 'quick_commands_dialog.dart';

/// Settings entry of the quick-command area (设置 → 终端与输入, desktop
/// only): whether it shows, where it sits and how much of it. Every
/// control saves at once; a failed save keeps the value in effect for this
/// run and is reported under the controls.
class QuickCommandsSettingsPanel extends StatefulWidget {
  const QuickCommandsSettingsPanel({
    super.key,
    required this.controller,
    this.hosts = const [],
    this.currentHostId,
  });
  final QuickCommandsController controller;

  /// Known hosts for the management dialog's scope choice.
  final List<(String id, String name)> hosts;
  final String? currentHostId;

  @override
  State<QuickCommandsSettingsPanel> createState() =>
      _QuickCommandsSettingsPanelState();
}

class _QuickCommandsSettingsPanelState
    extends State<QuickCommandsSettingsPanel> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    unawaited(widget.controller.load());
  }

  @override
  void didUpdateWidget(covariant QuickCommandsSettingsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
      unawaited(widget.controller.load());
    }
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final prefs = c.prefs.value;
    final theme = Theme.of(context);
    final error = c.error;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          '快捷命令',
          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 4),
        const Text(
          '终端区域下方的常用命令按钮（仅桌面）。点击即把命令文本发送到当前终端；'
          '不新增本地 Shell，不包含凭据。命令列表保存在加密配置中；显示设置与折叠状态仅在本机记忆。'
          '按钮按分类分段、自动换行，点击分类名可折叠该分类；按钮区标题栏可随时整体折叠。',
          style: TextStyle(fontSize: 10),
        ),
        CompactSettingsToggle(
          child: SwitchListTile(
            key: const ValueKey('quick-commands-enabled'),
            contentPadding: EdgeInsets.zero,
            title: const Text('在终端区域显示快捷命令'),
            subtitle: Text(
              error ?? '关闭后终端区域恢复原样；命令列表保留，重新打开后照常显示。',
              style: TextStyle(
                fontSize: 11,
                color: error == null ? null : theme.colorScheme.error,
              ),
            ),
            value: prefs.enabled,
            onChanged: (value) => unawaited(c.setEnabled(value)),
          ),
        ),
        SettingsField(
          child: DropdownButtonFormField<String>(
            key: const ValueKey('quick-commands-position'),
            initialValue: prefs.position.name,
            isExpanded: true,
            decoration: const InputDecoration(labelText: '位置'),
            items: const [
              DropdownMenuItem(value: 'below', child: Text('终端下方')),
              DropdownMenuItem(value: 'above', child: Text('终端上方（标签栏之下）')),
            ],
            onChanged: (value) {
              if (value != null) {
                unawaited(
                  c.setPosition(QuickCommandsPosition.values.byName(value)),
                );
              }
            },
          ),
        ),
        SettingsField(
          child: DropdownButtonFormField<String>(
            key: const ValueKey('quick-commands-mode'),
            initialValue: prefs.mode.name,
            isExpanded: true,
            decoration: const InputDecoration(labelText: '默认展开方式'),
            items: const [
              DropdownMenuItem(value: 'collapsed', child: Text('折叠 · 仅标题栏')),
              DropdownMenuItem(
                value: 'multi',
                child: Text('多行 · 按分类分段 · 自动换行'),
              ),
            ],
            onChanged: (value) {
              if (value != null) {
                unawaited(c.setMode(QuickCommandsBarMode.values.byName(value)));
              }
            },
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: OutlinedButton.icon(
            key: const ValueKey('quick-commands-open-manager'),
            onPressed: () => unawaited(
              showQuickCommandsDialog(
                context,
                c,
                hosts: widget.hosts,
                currentHostId: widget.currentHostId,
              ),
            ),
            icon: const Icon(Icons.tune, size: 16),
            label: const Text('管理快捷命令…'),
          ),
        ),
        const SizedBox(height: 14),
      ],
    );
  }
}
