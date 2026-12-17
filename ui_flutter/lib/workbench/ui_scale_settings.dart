import 'dart:async';

import 'package:flutter/material.dart';

import '../prototype/settings_style.dart';
import 'ui_layout_prefs.dart';

/// Label of one scale step: `1.0×`, `1.15×`, `1.3×` …
String uiScaleLabel(double step) =>
    '${step == step.roundToDouble() ? step.toStringAsFixed(1) : step}×';

/// 设置 → 外观 → 界面缩放 (touch shell): six steps, picked at once. The
/// value lives on this device only; the whole interface — layout dimensions
/// and text together — follows it like the system's display size, while
/// the layout breakpoints keep counting the width before the scale.
class UiScaleSettingsPanel extends StatefulWidget {
  const UiScaleSettingsPanel({super.key, required this.controller});
  final UiLayoutPreferenceController controller;

  @override
  State<UiScaleSettingsPanel> createState() => _UiScaleSettingsPanelState();
}

class _UiScaleSettingsPanelState extends State<UiScaleSettingsPanel> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    unawaited(widget.controller.load());
  }

  @override
  void didUpdateWidget(covariant UiScaleSettingsPanel oldWidget) {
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
    final error = c.error;
    return CompactSettingsToggle(
      child: Column(
        key: const ValueKey('ui-scale-setting'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text('界面缩放', style: TextStyle(fontSize: 13)),
          const SizedBox(height: 4),
          // Car-friendly targets: every step is a 40dp-tall chip; the row
          // wraps on a narrow phone instead of shrinking the chips. The
          // steps come before the note: at 2.0× portrait the settings page
          // is short, and both chip rows must show before any scrolling.
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final step in uiScaleSteps)
                SizedBox(
                  height: 40,
                  child: ChoiceChip(
                    key: ValueKey('ui-scale-${uiScaleLabel(step)}'),
                    label: Text(
                      uiScaleLabel(step),
                      style: const TextStyle(fontSize: 13),
                    ),
                    selected: c.uiScale == step,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => unawaited(c.setUiScale(step)),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            error ??
                '布局与文字一起放大，等同系统显示大小；横竖屏与窄屏单栏的判定不受缩放影响。'
                    '仅保存在本机，不同步。',
            style: TextStyle(
              fontSize: 11,
              color: error == null ? null : Theme.of(context).colorScheme.error,
            ),
          ),
        ],
      ),
    );
  }
}
