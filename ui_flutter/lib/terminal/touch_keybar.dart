import 'package:flutter/material.dart';

import '../src/rust/api.dart' as rust;
import 'controller.dart';

/// Sticky modifier bits shared with the terminal key path (1 = Shift,
/// 2 = Alt, 4 = Ctrl).
const touchShiftModifier = 1, touchAltModifier = 2, touchCtrlModifier = 4;

/// Row height of the strip in logical pixels: compact, so the two rows cost
/// the terminal as little height as possible above the soft keyboard.
const touchKeybarHeight = 33.0;

/// One key of the Android soft-keyboard auxiliary strip.
class TouchKey {
  const TouchKey(this.id, this.label, {this.key, this.text});
  final String id, label;

  /// Logical key name of the existing hardware key path, null for the sticky
  /// modifier keys.
  final String? key;

  /// Printable text for the symbol keys.
  final String? text;
}

const touchKeyRow1 = [
  TouchKey('esc', 'Esc', key: 'Escape'),
  TouchKey('tab', 'Tab', key: 'Tab'),
  TouchKey('shift', 'Shift'),
  TouchKey('ctrl', 'Ctrl'),
  TouchKey('alt', 'Alt'),
  TouchKey('minus', '-', key: '-', text: '-'),
  TouchKey('slash', '/', key: '/', text: '/'),
  TouchKey('pipe', '|', key: '|', text: '|'),
  TouchKey('tilde', '~', key: '~', text: '~'),
];
const touchKeyRow2 = [
  TouchKey('left', '←', key: 'ArrowLeft'),
  TouchKey('down', '↓', key: 'ArrowDown'),
  TouchKey('up', '↑', key: 'ArrowUp'),
  TouchKey('right', '→', key: 'ArrowRight'),
  TouchKey('pgup', 'PgUp', key: 'PageUp'),
  TouchKey('pgdn', 'PgDn', key: 'PageDown'),
  TouchKey('home', 'Home', key: 'Home'),
  TouchKey('end', 'End', key: 'End'),
];

/// Auxiliary key strip shown by the touch shell while the soft keyboard is
/// open. Every key is handed to [onKey], which the workbench routes into the
/// focused terminal's existing key path (controller.key); nothing is executed
/// locally and no local shell is involved. Shift/Ctrl/Alt are one-shot sticky
/// modifiers kept on the controller so the next soft-keyboard character
/// (which arrives as IME text, not as a key event) carries them too; sticky
/// Shift followed by the keyboard's Enter sends a line feed instead of a
/// carriage return (see TerminalController.touchShiftEnterLf).
class TouchKeybar extends StatelessWidget {
  const TouchKeybar({
    super.key,
    required this.controller,
    required this.onKey,
    this.row1 = touchKeyRow1,
    this.row2 = touchKeyRow2,
  });
  final TerminalController controller;
  final void Function(rust.KeyboardInput input) onKey;
  final List<TouchKey> row1, row2;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Material(
      key: const ValueKey('touch-keybar'),
      color: scheme.surface,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Divider(height: 1),
          _TouchKeyRow(
            rowKey: const ValueKey('touch-keybar-row-1'),
            keys: row1,
            controller: controller,
            onKey: onKey,
          ),
          _TouchKeyRow(
            rowKey: const ValueKey('touch-keybar-row-2'),
            keys: row2,
            controller: controller,
            onKey: onKey,
          ),
        ],
      ),
    );
  }
}

class _TouchKeyRow extends StatelessWidget {
  const _TouchKeyRow({
    required this.rowKey,
    required this.keys,
    required this.controller,
    required this.onKey,
  });
  final Key rowKey;
  final List<TouchKey> keys;
  final TerminalController controller;
  final void Function(rust.KeyboardInput input) onKey;

  @override
  Widget build(BuildContext context) => SizedBox(
    key: rowKey,
    height: touchKeybarHeight,
    child: Row(
      children: [
        for (final key in keys)
          Expanded(
            child: _TouchKeyButton(
              key: ValueKey('touch-key-${key.id}'),
              definition: key,
              controller: controller,
              onKey: onKey,
            ),
          ),
      ],
    ),
  );
}

class _TouchKeyButton extends StatelessWidget {
  const _TouchKeyButton({
    super.key,
    required this.definition,
    required this.controller,
    required this.onKey,
  });
  final TouchKey definition;
  final TerminalController controller;
  final void Function(rust.KeyboardInput input) onKey;

  int get _modifier => switch (definition.id) {
    'shift' => touchShiftModifier,
    'ctrl' => touchCtrlModifier,
    'alt' => touchAltModifier,
    _ => 0,
  };

  void _tap() {
    final mods = controller.touchModifiers.value;
    final modifier = _modifier;
    if (definition.key == null) {
      controller.touchModifierBits = mods & modifier != 0
          ? mods & ~modifier
          : mods | modifier;
      return;
    }
    // One shot: the key consumes the sticky modifiers it was pressed with.
    if (mods != 0) controller.touchModifierBits = 0;
    onKey(
      rust.KeyboardInput(
        key: definition.key!,
        text: definition.text,
        modifiers: mods,
        kind: 0,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final modifier = _modifier;
    return ValueListenableBuilder<int>(
      valueListenable: controller.touchModifiers,
      builder: (context, mods, _) {
        final sticky = modifier != 0 && mods & modifier != 0;
        return Semantics(
          button: true,
          toggled: modifier != 0 ? sticky : null,
          child: InkWell(
            onTap: _tap,
            child: Container(
              height: touchKeybarHeight,
              decoration: BoxDecoration(
                color: sticky ? scheme.primary.withValues(alpha: .28) : null,
                border: Border(right: BorderSide(color: scheme.outlineVariant)),
              ),
              child: Center(
                child: Text(
                  definition.label,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: 12,
                    color: sticky ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
