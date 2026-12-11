import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/view.dart';

import 'support/fake_backend.dart';

class TouchBackend extends FakeBackend {
  final scrolls = <int>[];
  @override
  Future<void> scroll(int id, int lines) async {
    scrolls.add(lines);
  }
}

/// Clipboard writes through the platform channel while [action] runs.
Future<List<Map<String, Object?>>> captureClipboard(
  WidgetTester tester,
  Future<void> Function() action,
) async {
  final writes = <Map<String, Object?>>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      writes.add(Map<String, Object?>.from(call.arguments as Map));
    }
    return null;
  });
  try {
    await action();
    await tester.pumpAndSettle();
  } finally {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  }
  return writes;
}

void main() {
  late TouchBackend b;
  late TerminalController c;
  final view = GlobalKey<TerminalViewState>();

  Future<void> mount(WidgetTester tester, {bool mouse = false}) async {
    b = TouchBackend();
    c = TerminalController(b);
    await c.start();
    c.phase = 'Connected';
    c.generation = 1;
    c.applyFrame(fixture(line: 'hello-world', mouse: mouse));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: view, controller: c),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  }

  /// The Android shell is selected through the explicit test hook (the host
  /// is Linux; `defaultTargetPlatform` already reports android under test).
  Future<void> onAndroid(Future<void> Function() body) async {
    touchShellOverride = true;
    try {
      await body();
    } finally {
      touchShellOverride = null;
    }
  }

  Offset cellAt(int column, [int row = 0]) {
    final cell = view.currentState!.cellSize;
    return Offset(column * cell.width + 2, row * cell.height + cell.height / 2);
  }

  testWidgets(
    'Android: a one-finger drag scrolls history and never selects',
    (tester) => onAndroid(() async {
      await mount(tester);
      try {
        final cell = view.currentState!.cellSize;
        final gesture = await tester.startGesture(
          cellAt(2),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        // Pull down seven rows: history scrolls back one line per row.
        for (var i = 1; i <= 35; i++) {
          await gesture.moveBy(Offset(0, cell.height / 5));
          await tester.pump();
        }
        await gesture.up();
        await tester.pumpAndSettle();
        expect(b.scrolls, isNotEmpty);
        expect(b.scrolls.reduce((a, v) => a + v), greaterThanOrEqualTo(4));
        expect(b.scrolls.every((lines) => lines > 0), isTrue);
        expect(c.selectionStart, isNull);
        expect(c.selectedText(), isEmpty);
        expect(b.keys, isEmpty);
        expect(b.mouseActions, isEmpty);
        // Dragging up again scrolls forward towards the live prompt.
        final back = await tester.startGesture(
          cellAt(2),
          kind: PointerDeviceKind.touch,
        );
        for (var i = 1; i <= 35; i++) {
          await back.moveBy(Offset(0, -cell.height / 5));
          await tester.pump();
        }
        await back.up();
        await tester.pumpAndSettle();
        expect(b.scrolls.last, lessThan(0));
        expect(c.selectionStart, isNull);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: long press anchors free selection, drag extends both ways',
    (tester) => onAndroid(() async {
      await mount(tester);
      try {
        final gesture = await tester.startGesture(
          cellAt(1),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        expect(c.selectedText(), isEmpty);
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
        // Only the pressed cell is selected: no whole-word jump.
        expect(c.selectedText(), 'e');
        expect(
          find.byKey(const ValueKey('touch-selection-handle')),
          findsOneWidget,
        );
        // Android order: the toolbar waits for the finger to lift so the
        // selection can still be extended by dragging.
        expect(find.text('复制'), findsNothing);
        await gesture.moveTo(cellAt(8));
        await tester.pump();
        expect(c.selectedText(), 'ello-wor');
        // Dragging back past the anchor selects towards the line start.
        await gesture.moveTo(cellAt(0));
        await tester.pump();
        expect(c.selectedText(), 'he');
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('复制'), findsOneWidget);
        expect(find.text('粘贴'), findsOneWidget);
        final writes = await captureClipboard(
          tester,
          () => tester.tap(find.text('复制')),
        );
        expect(writes.single['text'], 'he');
        // The selection stays marked until a later tap leaves it.
        expect(
          find.byKey(const ValueKey('touch-selection-handle')),
          findsOneWidget,
        );
        // No key or mouse event left the terminal: selection is local.
        expect(b.keys, isEmpty);
        expect(b.mouseActions, isEmpty);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: a tap brings the dismissed keyboard back',
    (tester) => onAndroid(() async {
      await mount(tester);
      try {
        int shows() => tester.testTextInput.log
            .where((call) => call.method == 'TextInput.show')
            .length;
        // The first tap focuses the terminal and raises the keyboard.
        await tester.tapAt(cellAt(3), kind: PointerDeviceKind.touch);
        await tester.pumpAndSettle();
        expect(tester.testTextInput.isVisible, isTrue);
        final raised = shows();
        expect(raised, 1);
        // The user dismisses the IME with the system back key: Flutter keeps
        // the focus and the open text input connection, so requestFocus is a
        // no-op and only an explicit show brings it back.
        tester.testTextInput.hide();
        expect(tester.testTextInput.isVisible, isFalse);
        await tester.tapAt(cellAt(3), kind: PointerDeviceKind.touch);
        await tester.pumpAndSettle();
        expect(tester.testTextInput.isVisible, isTrue);
        expect(shows(), raised + 1);
        // A scroll and a long press never raise it either.
        final cell = view.currentState!.cellSize;
        tester.testTextInput.hide();
        final drag = await tester.startGesture(
          cellAt(2),
          kind: PointerDeviceKind.touch,
        );
        for (var i = 1; i <= 12; i++) {
          await drag.moveBy(Offset(0, cell.height / 2));
          await tester.pump();
        }
        await drag.up();
        await tester.pumpAndSettle();
        expect(tester.testTextInput.isVisible, isFalse);
        expect(shows(), raised + 1);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: tapping the terminal only closes the selection menu',
    (tester) => onAndroid(() async {
      await mount(tester);
      try {
        int shows() => tester.testTextInput.log
            .where((call) => call.method == 'TextInput.show')
            .length;
        await tester.tapAt(cellAt(3), kind: PointerDeviceKind.touch);
        await tester.pumpAndSettle();
        final raised = shows();
        final gesture = await tester.startGesture(
          cellAt(1),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('复制'), findsOneWidget);
        // The menu takes the focus (its route closes the input connection);
        // the keyboard must not come back when a tap merely dismisses it.
        await tester.tapAt(cellAt(10, 5), kind: PointerDeviceKind.touch);
        await tester.pumpAndSettle();
        expect(find.text('复制'), findsNothing);
        expect(shows(), raised, reason: 'no keyboard on menu dismissal');
        // That tap reached the modal barrier only: no caret move, no keys.
        expect(b.keys, isEmpty);
        expect(c.selectedText(), isNotEmpty);
        // The next tap is a real tap again: it clears the selection and raises
        // the keyboard.
        await tester.tapAt(cellAt(10, 5), kind: PointerDeviceKind.touch);
        await tester.pumpAndSettle();
        expect(shows(), raised + 1);
        expect(c.selectedText(), isEmpty);
        expect(
          find.byKey(const ValueKey('touch-selection-handle')),
          findsNothing,
        );
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: a plain tap neither selects nor scrolls',
    (tester) => onAndroid(() async {
      await mount(tester);
      try {
        await tester.tapAt(cellAt(3), kind: PointerDeviceKind.touch);
        await tester.pumpAndSettle();
        expect(c.selectedText(), isEmpty);
        expect(b.scrolls, isEmpty);
        expect(find.text('复制'), findsNothing);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: two-finger pinch zooms the font like Ctrl+wheel',
    (tester) => onAndroid(() async {
      await mount(tester);
      try {
        final y = view.currentState!.cellSize.height * 3;
        final first = await tester.startGesture(
          Offset(100, y),
          kind: PointerDeviceKind.touch,
        );
        final second = await tester.startGesture(
          Offset(140, y),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        // Spread from 40px to 120px: scale 3 -> six 20% steps.
        await first.moveTo(Offset(60, y));
        await second.moveTo(Offset(180, y));
        await tester.pump();
        expect(c.fontZoom, 6);
        await first.up();
        await second.up();
        await tester.pumpAndSettle();
        // Pinching back in returns to the base size from the new reference.
        final a = await tester.startGesture(
          Offset(60, y),
          kind: PointerDeviceKind.touch,
        );
        final b2 = await tester.startGesture(
          Offset(180, y),
          kind: PointerDeviceKind.touch,
        );
        await a.moveTo(Offset(100, y));
        await b2.moveTo(Offset(140, y));
        await tester.pump();
        expect(c.fontZoom, 0);
        await a.up();
        await b2.up();
        expect(c.selectionStart, isNull);
        expect(b.scrolls, isEmpty);
        expect(b.keys, isEmpty);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: mouse-reporting programs keep their pointer routing',
    (tester) => onAndroid(() async {
      await mount(tester, mouse: true);
      try {
        final gesture = await tester.startGesture(
          Offset(20, 6),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        await gesture.moveTo(Offset(48, 6));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(b.mouseActions, [0, 2, 1]);
        expect(b.scrolls, isEmpty);
        // No long-press menu in a TUI: the press was forwarded, not held.
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
        expect(find.text('复制'), findsNothing);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'desktop: a touch drag stays a plain selection and never scrolls',
    (tester) async {
      expect(touchShellOverride, isNull);
      await mount(tester);
      try {
        final gesture = await tester.startGesture(
          cellAt(1),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        await gesture.moveTo(cellAt(5));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(c.selectedText(), isNotEmpty);
        expect(b.scrolls, isEmpty);
        expect(find.text('复制'), findsNothing);
      } finally {
        await unmount(tester);
      }
    },
  );
}
