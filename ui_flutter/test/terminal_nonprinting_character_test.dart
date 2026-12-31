//! Windows embedder regression: a navigation key's WM_CHAR character reached
//! the remote as typed text — End arrived as U+00FF beside its own \x1b[F.
//! The embedder attaches that character to the key event (and can commit it
//! through the text path right after the handled key event); these tests pin
//! that a non-printing key never travels as text, that the platform echo is
//! dropped once, and that real typing, a printable key after the navigation
//! key and an IME composition are untouched.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/view.dart';

import 'support/fake_backend.dart';

void main() {
  // Controller construction must stay inside each test's fake-async zone
  // (the same pattern as the other terminal tests) or its input-ordering
  // futures never progress under pump.
  late FakeBackend b;
  late TerminalController c;
  var now = 0;

  Future<void> initSession() async {
    b = FakeBackend();
    c = TerminalController(b);
    await c.start();
    c.id = 1;
    c.phase = 'Connected';
    c.generation = 3;
    now = 0;
    TerminalViewState.debugNowMs = () => now;
  }

  tearDown(() {
    TerminalViewState.debugNowMs = () => DateTime.now().millisecondsSinceEpoch;
  });

  Future<void> mountTerminal(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: TerminalView(controller: c)),
      ),
    );
    await tester.pumpAndSettle();
    tester.state<TerminalViewState>(find.byType(TerminalView)).focusTerminal();
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'SSH terminal');
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  }

  /// Press deliveries only (key releases are protocol events).
  Iterable<rust.KeyboardInput> presses() => b.keys.where((k) => k.kind != 2);

  /// The Windows shape of a navigation key: the embedder's WM_CHAR character
  /// rides the key down event (0xFF for End on the reporting machine).
  const echo = '\u00ff';

  testWidgets(
    'a navigation key with a Windows character sends only its sequence',
    (tester) async {
      await initSession();
      await mountTerminal(tester);
      try {
        final navigation = <LogicalKeyboardKey, String>{
          LogicalKeyboardKey.end: 'End',
          LogicalKeyboardKey.home: 'Home',
          LogicalKeyboardKey.pageUp: 'PageUp',
          LogicalKeyboardKey.pageDown: 'PageDown',
          LogicalKeyboardKey.arrowLeft: 'ArrowLeft',
          LogicalKeyboardKey.arrowUp: 'ArrowUp',
          LogicalKeyboardKey.arrowRight: 'ArrowRight',
          LogicalKeyboardKey.arrowDown: 'ArrowDown',
          LogicalKeyboardKey.insert: 'Insert',
          LogicalKeyboardKey.delete: 'Delete',
          LogicalKeyboardKey.f1: 'F1',
        };
        for (final entry in navigation.entries) {
          await tester.sendKeyDownEvent(entry.key, character: echo);
          await tester.pump();
          final press = presses().last;
          expect(press.key, entry.value, reason: '${entry.value} is a key');
          expect(press.text, isNull, reason: '${entry.value} carries no text');
          expect(
            press.shifted,
            isNull,
            reason: '${entry.value} is not shifted',
          );
          expect(press.base, isNull, reason: '${entry.value} has no base');
          expect(press.modifiers, 0);
          expect(press.kind, 0);
          await tester.sendKeyUpEvent(entry.key);
          await tester.pump();
        }
        // Long past the fallback delay: nothing was typed.
        await tester.pump(const Duration(seconds: 1));
        expect(presses().length, navigation.length);
        expect(b.texts, isEmpty);
      } finally {
        await unmount(tester);
      }
    },
  );

  testWidgets(
    'a held navigation key repeating with a character types nothing',
    (tester) async {
      await initSession();
      await mountTerminal(tester);
      try {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.end, character: echo);
        await tester.pump();
        await tester.sendKeyRepeatEvent(
          LogicalKeyboardKey.end,
          character: echo,
        );
        await tester.pump();
        await tester.sendKeyRepeatEvent(
          LogicalKeyboardKey.end,
          character: echo,
        );
        await tester.pump(const Duration(seconds: 1));
        expect(presses().map((k) => '${k.key}:${k.kind}'), [
          'End:0',
          'End:1',
          'End:1',
        ]);
        expect(
          presses().every((k) => k.text == null && k.shifted == null),
          isTrue,
        );
        expect(b.texts, isEmpty);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.end);
        await tester.pumpAndSettle();
      } finally {
        await unmount(tester);
      }
    },
  );

  testWidgets(
    'the platform echo of End through the text path is dropped once',
    (tester) async {
      await initSession();
      await mountTerminal(tester);
      try {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.end, character: echo);
        await tester.pump();
        // The embedder commits the key's WM_CHAR on the IME connection after
        // the handled key event: the standalone WM_CHAR of End.
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(text: '\u200b$echo'),
        );
        await tester.pump();
        expect(presses().map((k) => k.key), ['End']);
        expect(b.texts, isEmpty, reason: 'the echo never reaches the remote');

        // The window is one-shot: a second lone character of the same shape
        // is typing (Alt+numeric entry, a layout key) and is delivered.
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(text: '\u200b$echo$echo'),
        );
        await tester.pump();
        expect(b.texts, [echo]);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.end);
        await tester.pumpAndSettle();
      } finally {
        await unmount(tester);
      }
    },
  );

  testWidgets('a lone character long after End is typing and is delivered', (
    tester,
  ) async {
    await initSession();
    await mountTerminal(tester);
    try {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.end, character: echo);
      await tester.pump();
      now = 1000;
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(text: '\u200b$echo'),
      );
      await tester.pump();
      expect(presses().map((k) => k.key), ['End']);
      expect(b.texts, [echo]);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.end);
      await tester.pumpAndSettle();
    } finally {
      await unmount(tester);
    }
  });

  testWidgets('a printable key after End owns its commit', (tester) async {
    await initSession();
    await mountTerminal(tester);
    try {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.end, character: echo);
      await tester.pump();
      // The platform text path delivers the next printable key as usual.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA, character: 'a');
      await tester.pump();
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(text: '\u200ba'),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(presses().map((k) => k.key), ['End', 'a']);
      expect(
        presses().last.text,
        'a',
        reason: 'the character key keeps its text',
      );
      expect(b.texts, isEmpty, reason: 'the pending key path delivered a');
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.end);
      await tester.pumpAndSettle();
    } finally {
      await unmount(tester);
    }
  });

  testWidgets('an IME composition started after End commits its text', (
    tester,
  ) async {
    await initSession();
    await mountTerminal(tester);
    try {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.end, character: echo);
      await tester.pump();
      // The IME starts composing right after the navigation key.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '\u200b\u00e1',
          composing: TextRange(start: 1, end: 2),
        ),
      );
      await tester.pump();
      expect(b.texts, isEmpty);
      // Committing the composition delivers the converted text exactly once.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(text: '\u200b\u554a'),
      );
      await tester.pump();
      expect(b.texts, ['\u554a']);
      expect(presses().map((k) => k.key), ['End']);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.end);
      await tester.pumpAndSettle();
    } finally {
      await unmount(tester);
    }
  });

  testWidgets('a printable key still carries its Windows character as text', (
    tester,
  ) async {
    await initSession();
    await mountTerminal(tester);
    try {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyA, character: 'A');
      await tester.pump(TerminalViewState.pendingFlushDelay);
      final press = presses().single;
      expect(press.key, 'a');
      expect(press.text, 'A');
      expect(press.shifted, 'A');
      expect(press.base, 'a');
      expect(b.texts, isEmpty);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyA);
      await tester.pumpAndSettle();
    } finally {
      await unmount(tester);
    }
  });
}
