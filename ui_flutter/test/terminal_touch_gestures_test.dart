import 'dart:math' show Point;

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

/// The platform clipboard holds [text] while [action] runs.
Future<void> withClipboard(
  WidgetTester tester,
  String text,
  Future<void> Function() action,
) async {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async => call.method == 'Clipboard.getData' ? {'text': text} : null,
  );
  try {
    await action();
  } finally {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  }
}

const _touch = PointerDeviceKind.touch, _mouse = PointerDeviceKind.mouse;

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

  Finder handle(String end) =>
      find.byKey(ValueKey('touch-selection-handle-$end'));

  int keyboardShows(WidgetTester tester) => tester.testTextInput.log
      .where((call) => call.method == 'TextInput.show')
      .length;

  /// Finger down at the first point, held past the long-press timeout, moved
  /// through the remaining points, lifted. The menu opens on the lift.
  Future<void> select(WidgetTester tester, List<Offset> through) async {
    final gesture = await tester.startGesture(through.first, kind: _touch);
    await tester.pump();
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
    for (final at in through.skip(1)) {
      await gesture.moveTo(at);
      await tester.pump();
    }
    await gesture.up();
    await tester.pumpAndSettle();
  }

  /// A tap far from the menu, on its modal barrier: it only closes the menu.
  Future<void> dismissMenu(WidgetTester tester) async {
    await tester.tapAt(const Offset(760, 560), kind: _touch);
    await tester.pumpAndSettle();
    expect(find.text('搜索终端历史'), findsNothing);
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
        final gesture = await tester.startGesture(cellAt(1), kind: _touch);
        await tester.pump();
        expect(c.selectedText(), isEmpty);
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
        // Only the pressed cell is selected: no whole-word jump. It carries
        // the start handle alone; the end handle comes once it spans more.
        expect(c.selectedText(), 'e');
        expect(handle('start'), findsOneWidget);
        expect(handle('end'), findsNothing);
        // Android order: the toolbar waits for the finger to lift so the
        // selection can still be extended by dragging.
        expect(find.text('复制'), findsNothing);
        await gesture.moveTo(cellAt(8));
        await tester.pump();
        expect(c.selectedText(), 'ello-wor');
        expect(handle('end'), findsOneWidget);
        // Dragging back past the anchor selects towards the line start.
        await gesture.moveTo(cellAt(0));
        await tester.pump();
        expect(c.selectedText(), 'he');
        await gesture.up();
        await tester.pumpAndSettle();
        // The selection menu leads with 复制. 粘贴 belongs to the blank-area
        // long press alone, so the two entries never share a menu.
        expect(find.text('复制'), findsOneWidget);
        expect(find.text('粘贴'), findsNothing);
        expect(find.text('全选当前屏幕'), findsOneWidget);
        final writes = await captureClipboard(
          tester,
          () => tester.tap(find.text('复制')),
        );
        expect(writes.single['text'], 'he');
        // The selection stays marked, both handles included, until a later
        // tap leaves it.
        expect(handle('start'), findsOneWidget);
        expect(handle('end'), findsOneWidget);
        // No key or mouse event left the terminal: selection is local.
        expect(b.keys, isEmpty);
        expect(b.mouseActions, isEmpty);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: a bare long press is the paste menu and selects nothing',
    (tester) => onAndroid(() async {
      await mount(tester);
      try {
        int shows() => keyboardShows(tester);
        final gesture = await tester.startGesture(cellAt(1), kind: _touch);
        await tester.pump();
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
        // While the finger is down the pressed cell is marked, ready to be
        // dragged into a selection.
        expect(c.selectedText(), 'e');
        expect(handle('start'), findsOneWidget);
        await gesture.up();
        await tester.pumpAndSettle();
        // Lifting without a drag is a blank-area long press: no selection
        // and no handle stay behind, and 粘贴 leads the menu.
        expect(c.selectedText(), isEmpty);
        expect(handle('start'), findsNothing);
        expect(find.text('粘贴'), findsOneWidget);
        expect(find.text('复制'), findsNothing);
        expect(find.text('全选当前屏幕'), findsOneWidget);
        expect(find.text('搜索终端历史'), findsOneWidget);
        expect(shows(), 0, reason: 'a long press never raises the keyboard');
        // 粘贴 takes the ordinary paste path against the clipboard.
        await withClipboard(tester, 'pasted text', () async {
          await tester.tap(find.text('粘贴'));
        });
        await tester.pumpAndSettle();
        expect(b.pastes, [('pasted text', false)]);
        expect(find.text('粘贴'), findsNothing);
        expect(b.keys, isEmpty);
        expect(b.mouseActions, isEmpty);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: 全选 turns the visible screen into a selection for the copy menu',
    (tester) => onAndroid(() async {
      await mount(tester);
      try {
        final gesture = await tester.startGesture(cellAt(1), kind: _touch);
        await tester.pump();
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('粘贴'), findsOneWidget);
        await tester.tap(find.text('全选当前屏幕'));
        await tester.pumpAndSettle();
        expect(c.selectionStart, const Point(0, 0));
        expect(c.selectionEnd, const Point(10, 1));
        expect(c.selectedText(), 'hello-world\n');
        // The menu returns for the selection it produced.
        expect(find.text('复制'), findsOneWidget);
        expect(find.text('粘贴'), findsNothing);
        expect(handle('start'), findsOneWidget);
        expect(handle('end'), findsOneWidget);
        final writes = await captureClipboard(
          tester,
          () => tester.tap(find.text('复制')),
        );
        expect(writes.single['text'], 'hello-world\n');
        expect(b.keys, isEmpty);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: the handles drag to adjust a finished selection',
    (tester) => onAndroid(() async {
      await mount(tester);
      try {
        int shows() => keyboardShows(tester);
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        final raised = shows();
        await select(tester, [cellAt(1), cellAt(6)]);
        expect(c.selectedText(), 'ello-w');
        expect(find.text('复制'), findsOneWidget);
        // Closing the menu keeps the selection and both of its handles.
        await dismissMenu(tester);
        expect(c.selectedText(), 'ello-w');
        expect(handle('start'), findsOneWidget);
        expect(handle('end'), findsOneWidget);
        final cell = view.currentState!.cellSize;
        // The end handle drags its end three cells to the right.
        final drag = await tester.startGesture(
          tester.getCenter(handle('end')),
          kind: _touch,
        );
        await tester.pump();
        await drag.moveBy(Offset(3 * cell.width, 0));
        await tester.pump();
        expect(c.selectionEnd, const Point(9, 0));
        expect(c.selectedText(), 'ello-worl');
        expect(find.text('复制'), findsNothing, reason: 'no menu mid-drag');
        await drag.up();
        await tester.pumpAndSettle();
        expect(c.selectionEnd, const Point(9, 0));
        expect(c.selectedText(), 'ello-worl');
        // The adjusted selection gets its menu again; no key or scroll ran.
        expect(find.text('复制'), findsOneWidget);
        expect(shows(), raised, reason: 'a handle drag is no tap');
        expect(b.scrolls, isEmpty);
        final writes = await captureClipboard(
          tester,
          () => tester.tap(find.text('复制')),
        );
        expect(writes.single['text'], 'ello-worl');
        // 复制 closed the menu; the selection and its handles remain for the
        // start handle, which moves the other end the same way: two cells
        // right, the end stays at column 9.
        expect(handle('start'), findsOneWidget);
        final back = await tester.startGesture(
          tester.getCenter(handle('start')),
          kind: _touch,
        );
        await tester.pump();
        await back.moveBy(Offset(2 * cell.width, 0));
        await tester.pump();
        expect(c.selectionStart, const Point(3, 0));
        expect(c.selectionEnd, const Point(9, 0));
        expect(c.selectedText(), 'lo-worl');
        await back.up();
        await tester.pumpAndSettle();
        expect(c.selectedText(), 'lo-worl');
        expect(find.text('复制'), findsOneWidget);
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
        int shows() => keyboardShows(tester);
        // The first tap focuses the terminal and raises the keyboard.
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        expect(tester.testTextInput.isVisible, isTrue);
        final raised = shows();
        expect(raised, 1);
        // The user dismisses the IME with the system back key: Flutter keeps
        // the focus and the open text input connection, so requestFocus is a
        // no-op and only an explicit show brings it back.
        tester.testTextInput.hide();
        expect(tester.testTextInput.isVisible, isFalse);
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        expect(tester.testTextInput.isVisible, isTrue);
        expect(shows(), raised + 1);
        // A scroll and a long press never raise it either.
        final cell = view.currentState!.cellSize;
        tester.testTextInput.hide();
        final drag = await tester.startGesture(cellAt(2), kind: _touch);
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
        int shows() => keyboardShows(tester);
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        final raised = shows();
        final gesture = await tester.startGesture(cellAt(1), kind: _touch);
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
        await gesture.moveTo(cellAt(4));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('复制'), findsOneWidget);
        expect(c.selectedText(), 'ello');
        // The menu takes the focus (its route closes the input connection);
        // the keyboard must not come back when a tap merely dismisses it.
        // The tap lands far from the menu, on its modal barrier.
        const outside = Offset(760, 560);
        await tester.tapAt(outside, kind: _touch);
        await tester.pumpAndSettle();
        expect(find.text('复制'), findsNothing);
        expect(find.text('搜索终端历史'), findsNothing);
        expect(shows(), raised, reason: 'no keyboard on menu dismissal');
        // That tap reached the modal barrier only: no caret move, no keys.
        expect(b.keys, isEmpty);
        expect(c.selectedText(), 'ello');
        // The next tap is a real tap again: it clears the selection and raises
        // the keyboard.
        await tester.tapAt(outside, kind: _touch);
        await tester.pumpAndSettle();
        expect(shows(), raised + 1);
        expect(c.selectedText(), isEmpty);
        expect(handle('start'), findsNothing);
        expect(handle('end'), findsNothing);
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
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        expect(c.selectedText(), isEmpty);
        expect(b.scrolls, isEmpty);
        expect(find.text('复制'), findsNothing);
        expect(find.text('粘贴'), findsNothing);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: a bare long press on a wide glyph is still the paste menu',
    (tester) => onAndroid(() async {
      // No line: the fixture starts with the wide glyph 中 followed by éabc.
      b = TouchBackend();
      c = TerminalController(b);
      await c.start();
      c.phase = 'Connected';
      c.generation = 1;
      c.applyFrame(fixture());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TerminalView(key: view, controller: c),
          ),
        ),
      );
      await tester.pumpAndSettle();
      try {
        final gesture = await tester.startGesture(cellAt(0), kind: _touch);
        await tester.pump();
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
        // The base selection covers both cells of the glyph.
        expect(c.selectedText(), '中');
        await gesture.up();
        await tester.pumpAndSettle();
        expect(c.selectedText(), isEmpty);
        expect(handle('start'), findsNothing);
        expect(find.text('粘贴'), findsOneWidget);
        expect(find.text('复制'), findsNothing);
        await dismissMenu(tester);
        // Dragging on from the glyph selects the following cells.
        await select(tester, [cellAt(0), cellAt(2)]);
        // The fixture's é is an e with a combining acute in one cell.
        final expected = '中${c.rows[0][2].text}';
        expect(c.selectedText(), expected);
        expect(find.text('复制'), findsOneWidget);
        expect(find.text('粘贴'), findsNothing);
        final writes = await captureClipboard(
          tester,
          () => tester.tap(find.text('复制')),
        );
        expect(writes.single['text'], expected);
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
        final first = await tester.startGesture(Offset(100, y), kind: _touch);
        final second = await tester.startGesture(Offset(140, y), kind: _touch);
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
        final a = await tester.startGesture(Offset(60, y), kind: _touch);
        final b2 = await tester.startGesture(Offset(180, y), kind: _touch);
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
    'Android: mouse-reporting programs get the local gestures, nothing is forwarded',
    (tester) => onAndroid(() async {
      await mount(tester, mouse: true);
      try {
        // A finger drag scrolls the local history; no wheel button leaves.
        final cell = view.currentState!.cellSize;
        final drag = await tester.startGesture(cellAt(2), kind: _touch);
        await tester.pump();
        for (var i = 1; i <= 20; i++) {
          await drag.moveBy(Offset(0, cell.height / 2));
          await tester.pump();
        }
        await drag.up();
        await tester.pumpAndSettle();
        expect(b.scrolls, isNotEmpty);
        expect(b.mouseActions, isEmpty);
        expect(c.selectionStart, isNull);
        // A long press selects locally and opens the menu, TUI or not.
        await select(tester, [cellAt(1), cellAt(5)]);
        expect(c.selectedText(), 'ello-');
        expect(find.text('复制'), findsOneWidget);
        expect(handle('start'), findsOneWidget);
        expect(handle('end'), findsOneWidget);
        final writes = await captureClipboard(
          tester,
          () => tester.tap(find.text('复制')),
        );
        expect(writes.single['text'], 'ello-');
        // A bare long press pastes there too.
        final bare = await tester.startGesture(cellAt(8), kind: _touch);
        await tester.pump();
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
        await bare.up();
        await tester.pumpAndSettle();
        expect(find.text('粘贴'), findsOneWidget);
        expect(b.mouseActions, isEmpty);
        expect(b.keys, isEmpty);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: tmux, a mouse and hardware shortcuts never copy, paste or forward',
    (tester) => onAndroid(() async {
      await mount(tester, mouse: true);
      try {
        c.tmuxReadonly = true;
        // Tap, drag and long press in the tmux viewer: all local.
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        final cell = view.currentState!.cellSize;
        final drag = await tester.startGesture(cellAt(2), kind: _touch);
        await tester.pump();
        for (var i = 1; i <= 20; i++) {
          await drag.moveBy(Offset(0, cell.height / 2));
          await tester.pump();
        }
        await drag.up();
        await tester.pumpAndSettle();
        expect(b.scrolls, isNotEmpty);
        await select(tester, [cellAt(1), cellAt(4)]);
        expect(c.selectedText(), 'ello');
        expect(find.text('复制'), findsOneWidget);
        expect(b.mouseActions, isEmpty);
        await dismissMenu(tester);
        // A mouse drag selects locally and ends in the same menu.
        final mouseDrag = await tester.startGesture(cellAt(1), kind: _mouse);
        await tester.pump();
        await mouseDrag.moveTo(cellAt(5));
        await tester.pump();
        await mouseDrag.up();
        await tester.pumpAndSettle();
        expect(c.selectedText(), 'ello-');
        expect(find.text('复制'), findsOneWidget);
        expect(handle('start'), findsOneWidget);
        expect(b.mouseActions, isEmpty);
        await dismissMenu(tester);
        expect(c.selectedText(), 'ello-');
        // Ctrl+Shift+C, Ctrl+C, Ctrl+Shift+V and Shift+Insert reach the
        // remote as typed instead of acting on the local clipboard.
        view.currentState!.focusTerminal();
        await tester.pumpAndSettle();
        Future<void> combo(List<LogicalKeyboardKey> down) async {
          for (final key in down) {
            await tester.sendKeyDownEvent(key);
          }
          for (final key in down.reversed) {
            await tester.sendKeyUpEvent(key);
          }
          await tester.pumpAndSettle();
        }

        await combo([
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.shiftLeft,
          LogicalKeyboardKey.keyC,
        ]);
        await combo([LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.keyC]);
        await combo([
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.shiftLeft,
          LogicalKeyboardKey.keyV,
        ]);
        await combo([LogicalKeyboardKey.shiftLeft, LogicalKeyboardKey.insert]);
        // Presses only: every key also releases through the same path.
        final presses = b.keys.where((k) => k.kind != 2);
        expect(
          presses.where((k) => k.key == 'c').map((k) => k.modifiers),
          unorderedEquals([1 | 4, 4]),
        );
        expect(presses.where((k) => k.key == 'v'), hasLength(1));
        expect(presses.where((k) => k.key == 'Insert'), hasLength(1));
        expect(b.pastes, isEmpty);
        expect(c.selectedText(), 'ello-', reason: 'selection not consumed');
        // The right button neither pastes nor opens the context menu.
        c.rightClickPaste = true;
        final right = await tester.startGesture(
          cellAt(3),
          kind: _mouse,
          buttons: kSecondaryMouseButton,
        );
        await tester.pump();
        await right.up();
        await tester.pumpAndSettle();
        expect(b.pastes, isEmpty);
        expect(find.text('搜索终端历史'), findsNothing);
        expect(b.mouseActions, isEmpty);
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
        // No touch handles outside the touch shell.
        expect(handle('start'), findsNothing);
        expect(handle('end'), findsNothing);
      } finally {
        await unmount(tester);
      }
    },
  );

  testWidgets('desktop: the copy shortcuts and the right button keep working', (
    tester,
  ) async {
    expect(touchShellOverride, isNull);
    await mount(tester);
    try {
      final gesture = await tester.startGesture(
        cellAt(1),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await gesture.moveTo(cellAt(5));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
      expect(c.selectedText(), 'ello-');
      expect(handle('start'), findsNothing);
      view.currentState!.focusTerminal();
      await tester.pumpAndSettle();
      // Ctrl+C with a selection copies it locally.
      final writes = await captureClipboard(tester, () async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      });
      expect(writes.single['text'], 'ello-');
      // The C key itself never reached the remote; only the modifier
      // press/release does, as always.
      expect(b.keys.where((k) => k.key.toLowerCase() == 'c'), isEmpty);
      expect(b.keys.where((k) => k.key == 'ControlLeft'), hasLength(2));
      // Shift+Insert pastes the clipboard.
      await withClipboard(tester, 'desktop paste', () async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.insert);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.insert);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      });
      await tester.pumpAndSettle();
      expect(b.pastes, [('desktop paste', false)]);
      // The right button opens the context menu.
      final right = await tester.startGesture(
        cellAt(3),
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pump();
      await right.up();
      await tester.pumpAndSettle();
      expect(find.text('搜索终端历史'), findsOneWidget);
    } finally {
      await unmount(tester);
    }
  });
}
