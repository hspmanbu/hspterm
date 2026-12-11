import 'dart:ui' show Tristate;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/touch_keybar.dart';
import 'package:hspterm/terminal/view.dart';

import 'support/fake_backend.dart';

void main() {
  late FakeBackend b;
  late TerminalController c;
  final view = GlobalKey<TerminalViewState>();

  Future<void> mount(WidgetTester tester) async {
    b = FakeBackend();
    c = TerminalController(b);
    await c.start();
    c.phase = 'Connected';
    c.generation = 1;
    c.applyFrame(fixture(line: 'input', cursorRow: 1));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              Expanded(
                child: TerminalView(key: view, controller: c),
              ),
              TouchKeybar(
                controller: c,
                onKey: (input) => view.currentState!.sendKey(input),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    view.currentState!.focusTerminal();
    await tester.pumpAndSettle();
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  }

  testWidgets('every key reaches controller.key through the view key path', (
    tester,
  ) async {
    await mount(tester);
    try {
      final expected = <String, String?>{
        'esc': 'Escape',
        'tab': 'Tab',
        'left': 'ArrowLeft',
        'down': 'ArrowDown',
        'up': 'ArrowUp',
        'right': 'ArrowRight',
        'pgup': 'PageUp',
        'pgdn': 'PageDown',
        'home': 'Home',
        'end': 'End',
      };
      for (final entry in expected.entries) {
        await tester.tap(find.byKey(ValueKey('touch-key-${entry.key}')));
        await tester.pump();
        expect(b.keys.last.key, entry.value, reason: entry.key);
        expect(b.keys.last.modifiers, 0);
        expect(b.keys.last.kind, 0);
      }
      // Symbol keys carry their printable text exactly once.
      for (final (id, symbol) in [
        ('minus', '-'),
        ('slash', '/'),
        ('pipe', '|'),
        ('tilde', '~'),
      ]) {
        await tester.tap(find.byKey(ValueKey('touch-key-$id')));
        await tester.pump();
        expect(b.keys.last.key, symbol);
        expect(b.keys.last.text, symbol);
        expect(b.keys.last.modifiers, 0);
      }
      expect(b.texts, isEmpty);
      // No selection, no synthetic mouse events: the strip only sends keys.
      expect(b.mouseActions, isEmpty);
    } finally {
      await unmount(tester);
    }
  });

  testWidgets(
    'Ctrl and Alt are one-shot sticky modifiers for keys and IME text',
    (tester) async {
      await mount(tester);
      try {
        // Ctrl + soft-keyboard character: the IME commits plain text, so the
        // sticky modifier is applied to that character as a key event.
        var typed = '';
        Future<void> commit(String text) async {
          typed += text;
          tester.testTextInput.updateEditingValue(
            TextEditingValue(
              text: '\u200b$typed',
              selection: TextSelection.collapsed(offset: 1 + typed.length),
            ),
          );
          await tester.pump();
        }

        // Ctrl + ArrowLeft travels as one key event with the modifier bit.
        await tester.tap(find.byKey(const ValueKey('touch-key-ctrl')));
        await tester.pump();
        expect(c.touchModifiers.value, touchCtrlModifier);
        await tester.tap(find.byKey(const ValueKey('touch-key-left')));
        await tester.pump();
        expect(b.keys.last.key, 'ArrowLeft');
        expect(b.keys.last.modifiers, touchCtrlModifier);
        expect(c.touchModifiers.value, 0, reason: 'one shot');

        await tester.tap(find.byKey(const ValueKey('touch-key-ctrl')));
        await tester.pump();
        await commit('c');
        expect(b.keys.last.key, 'c');
        expect(b.keys.last.modifiers, touchCtrlModifier);
        expect(b.keys.last.kind, 0);
        expect(c.touchModifiers.value, 0);
        expect(b.texts, isEmpty);

        // Alt behaves the same way.
        await tester.tap(find.byKey(const ValueKey('touch-key-alt')));
        await tester.pump();
        expect(c.touchModifiers.value, touchAltModifier);
        await commit('f');
        expect(b.keys.last.key, 'f');
        expect(b.keys.last.modifiers, touchAltModifier);
        expect(c.touchModifiers.value, 0);

        // Tapping the modifier twice cancels it; the next character is plain.
        await tester.tap(find.byKey(const ValueKey('touch-key-ctrl')));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('touch-key-ctrl')));
        await tester.pump();
        expect(c.touchModifiers.value, 0);
        await commit('x');
        expect(b.texts.last, 'x');

        // The sticky key is highlighted while armed.
        await tester.tap(find.byKey(const ValueKey('touch-key-ctrl')));
        await tester.pump();
        final handle = tester.ensureSemantics();
        try {
          final node = tester.getSemantics(
            find.byKey(const ValueKey('touch-key-ctrl')),
          );
          expect(node.flagsCollection.isToggled, Tristate.isTrue);
        } finally {
          handle.dispose();
        }
      } finally {
        await unmount(tester);
      }
    },
  );

  testWidgets(
    'Esc/arrow reach the focused terminal; sticky clears on focus loss',
    (tester) async {
      await mount(tester);
      try {
        await tester.tap(find.byKey(const ValueKey('touch-key-esc')));
        await tester.pump();
        expect(b.keys.single.key, 'Escape');
        await tester.tap(find.byKey(const ValueKey('touch-key-ctrl')));
        await tester.pump();
        expect(c.touchModifiers.value, touchCtrlModifier);
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        expect(c.touchModifiers.value, 0);
      } finally {
        await unmount(tester);
      }
    },
  );

  testWidgets('Shift is sticky; Shift + keyboard Enter sends a line feed', (
    tester,
  ) async {
    touchShellOverride = true;
    try {
      await mount(tester);
      try {
        // Shift + Tab travels as one key event with the Shift bit (backtab).
        await tester.tap(find.byKey(const ValueKey('touch-key-shift')));
        await tester.pump();
        expect(c.touchModifiers.value, touchShiftModifier);
        await tester.tap(find.byKey(const ValueKey('touch-key-tab')));
        await tester.pump();
        expect(b.keys.last.key, 'Tab');
        expect(b.keys.last.modifiers, touchShiftModifier);
        expect(c.touchModifiers.value, 0, reason: 'one shot');

        // The soft keyboard's Enter with sticky Shift: NL (\n) through the
        // controller, not the carriage return.
        await tester.tap(find.byKey(const ValueKey('touch-key-shift')));
        await tester.pump();
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(b.texts, ['\n']);
        expect(
          b.keys.where((input) => input.key == 'Enter'),
          isEmpty,
          reason: 'no CR key event for Shift+Enter',
        );
        expect(c.touchModifiers.value, 0);

        // Plain Enter keeps sending the carriage return key.
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(b.keys.last.key, 'Enter');
        expect(b.keys.last.modifiers, 0);
        expect(b.texts, ['\n']);
      } finally {
        await unmount(tester);
      }
    } finally {
      touchShellOverride = null;
    }
  });

  testWidgets('desktop: sticky Shift on the keybar leaves Enter untouched', (
    tester,
  ) async {
    expect(touchShellOverride, isNull);
    await mount(tester);
    try {
      await tester.tap(find.byKey(const ValueKey('touch-key-shift')));
      await tester.pump();
      expect(c.touchModifiers.value, touchShiftModifier);
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      // Desktop: Enter stays the plain carriage return key, sticky or not.
      expect(b.keys.last.key, 'Enter');
      expect(b.keys.last.modifiers, 0);
      expect(b.texts, isEmpty);
    } finally {
      await unmount(tester);
    }
  });

  testWidgets('the strip is compact: 33dp rows', (tester) async {
    await mount(tester);
    try {
      expect(touchKeybarHeight, 33);
      for (final row in const ['touch-keybar-row-1', 'touch-keybar-row-2']) {
        expect(
          tester.getSize(find.byKey(ValueKey(row))).height,
          touchKeybarHeight,
        );
      }
    } finally {
      await unmount(tester);
    }
  });

  test('symbol key definitions map to single printable characters', () {
    for (final key in [...touchKeyRow1, ...touchKeyRow2]) {
      if (key.key == null) continue;
      if (key.text != null) {
        expect(key.text, key.key);
        expect(key.key!.runes.length, 1);
      }
    }
    expect(touchKeyRow1.map((k) => k.id), [
      'esc',
      'tab',
      'shift',
      'ctrl',
      'alt',
      'minus',
      'slash',
      'pipe',
      'tilde',
    ]);
    expect(touchKeyRow2.map((k) => k.id), [
      'left',
      'down',
      'up',
      'right',
      'pgup',
      'pgdn',
      'home',
      'end',
    ]);
  });
}
