import 'package:flutter/material.dart';

/// Strip above the soft keyboard on Android: the keys a soft keyboard cannot
/// send (Tab, Shift+Tab) plus undo, redo, save and find. Every action is
/// routed to the pane, the undo controller or the editor controller; nothing
/// here takes focus, so the keyboard stays on the text.
class FileEditorTouchBar extends StatelessWidget {
  const FileEditorTouchBar({
    super.key,
    required this.onTab,
    required this.onOutdent,
    required this.onUndo,
    required this.onRedo,
    required this.onSave,
    required this.onFind,
    required this.canUndo,
    required this.canRedo,
    required this.canSave,
  });
  final VoidCallback onTab, onOutdent, onFind;
  final VoidCallback? onUndo, onRedo, onSave;
  final bool canUndo, canRedo, canSave;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final buttonStyle = TextButton.styleFrom(
      visualDensity: VisualDensity.compact,
      minimumSize: const Size(48, 36),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      foregroundColor: scheme.onSurface,
    );
    final iconStyle = IconButton.styleFrom(
      visualDensity: VisualDensity.compact,
      minimumSize: const Size(44, 36),
      foregroundColor: scheme.onSurface,
    );
    return Material(
      key: const ValueKey('editor-touch-bar'),
      color: scheme.surfaceContainerHighest.withValues(alpha: .5),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextButton.icon(
              key: const ValueKey('editor-touch-outdent'),
              style: buttonStyle,
              onPressed: onOutdent,
              icon: const Icon(Icons.format_indent_decrease, size: 18),
              label: const Text('⇤'),
            ),
            TextButton.icon(
              key: const ValueKey('editor-touch-tab'),
              style: buttonStyle,
              onPressed: onTab,
              icon: const Icon(Icons.format_indent_increase, size: 18),
              label: const Text('Tab'),
            ),
            IconButton(
              key: const ValueKey('editor-touch-undo'),
              style: iconStyle,
              tooltip: '撤销',
              onPressed: canUndo ? onUndo : null,
              icon: const Icon(Icons.undo, size: 20),
            ),
            IconButton(
              key: const ValueKey('editor-touch-redo'),
              style: iconStyle,
              tooltip: '重做',
              onPressed: canRedo ? onRedo : null,
              icon: const Icon(Icons.redo, size: 20),
            ),
            IconButton(
              key: const ValueKey('editor-touch-save'),
              style: iconStyle,
              tooltip: '保存到原服务器',
              onPressed: canSave ? onSave : null,
              icon: const Icon(Icons.save_outlined, size: 20),
            ),
            IconButton(
              key: const ValueKey('editor-touch-find'),
              style: iconStyle,
              tooltip: '查找 / 替换',
              onPressed: onFind,
              icon: const Icon(Icons.search, size: 20),
            ),
          ],
        ),
      ),
    );
  }
}
