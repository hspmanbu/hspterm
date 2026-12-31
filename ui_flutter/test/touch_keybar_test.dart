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

  testWidgets(
    'the strip is compact: 29dp rows with 11dp labels, closer together than at 33dp, every key tappable',
    (tester) async {
      await mount(tester);
      try {
        // Portrait: two rows of 29dp (down from 33dp) under a 1dp divider:
        // 59dp instead of 67dp; the labels shrank with the rows.
        expect(touchKeybarHeight, 29);
        expect(touchKeybarHeight, lessThan(33));
        expect(touchKeybarFontSize, 11);
        expect(touchKeybarFontSize, lessThan(12));
        for (final row in const ['touch-keybar-row-1', 'touch-keybar-row-2']) {
          expect(
            tester.getSize(find.byKey(ValueKey(row))).height,
            touchKeybarHeight,
          );
        }
        final strip = tester.getSize(
          find.byKey(const ValueKey('touch-keybar')),
        );
        expect(strip.height, touchKeybarHeight * 2 + 1);
        expect(strip.height, lessThan(67), reason: 'was 33 × 2 + 1');
        // The rows stack without a gap; the labels of the two rows sit
        // closer than they did at 33dp rows with 12dp labels.
        final upper = tester.getRect(
          find.byKey(const ValueKey('touch-key-esc')),
        );
        final lower = tester.getRect(
          find.byKey(const ValueKey('touch-key-left')),
        );
        expect(upper.bottom, lower.top);
        Rect label(String id) => tester.getRect(
          find.descendant(
            of: find.byKey(ValueKey('touch-key-$id')),
            matching: find.byType(Text),
          ),
        );
        expect(
          label('left').top - label('esc').bottom,
          lessThan(33 - 12),
          reason: 'less space between the two rows\' labels',
        );
        // Every key keeps a target at least 28dp tall and 32dp wide, on
        // screen and tappable; its label reads at 11dp.
        for (final key in [...touchKeyRow1, ...touchKeyRow2]) {
          final finder = find.byKey(ValueKey('touch-key-${key.id}'));
          expect(finder.hitTestable(), findsOneWidget, reason: key.id);
          final size = tester.getSize(finder);
          expect(size.height, touchKeybarHeight, reason: key.id);
          expect(size.height, greaterThanOrEqualTo(28), reason: key.id);
          expect(size.width, greaterThanOrEqualTo(32), reason: key.id);
          final style = tester
              .widget<Text>(
                find.descendant(of: finder, matching: find.byType(Text)),
              )
              .style!;
          expect(style.fontSize, touchKeybarFontSize, reason: key.id);
        }
        // A tap on the shrunken keys still reaches the terminal.
        await tester.tap(find.byKey(const ValueKey('touch-key-esc')));
        await tester.pump();
        expect(b.keys.last.key, 'Escape');
        await tester.tap(find.byKey(const ValueKey('touch-key-pgdn')));
        await tester.pump();
        expect(b.keys.last.key, 'PageDown');
        await tester.tap(find.byKey(const ValueKey('touch-key-tilde')));
        await tester.pump();
        expect(b.keys.last.text, '~');
      } finally {
        await unmount(tester);
      }
    },
  );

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
      'quick',
    ]);
    // Del left the strip for 快 and lives on in the quick-command sheet's
    // 更多按键 row, with the strip's own definition.
    expect(
      [...touchKeyRow1, ...touchKeyRow2].where((k) => k.id == 'del'),
      isEmpty,
    );
    expect(touchMoreKeys.map((k) => k.id), ['del', 'pipe', 'tilde']);
    expect(touchMoreKeys.first.key, 'Delete');
    expect(touchMoreKeys.first.text, isNull);
  });

  testWidgets(
    'both rows align: same key count, every key as wide as the rest',
    (tester) async {
      await mount(tester);
      try {
        expect(touchKeyRow1, hasLength(touchKeyRow2.length));
        final widths = <double>{
          for (final key in [...touchKeyRow1, ...touchKeyRow2])
            tester.getSize(find.byKey(ValueKey('touch-key-${key.id}'))).width,
        };
        expect(widths, hasLength(1), reason: 'one width for every key');
        // Each key sits exactly under the key of the other row.
        for (final key in touchKeyRow1) {
          final upper = tester.getRect(
            find.byKey(ValueKey('touch-key-${key.id}')),
          );
          final lower = tester.getRect(
            find.byKey(
              ValueKey(
                'touch-key-${touchKeyRow2[touchKeyRow1.indexOf(key)].id}',
              ),
            ),
          );
          expect(upper.left, lower.left, reason: key.id);
          expect(upper.width, lower.width, reason: key.id);
          expect(upper.bottom, lower.top, reason: '${key.id}: rows stack');
        }
        // Row 2 carries the repeat-capable navigation keys (Delete left the
        // strip for 快; the sheet's 更多按键 row sends it as a plain tap).
        expect(touchKeyRow2.where((k) => k.repeat).map((k) => k.id), [
          'left',
          'down',
          'up',
          'right',
        ]);
        expect(touchKeyRow1.any((k) => k.repeat), isFalse);
      } finally {
        await unmount(tester);
      }
    },
  );

  testWidgets('a key fires the moment it is pressed', (tester) async {
    await mount(tester);
    try {
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('touch-key-esc'))),
      );
      await tester.pump();
      expect(b.keys.single.key, 'Escape', reason: 'before any repeat delay');
      expect(b.keys.single.kind, 0);
      await gesture.up();
      await tester.pump();
      expect(b.keys, hasLength(1), reason: 'release sends nothing');
    } finally {
      await unmount(tester);
    }
  });

  testWidgets('arrow keys repeat while held, faster over time', (tester) async {
    await mount(tester);
    try {
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('touch-key-right'))),
      );
      await tester.pump();
      expect(b.keys.map((k) => k.key), ['ArrowRight']);
      // Nothing before the repeat delay...
      await tester.pump(touchKeyRepeatDelay - const Duration(milliseconds: 20));
      expect(b.keys, hasLength(1));
      // ...then the first repeat, carrying the repeat kind.
      await tester.pump(const Duration(milliseconds: 40));
      expect(b.keys, hasLength(2));
      expect(b.keys.last.key, 'ArrowRight');
      expect(b.keys.last.modifiers, 0);
      expect(b.keys.last.kind, 1);
      expect(b.keys.last.text, isNull);
      // The interval shrinks with the time spent repeating: the second
      // window of the same length fires more keys than the first.
      int count() => b.keys.length;
      final before = count();
      await tester.pump(const Duration(milliseconds: 600));
      final early = count() - before;
      await tester.pump(const Duration(seconds: 2));
      final beforeLate = count();
      await tester.pump(const Duration(milliseconds: 600));
      final late = count() - beforeLate;
      expect(early, greaterThan(0));
      expect(late, greaterThan(early));
      expect(touchKeyRepeatInterval(Duration.zero), touchKeyRepeatStart);
      expect(
        touchKeyRepeatInterval(const Duration(seconds: 2)),
        touchKeyRepeatFloor,
      );
      expect(
        touchKeyRepeatInterval(const Duration(seconds: 9)),
        touchKeyRepeatFloor,
      );
      expect(
        touchKeyRepeatInterval(const Duration(seconds: 1)),
        lessThan(touchKeyRepeatStart),
      );
      // Release stops it for good.
      await gesture.up();
      await tester.pump();
      final held = count();
      await tester.pump(const Duration(seconds: 3));
      expect(count(), held);
      expect(b.keys.every((k) => k.key == 'ArrowRight'), isTrue);
      expect(b.keys.where((k) => k.kind == 0), hasLength(1));
      expect(b.keys.skip(1).every((k) => k.kind == 1), isTrue);
      expect(b.texts, isEmpty);
      expect(b.mouseActions, isEmpty);
      // ArrowLeft repeats the same way; a sticky modifier armed first is
      // consumed by the press and carried by no repeat.
      b.keys.clear();
      await tester.tap(find.byKey(const ValueKey('touch-key-ctrl')));
      await tester.pump();
      final left = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('touch-key-left'))),
      );
      await tester.pump();
      await tester.pump(
        touchKeyRepeatDelay + const Duration(milliseconds: 200),
      );
      await left.up();
      await tester.pump();
      expect(b.keys.first.key, 'ArrowLeft');
      expect(b.keys.first.modifiers, touchCtrlModifier);
      expect(b.keys.first.kind, 0);
      expect(b.keys.length, greaterThan(2));
      expect(
        b.keys
            .skip(1)
            .every(
              (k) => k.key == 'ArrowLeft' && k.kind == 1 && k.modifiers == 0,
            ),
        isTrue,
      );
      expect(c.touchModifiers.value, 0);
    } finally {
      await unmount(tester);
    }
  });

  testWidgets(
    'sliding off a held key stops the repeat; coming back does not resume it',
    (tester) async {
      await mount(tester);
      try {
        final key = find.byKey(const ValueKey('touch-key-left'));
        final gesture = await tester.startGesture(tester.getCenter(key));
        await tester.pump();
        expect(b.keys.map((k) => k.key), ['ArrowLeft']);
        // The finger drifts off the key before the repeat delay.
        await gesture.moveTo(tester.getCenter(key) + const Offset(400, 0));
        await tester.pump();
        await tester.pump(touchKeyRepeatDelay + const Duration(seconds: 2));
        expect(b.keys, hasLength(1), reason: 'no repeat once off the key');
        // Back over the key and released: still nothing more.
        await gesture.moveTo(tester.getCenter(key));
        await tester.pump(const Duration(seconds: 1));
        await gesture.up();
        await tester.pump(const Duration(seconds: 1));
        expect(b.keys, hasLength(1));
        // Moving inside the key does not interrupt the repeat.
        b.keys.clear();
        final again = await tester.startGesture(tester.getCenter(key));
        await tester.pump();
        await again.moveTo(tester.getCenter(key) + const Offset(2, 1));
        await tester.pump(
          touchKeyRepeatDelay + const Duration(milliseconds: 300),
        );
        expect(b.keys.length, greaterThan(2));
        // A cancelled pointer (route change, app pause) stops it as well.
        await again.cancel();
        await tester.pump();
        final held = b.keys.length;
        await tester.pump(const Duration(seconds: 2));
        expect(b.keys.length, held);
      } finally {
        await unmount(tester);
      }
    },
  );

  testWidgets('keys without repeat fire once however long they are held', (
    tester,
  ) async {
    await mount(tester);
    try {
      for (final id in ['esc', 'tab', 'pgup', 'home', 'slash']) {
        b.keys.clear();
        final key = find.byKey(ValueKey('touch-key-$id'));
        final gesture = await tester.startGesture(tester.getCenter(key));
        await tester.pump();
        await tester.pump(const Duration(seconds: 3));
        expect(b.keys, hasLength(1), reason: id);
        await gesture.up();
        await tester.pump();
        expect(b.keys, hasLength(1), reason: '$id: release sends nothing');
      }
      // Sticky modifiers toggle once on press, never repeat.
      b.keys.clear();
      final shift = find.byKey(const ValueKey('touch-key-shift'));
      final gesture = await tester.startGesture(tester.getCenter(shift));
      await tester.pump();
      expect(c.touchModifiers.value, touchShiftModifier);
      await tester.pump(const Duration(seconds: 2));
      expect(c.touchModifiers.value, touchShiftModifier);
      expect(b.keys, isEmpty);
      await gesture.up();
      await tester.pump();
      expect(c.touchModifiers.value, touchShiftModifier);
    } finally {
      await unmount(tester);
    }
  });

  testWidgets('a second finger on a held key changes nothing', (tester) async {
    await mount(tester);
    try {
      final center = tester.getCenter(
        find.byKey(const ValueKey('touch-key-up')),
      );
      final first = await tester.startGesture(center);
      await tester.pump();
      final second = await tester.startGesture(center + const Offset(2, 0));
      await tester.pump();
      expect(b.keys.map((k) => k.key), ['ArrowUp']);
      await second.up();
      await tester.pump(
        touchKeyRepeatDelay + const Duration(milliseconds: 200),
      );
      expect(
        b.keys.length,
        greaterThan(2),
        reason: 'the first finger still holds',
      );
      await first.up();
      await tester.pump();
    } finally {
      await unmount(tester);
    }
  });

  testWidgets(
    'landscape: one scrollable row with every key — the frequent ones in reach, the rest one swipe away',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(600, 400);
      addTearDown(tester.view.reset);
      b = FakeBackend();
      c = TerminalController(b);
      await c.start();
      c.phase = 'Connected';
      c.generation = 1;
      c.applyFrame(fixture(line: 'input', cursorRow: 1));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomLeft,
              child: TouchKeybar(
                controller: c,
                singleLine: true,
                onKey: (input) => c.key(input),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      try {
        // One line, as tall as one portrait row.
        expect(
          find.byKey(const ValueKey('touch-keybar-row-single')),
          findsOneWidget,
        );
        expect(find.byKey(const ValueKey('touch-keybar-row-1')), findsNothing);
        expect(find.byKey(const ValueKey('touch-keybar-row-2')), findsNothing);
        expect(
          tester.getSize(find.byKey(const ValueKey('touch-keybar'))).height,
          touchKeybarHeight + 1,
        );
        // Landscape's single row shrank with the portrait rows: 30dp
        // with its divider, down from 34dp.
        expect(
          tester.getSize(find.byKey(const ValueKey('touch-keybar'))).height,
          lessThan(34),
        );
        expect(
          tester.getSize(find.byKey(const ValueKey('touch-key-esc'))).height,
          touchKeybarHeight,
        );
        expect(
          find.byKey(const ValueKey('touch-key-esc')).hitTestable(),
          findsOneWidget,
        );
        // All 18 keys, terminal order: Esc / Tab / modifiers, arrows, rest.
        expect(touchKeyLandscapeRow.map((k) => k.id).take(9), [
          'esc',
          'tab',
          'shift',
          'ctrl',
          'alt',
          'left',
          'down',
          'up',
          'right',
        ]);
        expect(touchKeyLandscapeRow, hasLength(18));
        expect(
          {for (final key in touchKeyLandscapeRow) key.id},
          {...touchKeyRow1.map((k) => k.id), ...touchKeyRow2.map((k) => k.id)},
        );
        for (final key in touchKeyLandscapeRow) {
          expect(find.byKey(ValueKey('touch-key-${key.id}')), findsOneWidget);
        }
        // The row scrolls: the arrows are in reach, PgUp and the rest sit
        // past the right edge.
        expect(
          tester.getRect(find.byKey(const ValueKey('touch-key-right'))).right,
          lessThanOrEqualTo(600),
        );
        expect(
          tester.getRect(find.byKey(const ValueKey('touch-key-home'))).left,
          greaterThanOrEqualTo(600),
        );
        final position = tester
            .state<ScrollableState>(
              find.descendant(
                of: find.byKey(const ValueKey('touch-keybar-scroll')),
                matching: find.byType(Scrollable),
              ),
            )
            .position;
        expect(position.maxScrollExtent, greaterThan(0));
        await tester.tap(find.byKey(const ValueKey('touch-key-left')));
        await tester.pump();
        expect(b.keys.last.key, 'ArrowLeft');
        // One swipe: the low-frequency keys arrive and work.
        await tester.drag(
          find.byKey(const ValueKey('touch-keybar-scroll')),
          const Offset(-600, 0),
        );
        await tester.pumpAndSettle();
        expect(position.pixels, greaterThan(0));
        await tester.tap(find.byKey(const ValueKey('touch-key-tilde')));
        await tester.pump();
        expect(b.keys.last.text, '~');
      } finally {
        await unmount(tester);
      }
    },
  );

  /// The strip over a terminal with the 快 key wired to a sheet opener.
  Future<void> mountWithSheet(
    WidgetTester tester,
    VoidCallback onQuick, {
    bool landscape = false,
  }) async {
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
                singleLine: landscape,
                onKey: (input) => view.currentState!.sendKey(input),
                onQuickCommands: onQuick,
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets(
    '快 opens the quick-command sheet on release and sends nothing; Del is gone from the strip',
    (tester) async {
      var opened = 0;
      await mountWithSheet(tester, () => opened++);
      try {
        final quick = find.byKey(const ValueKey('touch-key-quick'));
        expect(quick, findsOneWidget);
        expect(find.text('快'), findsOneWidget);
        expect(find.byKey(const ValueKey('touch-key-del')), findsNothing);
        expect(find.text('Del'), findsNothing);
        // 快 sits where Del used to: the last key of the second row, under
        // the tilde, as wide as every other key.
        expect(
          tester.getRect(quick).left,
          tester.getRect(find.byKey(const ValueKey('touch-key-tilde'))).left,
        );
        expect(quick.hitTestable(), findsOneWidget);
        expect(tester.getSize(quick).height, touchKeybarHeight);
        // A panel opener acts on release: the press holds, nothing opens.
        final gesture = await tester.startGesture(tester.getCenter(quick));
        await tester.pump();
        expect(opened, 0, reason: 'nothing while the finger is down');
        await gesture.up();
        await tester.pump();
        expect(opened, 1);
        // A tap is the same thing; no key or text ever reaches the terminal.
        await tester.tap(quick);
        await tester.pump();
        expect(opened, 2);
        expect(b.keys, isEmpty);
        expect(b.texts, isEmpty);
        // Holding 快 repeats nothing.
        final held = await tester.startGesture(tester.getCenter(quick));
        await tester.pump(const Duration(seconds: 1));
        expect(opened, 2);
        await held.up();
        await tester.pump();
        expect(opened, 3);
        // A cancelled press (route change, app pause) opens nothing, and
        // sliding off before lifting neither.
        final cancelled = await tester.startGesture(tester.getCenter(quick));
        await tester.pump();
        await cancelled.cancel();
        await tester.pump();
        expect(opened, 3);
        final slid = await tester.startGesture(tester.getCenter(quick));
        await tester.pump();
        await slid.moveTo(tester.getCenter(quick) + const Offset(0, -80));
        await tester.pump();
        await slid.up();
        await tester.pump();
        expect(opened, 3);
        // The other keys are untouched: Esc still sends at once.
        await tester.tap(find.byKey(const ValueKey('touch-key-esc')));
        await tester.pump();
        expect(b.keys.single.key, 'Escape');
        expect(opened, 3);
      } finally {
        await unmount(tester);
      }
    },
  );

  testWidgets('without a sheet behind it 快 stays put, dimmed and inert', (
    tester,
  ) async {
    await mount(tester);
    try {
      final quick = find.byKey(const ValueKey('touch-key-quick'));
      expect(quick, findsOneWidget);
      final label = tester.widget<Text>(
        find.descendant(of: quick, matching: find.byType(Text)),
      );
      expect(label.style!.color, Theme.of(tester.element(quick)).hintColor);
      await tester.tap(quick);
      await tester.pump();
      expect(b.keys, isEmpty);
      expect(b.texts, isEmpty);
      expect(c.touchModifiers.value, 0);
    } finally {
      await unmount(tester);
    }
  });

  test('takeTouchKey carries the sticky modifiers and consumes them', () async {
    b = FakeBackend();
    c = TerminalController(b);
    await c.start();
    c.touchModifierBits = touchCtrlModifier;
    final input = takeTouchKey(c, touchMoreKeys.first);
    expect(input.key, 'Delete');
    expect(input.text, isNull);
    expect(input.modifiers, touchCtrlModifier);
    expect(input.kind, 0);
    expect(c.touchModifiers.value, 0, reason: 'consumed by the press');
    final tilde = takeTouchKey(c, touchMoreKeys[2]);
    expect(tilde.key, '~');
    expect(tilde.text, '~');
    expect(tilde.modifiers, 0);
    c.dispose();
  });

  testWidgets(
    'landscape: 快 sits in the first screen of the row, right after the arrows',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(600, 400);
      addTearDown(tester.view.reset);
      var opened = 0;
      await mountWithSheet(tester, () => opened++, landscape: true);
      try {
        final quick = find.byKey(const ValueKey('touch-key-quick'));
        final rect = tester.getRect(quick);
        // The tenth key of the row: on screen without a swipe at the narrowest
        // landscape width, where Del used to be.
        expect(touchKeyLandscapeRow[9].id, 'quick');
        expect(touchKeyLandscapeRow.map((k) => k.id), isNot(contains('del')));
        expect(rect.left, 9 * touchKeyLandscapeKeyWidth);
        expect(rect.right, lessThanOrEqualTo(600));
        expect(quick.hitTestable(), findsOneWidget);
        // The next key straddles the edge: cut off at the narrowest
        // landscape width, whole at a wider one.
        final next = tester.getRect(
          find.byKey(const ValueKey('touch-key-pgup')),
        );
        expect(next.left, rect.right);
        expect(next.right, greaterThan(600));
        await tester.tap(quick);
        await tester.pump();
        expect(opened, 1);
        expect(b.keys, isEmpty);
        // The strip stayed one line tall.
        expect(
          tester.getSize(find.byKey(const ValueKey('touch-keybar'))).height,
          touchKeybarHeight + 1,
        );
      } finally {
        await unmount(tester);
      }
    },
  );
}
