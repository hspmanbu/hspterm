import 'dart:async';

import 'package:flutter/material.dart';

import '../src/rust/api.dart' as rust;
import 'controller.dart';

/// Sticky modifier bits shared with the terminal key path (1 = Shift,
/// 2 = Alt, 4 = Ctrl).
const touchShiftModifier = 1, touchAltModifier = 2, touchCtrlModifier = 4;

/// Row height of the strip in logical pixels: compact, so the two rows cost
/// the terminal as little height as possible above the soft keyboard (29dp
/// each; the strip is 59dp in portrait, 30dp with its divider in landscape).
const touchKeybarHeight = 29.0;

/// Label size of a key, shrunk with the row (12dp at 33dp rows before) so
/// the glyph keeps its share of the height and the two rows' labels sit
/// closer together.
const touchKeybarFontSize = 11.0;

/// Long-press auto-repeat of the arrow and Delete keys. The press sends one
/// key at once; after [touchKeyRepeatDelay] the key repeats, and the interval
/// shrinks with the time spent repeating from [touchKeyRepeatStart] down to
/// [touchKeyRepeatFloor]. Lifting the finger or sliding off the key stops it.
const touchKeyRepeatDelay = Duration(milliseconds: 400);
const touchKeyRepeatStart = Duration(milliseconds: 120);
const touchKeyRepeatFloor = Duration(milliseconds: 40);
const _touchKeyRepeatRamp = Duration(seconds: 2);

/// Interval before the next repeat after the key has been repeating for
/// [repeating]: 120 ms at first, 40 ms once it has repeated for two seconds.
Duration touchKeyRepeatInterval(Duration repeating) {
  if (repeating <= Duration.zero) return touchKeyRepeatStart;
  final step =
      (touchKeyRepeatStart - touchKeyRepeatFloor).inMicroseconds *
      repeating.inMicroseconds ~/
      _touchKeyRepeatRamp.inMicroseconds;
  final next = touchKeyRepeatStart.inMicroseconds - step;
  return next < touchKeyRepeatFloor.inMicroseconds
      ? touchKeyRepeatFloor
      : Duration(microseconds: next);
}

/// One key of the Android soft-keyboard auxiliary strip.
class TouchKey {
  const TouchKey(
    this.id,
    this.label, {
    this.key,
    this.text,
    this.repeat = false,
  });
  final String id, label;

  /// Logical key name of the existing hardware key path, null for the sticky
  /// modifier keys.
  final String? key;

  /// Printable text for the symbol keys.
  final String? text;

  /// Holding the key repeats it (the arrow keys); modifiers never repeat.
  final bool repeat;
}

/// The strip's 快 key: opens the touch shell's quick-command sheet (see
/// [TouchKeybar.onQuickCommands]); it sends no key of its own.
const touchQuickKeyId = 'quick';
const touchQuickKey = TouchKey('quick', '快');

/// Keys the strip no longer carries — Del left the second row for the 快
/// key — kept in the quick-command sheet's 更多按键 row, where they stay
/// one tap away (see `touch_quick_commands.dart`). The definitions are the
/// strip's own, so the key sent is exactly what the strip used to send.
const touchMoreKeys = [
  TouchKey('del', 'Del', key: 'Delete'),
  TouchKey('pipe', '|', key: '|', text: '|'),
  TouchKey('tilde', '~', key: '~', text: '~'),
];

/// Both rows carry the same number of keys, so every key is as wide as its
/// neighbour above or below: the two rows align.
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
  TouchKey('left', '←', key: 'ArrowLeft', repeat: true),
  TouchKey('down', '↓', key: 'ArrowDown', repeat: true),
  TouchKey('up', '↑', key: 'ArrowUp', repeat: true),
  TouchKey('right', '→', key: 'ArrowRight', repeat: true),
  TouchKey('pgup', 'PgUp', key: 'PageUp'),
  TouchKey('pgdn', 'PgDn', key: 'PageDown'),
  TouchKey('home', 'Home', key: 'Home'),
  TouchKey('end', 'End', key: 'End'),
  touchQuickKey,
];

/// One row for landscape: the same keys in the order a terminal wants them
/// (Esc / Tab / the three modifiers, the arrows, 快 right after them, then
/// the rest), in a horizontally scrollable line — the low-frequency keys
/// sit past the right edge until the user scrolls for them. 快 sits within
/// the first screen of every landscape width (the tenth key), where Del
/// used to be.
const touchKeyLandscapeOrder = [
  'esc',
  'tab',
  'shift',
  'ctrl',
  'alt',
  'left',
  'down',
  'up',
  'right',
  'quick',
  'pgup',
  'pgdn',
  'home',
  'end',
  'minus',
  'slash',
  'pipe',
  'tilde',
];

/// Width of one key in the single landscape row (scrolls instead of
/// squeezing 18 keys into the width).
const touchKeyLandscapeKeyWidth = 58.0;

/// The single landscape row, built from the two portrait rows' keys.
final touchKeyLandscapeRow = List<TouchKey>.unmodifiable([
  for (final id in touchKeyLandscapeOrder)
    touchKeyRow1.firstWhere(
      (k) => k.id == id,
      orElse: () => touchKeyRow2.firstWhere((k) => k.id == id),
    ),
]);

/// Auxiliary key strip shown by the touch shell while the soft keyboard is
/// open, or — by the user's preference — at the bottom of the terminal all
/// the time. Every key is handed to [onKey], which the workbench routes into
/// the focused terminal's existing key path (controller.key); nothing is
/// executed locally and no local shell is involved. Shift/Ctrl/Alt are
/// one-shot sticky modifiers kept on the controller so the next
/// soft-keyboard character (which arrives as IME text, not as a key event)
/// carries them too; sticky Shift followed by the keyboard's Enter sends a
/// line feed instead of a carriage return (see
/// TerminalController.touchShiftEnterLf).
///
/// A key fires the moment it is pressed. The arrow keys keep firing while
/// held (see [touchKeyRepeatDelay]); lifting the finger or sliding it off
/// the key stops the repeat, and a repeat key event carries kind 1 exactly
/// like a hardware key's auto-repeat.
///
/// The last key of the second row is 快, which sends nothing: it opens the
/// touch shell's quick-command sheet through [onQuickCommands] when the
/// finger lifts on it (a panel opener behaves like a button, not like a
/// key). Del left the strip for it and lives on in the sheet's 更多按键
/// row ([touchMoreKeys]).
///
/// Portrait shows the two aligned rows; landscape ([singleLine]) shows one
/// horizontally scrollable row with every key (see [touchKeyLandscapeRow]).
class TouchKeybar extends StatelessWidget {
  const TouchKeybar({
    super.key,
    required this.controller,
    required this.onKey,
    this.onQuickCommands,
    this.row1 = touchKeyRow1,
    this.row2 = touchKeyRow2,
    this.singleLine = false,
  });
  final TerminalController controller;
  final void Function(rust.KeyboardInput input) onKey;

  /// Opens the quick-command sheet: the 快 key's action. Null leaves the key
  /// in place but inert and dimmed (a strip without a sheet behind it, as
  /// in tests of the keys themselves).
  final VoidCallback? onQuickCommands;
  final List<TouchKey> row1, row2;
  final bool singleLine;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    if (singleLine) {
      return Material(
        key: const ValueKey('touch-keybar'),
        color: scheme.surface,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Divider(height: 1),
            SizedBox(
              key: const ValueKey('touch-keybar-row-single'),
              height: touchKeybarHeight,
              child: SingleChildScrollView(
                key: const ValueKey('touch-keybar-scroll'),
                scrollDirection: Axis.horizontal,
                child: SizedBox(
                  width:
                      touchKeyLandscapeRow.length * touchKeyLandscapeKeyWidth,
                  child: Row(
                    children: [
                      for (final key in touchKeyLandscapeRow)
                        SizedBox(
                          width: touchKeyLandscapeKeyWidth,
                          child: _TouchKeyButton(
                            key: ValueKey('touch-key-${key.id}'),
                            definition: key,
                            controller: controller,
                            onKey: onKey,
                            onQuick: onQuickCommands,
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    }
    // The wider row decides the column count; the other is padded with empty
    // slots so the keys of both rows stay the same width.
    final columns = row1.length > row2.length ? row1.length : row2.length;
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
            fill: columns - row1.length,
            controller: controller,
            onKey: onKey,
            onQuick: onQuickCommands,
          ),
          _TouchKeyRow(
            rowKey: const ValueKey('touch-keybar-row-2'),
            keys: row2,
            fill: columns - row2.length,
            controller: controller,
            onKey: onKey,
            onQuick: onQuickCommands,
          ),
        ],
      ),
    );
  }
}

/// The input a strip key stands for when it is pressed away from the strip
/// (the quick-command sheet's 更多按键 row): the key itself, with the
/// controller's sticky modifiers riding along and consumed by the press,
/// exactly as a press on the strip consumes them.
rust.KeyboardInput takeTouchKey(TerminalController controller, TouchKey key) {
  final mods = controller.touchModifiers.value;
  if (mods != 0) controller.touchModifierBits = 0;
  return rust.KeyboardInput(
    key: key.key!,
    text: key.text,
    modifiers: mods,
    kind: 0,
  );
}

class _TouchKeyRow extends StatelessWidget {
  const _TouchKeyRow({
    required this.rowKey,
    required this.keys,
    required this.fill,
    required this.controller,
    required this.onKey,
    required this.onQuick,
  });
  final Key rowKey;
  final List<TouchKey> keys;

  /// Empty slots appended so both rows span the same number of columns.
  final int fill;
  final TerminalController controller;
  final void Function(rust.KeyboardInput input) onKey;
  final VoidCallback? onQuick;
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
              onQuick: onQuick,
            ),
          ),
        for (var i = 0; i < fill; i++) const Expanded(child: SizedBox.expand()),
      ],
    ),
  );
}

class _TouchKeyButton extends StatefulWidget {
  const _TouchKeyButton({
    super.key,
    required this.definition,
    required this.controller,
    required this.onKey,
    required this.onQuick,
  });
  final TouchKey definition;
  final TerminalController controller;
  final void Function(rust.KeyboardInput input) onKey;

  /// The 快 key's action (see [TouchKeybar.onQuickCommands]).
  final VoidCallback? onQuick;

  @override
  State<_TouchKeyButton> createState() => _TouchKeyButtonState();
}

class _TouchKeyButtonState extends State<_TouchKeyButton> {
  /// The pointer holding the key, null once it lifted or slid off.
  int? _pointer;
  Timer? _timer;
  Duration _repeating = Duration.zero;

  TouchKey get definition => widget.definition;

  /// The 快 key: a button that opens the quick-command sheet on release.
  bool get _isQuick => definition.id == touchQuickKeyId;
  int get _modifier => switch (definition.id) {
    'shift' => touchShiftModifier,
    'ctrl' => touchCtrlModifier,
    'alt' => touchAltModifier,
    _ => 0,
  };

  /// One key through the terminal's key path. The first press carries kind 0
  /// and the one-shot sticky modifiers; an auto-repeat carries kind 1, like
  /// a hardware key held down, and no modifier (the press consumed them).
  /// 快 sends nothing: it opens the sheet.
  void _fire({required bool repeat}) {
    final controller = widget.controller;
    if (_isQuick) {
      if (!repeat) widget.onQuick?.call();
      return;
    }
    final mods = controller.touchModifiers.value;
    final modifier = _modifier;
    if (definition.key == null) {
      if (!repeat) {
        controller.touchModifierBits = mods & modifier != 0
            ? mods & ~modifier
            : mods | modifier;
      }
      return;
    }
    if (mods != 0) controller.touchModifierBits = 0;
    widget.onKey(
      rust.KeyboardInput(
        key: definition.key!,
        text: definition.text,
        modifiers: mods,
        kind: repeat ? 1 : 0,
      ),
    );
  }

  void _down(PointerDownEvent event) {
    // A second finger on a held key changes nothing.
    if (_pointer != null) return;
    _pointer = event.pointer;
    setState(() {});
    // 快 acts when the finger lifts on it, like any button that opens a
    // panel; it never repeats.
    if (_isQuick) return;
    _fire(repeat: false);
    if (!definition.repeat) return;
    _repeating = Duration.zero;
    _timer = Timer(touchKeyRepeatDelay, _repeat);
  }

  void _repeat() {
    _timer = null;
    if (_pointer == null) return;
    _fire(repeat: true);
    _repeating += touchKeyRepeatInterval(_repeating);
    _timer = Timer(touchKeyRepeatInterval(_repeating), _repeat);
  }

  /// The finger left the key: the hold is over for good, like a platform
  /// cancel — coming back does not resume the repeat.
  void _move(PointerMoveEvent event) {
    if (event.pointer != _pointer) return;
    final box = context.findRenderObject();
    if (box is RenderBox &&
        (Offset.zero & box.size).contains(event.localPosition)) {
      return;
    }
    _stop();
  }

  /// The finger lifted on the key it still held (sliding off cleared the
  /// hold): a key's release sends nothing; 快 opens the sheet now.
  void _up(PointerEvent event) {
    if (event.pointer != _pointer) return;
    final activate = _isQuick;
    _stop();
    if (activate) widget.onQuick?.call();
  }

  /// A cancelled pointer (route change, app pause) drops the hold; 快 does
  /// not open on a cancel, like any button.
  void _cancel(PointerEvent event) {
    if (event.pointer == _pointer) _stop();
  }

  void _stop() {
    _timer?.cancel();
    _timer = null;
    if (_pointer == null) return;
    _pointer = null;
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final modifier = _modifier;
    final held = _pointer != null;
    return ValueListenableBuilder<int>(
      valueListenable: widget.controller.touchModifiers,
      builder: (context, mods, _) {
        final sticky = modifier != 0 && mods & modifier != 0;
        return Semantics(
          button: true,
          toggled: modifier != 0 ? sticky : null,
          // Assistive technology activates the key like a tap: one key.
          onTap: () => _fire(repeat: false),
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: _down,
            onPointerMove: _move,
            onPointerUp: _up,
            onPointerCancel: _cancel,
            child: Container(
              height: touchKeybarHeight,
              decoration: BoxDecoration(
                color: sticky
                    ? scheme.primary.withValues(alpha: .28)
                    : held
                    ? scheme.onSurface.withValues(alpha: .12)
                    : null,
                border: Border(right: BorderSide(color: scheme.outlineVariant)),
              ),
              child: Center(
                child: Text(
                  definition.label,
                  maxLines: 1,
                  style: TextStyle(
                    fontSize: touchKeybarFontSize,
                    // 快 reads as the panel opener it is (the theme's
                    // accent), dimmed while nothing stands behind it.
                    color: sticky
                        ? scheme.primary
                        : _isQuick
                        ? (widget.onQuick == null
                              ? Theme.of(context).hintColor
                              : scheme.primary)
                        : scheme.onSurfaceVariant,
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
