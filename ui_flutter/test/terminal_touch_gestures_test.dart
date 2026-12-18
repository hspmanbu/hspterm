import 'dart:convert';
import 'dart:math' show Point;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/backend.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/view.dart';

import 'support/fake_backend.dart';

class TouchBackend extends FakeBackend {
  final scrolls = <int>[];

  /// Every mouse event that left the terminal: (column, row, action, button).
  final wheels = <(int, int, int, int)>[];
  @override
  Future<void> scroll(int id, int lines) async {
    scrolls.add(lines);
  }

  @override
  Future<void> mouse(
    int id,
    int column,
    int row,
    int action,
    int button,
    int mods,
  ) async {
    wheels.add((column, row, action, button));
    super.mouse(id, column, row, action, button, mods);
  }
}

/// An attached tmux session whose pane history the backend can move.
class TmuxHistoryTouchBackend extends TouchBackend
    implements TerminalTmuxHistoryBackend {
  final history = <(String?, int?)>[];
  @override
  Future<String> tmuxHistory(
    int id,
    int generation,
    String? pane,
    int? offset,
  ) async {
    history.add((pane, offset));
    return jsonEncode({
      'pane': '%2',
      'history': 200,
      'offset': offset ?? 0,
      'rows': 24,
      'available': true,
      'readonly': false,
    });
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

rust.RenderCell _blank() => rust.RenderCell(
  text: ' ',
  foreground: 0xffffffff,
  background: 0xff10151d,
  flags: 0,
);

rust.RenderRow _textRow(int index, String line) => rust.RenderRow(
  index: index,
  cells: [
    for (final value in line.split(''))
      rust.RenderCell(
        text: value,
        foreground: 0xffffffff,
        background: 0xff10151d,
        flags: 0,
      ),
  ],
);

/// A primary-screen frame of [rows] rows showing [lines] from the top,
/// blank rows below, with [history] lines retained above the viewport.
rust.RenderFrame _gridFrame({
  int revision = 1,
  required int rows,
  required int history,
  List<String> lines = const ['hello-world'],
}) => rust.RenderFrame(
  revision: revision,
  contentRevision: 1,
  outputLines: 0,
  sizeLocked: false,
  searchRevision: null,
  searchSpans: [],
  columns: lines.first.length,
  rows: rows,
  full: true,
  changedRows: [
    for (var i = 0; i < rows; i++)
      i < lines.length
          ? _textRow(i, lines[i])
          : rust.RenderRow(
              index: i,
              cells: List.generate(lines.first.length, (_) => _blank()),
            ),
  ],
  cursorColumn: 0,
  cursorRow: lines.length,
  cursorVisible: true,
  cursorShape: 2,
  cursorBlink: false,
  cursorColor: 0xffffffff,
  background: 0xff10151d,
  alternateScreen: false,
  mouseReporting: false,
  historyLines: history,
  displayOffset: 0,
);

void main() {
  late TouchBackend b;
  late TerminalController c;
  final view = GlobalKey<TerminalViewState>();

  Future<void> mount(
    WidgetTester tester, {
    bool mouse = false,
    bool alternate = false,
    TouchBackend? backend,
  }) async {
    b = backend ?? TouchBackend();
    c = TerminalController(b);
    await c.start();
    c.phase = 'Connected';
    c.generation = 1;
    c.applyFrame(
      fixture(line: 'hello-world', mouse: mouse, alternate: alternate),
    );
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

  /// Rebuilds the mounted view for the same controller, as the workbench
  /// does when a tab's session state changes.
  Future<void> repump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: view, controller: c),
        ),
      ),
    );
    await tester.pumpAndSettle();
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

  /// Finger down at the first cell, moved [halfCells] half cell heights
  /// (positive: towards the bottom of the screen, i.e. into older history),
  /// lifted.
  Future<void> swipe(WidgetTester tester, int halfCells) async {
    final cell = view.currentState!.cellSize;
    final gesture = await tester.startGesture(cellAt(2), kind: _touch);
    await tester.pump();
    for (var i = 0; i < halfCells.abs(); i++) {
      await gesture.moveBy(
        Offset(0, cell.height / 2 * (halfCells.isNegative ? -1 : 1)),
      );
      await tester.pump();
    }
    await gesture.up();
    await tester.pumpAndSettle();
  }

  /// A bare long press on the last cell: the paste menu, nothing selected.
  Future<void> blankPress(WidgetTester tester) async {
    final gesture = await tester.startGesture(cellAt(8), kind: _touch);
    await tester.pump();
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('粘贴'), findsOneWidget);
  }

  testWidgets(
    'Android: a full-screen tmux without an identity scrolls by copy-mode keys after one confirmation',
    (tester) => onAndroid(() async {
      await mount(tester, alternate: true);
      try {
        // Nothing is sent before the user says this screen is tmux: these
        // keys are plain input to any other full-screen program.
        await swipe(tester, 20);
        expect(b.keys, isEmpty);
        expect(b.scrolls, isEmpty, reason: 'no local history to scroll');
        expect(find.text('拖动滚动 tmux 历史'), findsOneWidget);
        await tester.tap(find.text('不滚动'));
        await tester.pumpAndSettle();
        expect(c.touchTmux.prefix, isNull);
        await swipe(tester, 20);
        expect(
          find.text('拖动滚动 tmux 历史'),
          findsNothing,
          reason: 'declined once per full-screen episode',
        );
        expect(b.keys, isEmpty);

        // Another program takes the screen: the question is asked again.
        c.applyFrame(fixture(line: 'hello-world', revision: 2));
        await tester.pump();
        c.applyFrame(
          fixture(line: 'hello-world', revision: 3, alternate: true),
        );
        await tester.pump();
        await swipe(tester, 20);
        expect(find.text('拖动滚动 tmux 历史'), findsOneWidget);
        await tester.tap(find.text('tmux · 前缀 Ctrl+B'));
        await tester.pumpAndSettle();
        expect(c.touchTmux.prefix, 'b');

        // Ten lines of history: prefix + [ enters copy-mode where the pane
        // stands, then one Ctrl+Up per line of finger travel — bound in the
        // emacs and the vi copy-mode table alike (pointer positions are
        // quantized to physical pixels, so nine or ten lines arrive).
        b.keys.clear();
        await swipe(tester, 20);
        expect(b.keys.take(2).map((k) => (k.key, k.modifiers)), [
          ('b', 4),
          ('[', 0),
        ]);
        final up = b.keys.skip(2).where((k) => k.key == 'ArrowUp').length;
        expect(up, inInclusiveRange(9, 10));
        expect(b.keys, hasLength(2 + up));
        expect(b.keys.skip(2).every((k) => k.modifiers == 4), isTrue);
        expect(b.keys.any((k) => k.key == 'q'), isFalse);
        expect(c.touchTmux.pending, isTrue);
        expect(b.scrolls, isEmpty);

        // The next swipe moves relative to where the last one stopped:
        // copy-mode is neither re-entered nor reset to the history top, so
        // the view never flashes upwards — only the new lines are sent.
        b.keys.clear();
        await swipe(tester, 20);
        final more = b.keys.where((k) => k.key == 'ArrowUp').length;
        expect(more, inInclusiveRange(9, 10));
        expect(
          b.keys.every((k) => k.key == 'ArrowUp' && k.modifiers == 4),
          isTrue,
          reason: 'no prefix, no copy-mode entry, no other key',
        );
        final total = up + more;

        // A long press selects what is on screen; it never enters copy-mode
        // and its menu still works.
        b.keys.clear();
        await select(tester, [cellAt(1), cellAt(5)]);
        expect(c.selectedText(), 'ello-');
        expect(find.text('复制'), findsOneWidget);
        expect(b.keys, isEmpty);
        await dismissMenu(tester);

        // Back down to the live view leaves copy-mode exactly once; the way
        // down may quantize to one line less, so the drag repeats until the
        // pane is live again and then sends nothing more.
        b.keys.clear();
        for (var i = 0; i < 6 && c.touchTmux.pending; i++) {
          await swipe(tester, -20);
        }
        final down = b.keys.where((k) => k.key == 'ArrowDown').length;
        expect(down, inInclusiveRange(total - 1, total));
        expect(
          b.keys.every(
            (k) => k.key == 'ArrowDown' && k.modifiers == 4 || k.key == 'q',
          ),
          isTrue,
        );
        expect(b.keys.where((k) => k.key == 'q'), hasLength(1));
        expect(b.keys.last.key, 'q');
        expect(c.touchTmux.pending, isFalse);
        // Dragging on towards the live bottom sends nothing.
        b.keys.clear();
        await swipe(tester, -20);
        expect(b.keys, isEmpty);

        // A tap returns the pane to its live view before the keyboard opens.
        await swipe(tester, 6);
        b.keys.clear();
        expect(c.touchTmux.pending, isTrue);
        final shows = keyboardShows(tester);
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        expect(keyboardShows(tester), shows + 1);
        expect(b.keys.map((k) => k.key), ['q']);
        expect(c.touchTmux.pending, isFalse);

        // Typed text leaves copy-mode first; the text itself follows.
        await swipe(tester, 4);
        b.keys.clear();
        await c.text('ls');
        expect(b.keys.map((k) => k.key), ['q']);
        expect(b.texts, ['ls']);

        // The user's own plain q is the exit, not a second one.
        await swipe(tester, 4);
        b.keys.clear();
        await c.key(const rust.KeyboardInput(key: 'q', modifiers: 0, kind: 0));
        expect(b.keys.map((k) => k.key), ['q']);
        await c.key(const rust.KeyboardInput(key: 'q', modifiers: 0, kind: 2));
        expect(b.keys.map((k) => k.key), ['q', 'q']);

        // A paste is ordered behind the exit.
        await swipe(tester, 4);
        b.keys.clear();
        await c.paste('x', false);
        expect(b.keys.map((k) => k.key), ['q']);
        expect(b.pastes, [('x', false)]);

        // The long-press menu turns the route off and leaves copy-mode.
        await swipe(tester, 4);
        b.keys.clear();
        await blankPress(tester);
        await tester.tap(find.text('关闭 tmux 拖动滚动'));
        await tester.pumpAndSettle();
        expect(c.touchTmux.prefix, isNull);
        expect(b.keys.map((k) => k.key), ['q']);
        expect(c.touchTmux.pending, isFalse);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: an attached tmux session scrolls through its guarded history request; a read-only viewer does not',
    (tester) => onAndroid(() async {
      final history = TmuxHistoryTouchBackend();
      await mount(tester, alternate: true, backend: history);
      try {
        c.tmuxReadonly = false;
        c.notifyListeners();
        await repump(tester);
        expect(history.history, [(null, null)], reason: 'the rail polls');
        history.history.clear();
        // Ten lines of finger travel move the pane ten lines into history,
        // through the same request the desktop rail uses.
        await swipe(tester, 20);
        final moved = history.history.last.$2!;
        expect(moved, inInclusiveRange(9, 10));
        expect(history.history.last.$1, '%2');
        expect(history.history.every((request) => request.$1 == '%2'), isTrue);
        expect(b.scrolls, isEmpty);
        expect(b.keys, isEmpty);
        expect(find.text('拖动滚动 tmux 历史'), findsNothing);
        expect(c.touchTmux.pending, isTrue);
        // A tap leaves copy-mode before the keyboard opens.
        history.history.clear();
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        expect(history.history.first, ('%2', 0));
        expect(c.touchTmux.pending, isFalse);
        // A read-only viewer cannot enter copy-mode: nothing is sent and
        // no keys are offered.
        c.tmuxReadonly = true;
        c.notifyListeners();
        await tester.pumpAndSettle();
        history.history.clear();
        await swipe(tester, 20);
        expect(history.history.where((request) => request.$2 != null), isEmpty);
        expect(b.keys, isEmpty);
        expect(b.scrolls, isEmpty);
        expect(find.text('拖动滚动 tmux 历史'), findsNothing);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'desktop: a full-screen program keeps the local wheel scroll and sends nothing',
    (tester) async {
      expect(touchShellOverride, isNull);
      await mount(tester, alternate: true);
      try {
        final mouse = TestPointer(1, PointerDeviceKind.mouse);
        await tester.sendEventToBinding(mouse.hover(cellAt(3)));
        await tester.sendEventToBinding(mouse.scroll(const Offset(0, -60)));
        await tester.pumpAndSettle();
        expect(b.scrolls, [3]);
        // A touch drag on desktop stays a plain selection, as before.
        final gesture = await tester.startGesture(
          cellAt(1),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        await gesture.moveTo(cellAt(5));
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
        expect(c.selectedText(), 'ello-');
        expect(b.keys, isEmpty);
        expect(find.text('拖动滚动 tmux 历史'), findsNothing);
        expect(c.touchTmux.pending, isFalse);
      } finally {
        await unmount(tester);
      }
    },
  );

  testWidgets(
    'Android: an attached tmux pane that keeps the primary screen and no local history scrolls through its guarded request',
    (tester) => onAndroid(() async {
      // An inline TUI inside an attached tmux session: tmux draws on the
      // primary screen, the local scrollback holds nothing, the history
      // lives on the server.
      final history = TmuxHistoryTouchBackend();
      await mount(tester, backend: history);
      try {
        c.tmuxReadonly = false;
        c.notifyListeners();
        await repump(tester);
        history.history.clear();
        await swipe(tester, 20);
        expect(history.history.last.$1, '%2');
        expect(history.history.last.$2, inInclusiveRange(9, 10));
        expect(b.scrolls, isEmpty, reason: 'not the empty local scrollback');
        expect(b.keys, isEmpty);
        expect(find.text('拖动滚动 tmux 历史'), findsNothing);
        expect(c.touchTmux.pending, isTrue);
        // A tap returns the pane to its live view before the keyboard opens.
        history.history.clear();
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        expect(history.history.first, ('%2', 0));
        expect(c.touchTmux.pending, isFalse);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: a mouse-reporting full-screen program scrolls by wheel events; an unanswered wheel falls back to PgUp/PgDn',
    (tester) => onAndroid(() async {
      // tmux with `mouse on` and `hermes --tui` in the pane: tmux enables
      // mouse reporting on the outer terminal, copy-mode cannot move the
      // program, and the local scrollback is empty.
      await mount(tester, alternate: true, mouse: true);
      try {
        // Ten lines of travel = three wheel-up events (one per three lines)
        // at the cell under the finger; no keys, no copy-mode, no dialog.
        await swipe(tester, 20);
        expect(b.wheels, hasLength(3));
        expect(
          b.wheels,
          everyElement(
            predicate<(int, int, int, int)>(
              (e) => e.$3 == 3 && e.$4 == 3,
              'wheel up (action 3)',
            ),
          ),
        );
        expect(b.wheels.first.$1, inInclusiveRange(1, 3), reason: 'column');
        expect(b.wheels.first.$2, inInclusiveRange(0, 2), reason: 'row');
        expect(b.keys, isEmpty);
        expect(b.scrolls, isEmpty);
        expect(find.text('拖动滚动 tmux 历史'), findsNothing);
        expect(c.touchTmux.pending, isFalse);
        // No answer came back: the next swipe still tries the wheel.
        await swipe(tester, 20);
        expect(b.wheels, hasLength(6));
        // Two unanswered swipes in a row: the program ignores the wheel, and
        // PgUp/PgDn take over — one page per eight lines of travel.
        await swipe(tester, 20);
        expect(b.wheels, hasLength(6));
        expect(b.keys.map((k) => k.key), ['PageUp']);
        expect(b.keys.every((k) => k.modifiers == 0 && k.kind == 0), isTrue);
        await swipe(tester, -20);
        expect(b.keys.map((k) => k.key), ['PageUp', 'PageDown']);
        // The long press still selects locally over the wheel route.
        await select(tester, [cellAt(1), cellAt(5)]);
        expect(c.selectedText(), 'ello-');
        await dismissMenu(tester);
        // Mouse reporting off: the local/tmux routes are back and the
        // verdict about the wheel is forgotten.
        c.applyFrame(
          fixture(
            line: 'hello-world',
            revision: 2,
            contentRevision: 2,
            alternate: true,
          ),
        );
        await tester.pump();
        await swipe(tester, 20);
        expect(b.wheels, hasLength(6));
        expect(find.text('拖动滚动 tmux 历史'), findsOneWidget);
        await tester.tap(find.text('不滚动'));
        await tester.pumpAndSettle();
        // On again (another program took the pane): the wheel starts over...
        c.applyFrame(
          fixture(
            line: 'hello-world',
            revision: 3,
            contentRevision: 2,
            alternate: true,
            mouse: true,
          ),
        );
        await tester.pump();
        await swipe(tester, 20);
        expect(b.wheels, hasLength(9));
        // ...and this time the program answers: the frame that follows
        // proves the route, so later silent swipes keep sending wheel
        // events instead of switching to page keys.
        c.applyFrame(
          fixture(
            line: 'hello-world',
            revision: 4,
            contentRevision: 3,
            alternate: true,
            mouse: true,
          ),
        );
        await tester.pump();
        for (var i = 0; i < 3; i++) {
          await swipe(tester, 20);
        }
        expect(b.wheels, hasLength(18));
        expect(b.keys.map((k) => k.key), ['PageUp', 'PageDown']);
        // A tap after the wheel route opens the keyboard like any tap and
        // sends nothing: the app never knows whether tmux's copy-mode is up.
        b.wheels.clear();
        b.keys.clear();
        final shows = keyboardShows(tester);
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        expect(keyboardShows(tester), shows + 1);
        expect(b.keys, isEmpty);
        expect(b.wheels, isEmpty);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: an attached tmux pane reporting the mouse takes the wheel, a read-only viewer sends nothing',
    (tester) => onAndroid(() async {
      final history = TmuxHistoryTouchBackend();
      await mount(tester, alternate: true, mouse: true, backend: history);
      try {
        // The app attached the session: with the mouse on, the wheel reaches
        // tmux, which passes it to the pane's program or pages its history —
        // not the guarded request, which would freeze the program's view.
        c.tmuxReadonly = false;
        c.notifyListeners();
        await repump(tester);
        history.history.clear();
        await swipe(tester, 20);
        expect(b.wheels, hasLength(3));
        expect(history.history.where((r) => r.$2 != null), isEmpty);
        expect(b.keys, isEmpty);
        expect(b.scrolls, isEmpty);
        expect(c.touchTmux.pending, isFalse);
        // A read-only viewer can neither scroll nor be sent input.
        c.tmuxReadonly = true;
        c.notifyListeners();
        await repump(tester);
        b.wheels.clear();
        await swipe(tester, 20);
        expect(b.wheels, isEmpty);
        expect(b.keys, isEmpty);
        expect(b.scrolls, isEmpty);
        expect(find.text('拖动滚动 tmux 历史'), findsNothing);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: mouse reporting arriving on a screen in copy-mode leaves it before the first wheel event',
    (tester) => onAndroid(() async {
      await mount(tester, alternate: true);
      try {
        // tmux typed in a plain shell, confirmed by the prefix question, and
        // a drag that entered copy-mode.
        await swipe(tester, 20);
        await tester.tap(find.text('tmux · 前缀 Ctrl+B'));
        await tester.pumpAndSettle();
        await swipe(tester, 20);
        expect(c.touchTmux.pending, isTrue);
        // A program with the mouse starts inside the pane: copy-mode is left
        // exactly once (tmux would keep the wheel for its own view), the
        // confirmation about the screen stays, and the next drag is wheel.
        b.keys.clear();
        c.applyFrame(
          fixture(
            line: 'hello-world',
            revision: 2,
            contentRevision: 2,
            alternate: true,
            mouse: true,
          ),
        );
        await tester.pump();
        expect(b.keys.map((k) => k.key), ['q']);
        expect(c.touchTmux.pending, isFalse);
        expect(c.touchTmux.prefix, 'b');
        await swipe(tester, 20);
        expect(b.wheels, hasLength(3));
        expect(b.keys.map((k) => k.key), ['q']);
        expect(find.text('拖动滚动 tmux 历史'), findsNothing);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'desktop: a mouse-reporting full-screen program keeps the forwarded hardware wheel',
    (tester) async {
      expect(touchShellOverride, isNull);
      await mount(tester, alternate: true, mouse: true);
      try {
        // On desktop the capture is credible for a full-screen mouse
        // program, so the hardware wheel is forwarded exactly as before the
        // touch wheel route existed: the hover motion, one notch, no page
        // keys, no copy-mode.
        final mouse = TestPointer(1, PointerDeviceKind.mouse);
        await tester.sendEventToBinding(mouse.hover(cellAt(3)));
        await tester.sendEventToBinding(mouse.scroll(const Offset(0, -60)));
        await tester.pumpAndSettle();
        expect(b.wheels.where((e) => e.$3 >= 3).map((e) => e.$3), [3]);
        expect(b.keys, isEmpty);
        expect(b.scrolls, isEmpty);
        expect(c.touchTmux.pending, isFalse);
      } finally {
        await unmount(tester);
      }
    },
  );

  testWidgets(
    'Android: the long-press menu turns tmux scrolling on for a program that keeps the primary screen',
    (tester) => onAndroid(() async {
      // `hermes --tui` style: an inline TUI in a tmux typed in a plain shell
      // never takes the alternate screen, so a drag alone cannot tell it
      // from any other program.
      await mount(tester);
      try {
        await swipe(tester, 20);
        expect(b.scrolls, isNotEmpty, reason: 'the drag stays local');
        expect(find.text('拖动滚动 tmux 历史'), findsNothing);
        expect(b.keys, isEmpty);
        // The menu offers the route; the prefix question is the confirmation.
        await blankPress(tester);
        expect(find.text('tmux 拖动滚动（选择前缀）…'), findsOneWidget);
        await tester.tap(find.text('tmux 拖动滚动（选择前缀）…'));
        await tester.pumpAndSettle();
        expect(find.text('拖动滚动 tmux 历史'), findsOneWidget);
        await tester.tap(find.text('tmux · 前缀 Ctrl+A'));
        await tester.pumpAndSettle();
        expect(c.touchTmux.prefix, 'a');
        // The primary screen keeps arriving: the confirmation holds.
        c.applyFrame(fixture(line: 'hello-world', revision: 2));
        await tester.pump();
        expect(c.touchTmux.prefix, 'a');
        // Now a drag enters copy-mode once where the pane stands and scrolls
        // line by line; the local scroll has no part.
        b.scrolls.clear();
        b.keys.clear();
        await swipe(tester, 20);
        expect(b.scrolls, isEmpty);
        expect(b.keys.take(2).map((k) => (k.key, k.modifiers)), [
          ('a', 4),
          ('[', 0),
        ]);
        expect(
          b.keys.skip(2).where((k) => k.key == 'ArrowUp').length,
          inInclusiveRange(9, 10),
        );
        expect(
          b.keys.skip(2).every((k) => k.key == 'ArrowUp' && k.modifiers == 4),
          isTrue,
        );
        expect(c.touchTmux.pending, isTrue);
        // Declining again is the user's choice, from the same menu.
        b.keys.clear();
        await blankPress(tester);
        await tester.tap(find.text('关闭 tmux 拖动滚动'));
        await tester.pumpAndSettle();
        expect(c.touchTmux.prefix, isNull);
        expect(b.keys.map((k) => k.key), ['q']);
        expect(c.touchTmux.pending, isFalse);
        expect(find.text('tmux 拖动滚动（选择前缀）…'), findsNothing);
        // A read-only viewer is never offered the keys.
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: a read-only tmux viewer is never offered the copy-mode keys',
    (tester) => onAndroid(() async {
      await mount(tester, alternate: true);
      try {
        c.tmuxReadonly = true;
        c.notifyListeners();
        await repump(tester);
        await swipe(tester, 20);
        expect(find.text('拖动滚动 tmux 历史'), findsNothing);
        expect(b.keys, isEmpty);
        await blankPress(tester);
        expect(find.text('tmux 拖动滚动（选择前缀）…'), findsNothing);
        expect(find.text('关闭 tmux 拖动滚动'), findsNothing);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: the keyboard hiding under the selection menu never cancels the selection',
    (tester) => onAndroid(() async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 900);
      // The soft keyboard is open: the shell gives the terminal the rest.
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.reset);
      await mount(tester);
      try {
        int shows() => keyboardShows(tester);
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        final raised = shows();
        expect(tester.testTextInput.isVisible, isTrue);
        await select(tester, [cellAt(1), cellAt(6)]);
        expect(c.selectedText(), 'ello-w');
        expect(find.text('复制'), findsOneWidget);
        expect(find.text('粘贴'), findsNothing);
        // The menu's route took the focus and closed the input connection:
        // on the device the keyboard goes away for that.
        expect(tester.testTextInput.isVisible, isFalse);
        expect(keyboardShows(tester), raised);
        // The keyboard's height returns to the terminal and the grown frame
        // arrives: blank rows follow at the bottom, the text stays put.
        tester.view.viewInsets = const FakeViewPadding();
        await tester.pumpAndSettle();
        final cell = view.currentState!.cellSize;
        final lines =
            (tester.getSize(find.byType(TerminalView)).height / cell.height)
                .floor();
        expect(lines, greaterThan(2), reason: 'the terminal grew');
        c.applyFrame(_gridFrame(rows: lines, history: 0, revision: 2));
        await tester.pump();
        await tester.pumpAndSettle();
        // The selection, its text and both handles survived; the copy takes
        // the real text; no keyboard came back.
        expect(c.selectionStart, const Point(1, 0));
        expect(c.selectionEnd, const Point(6, 0));
        expect(c.selectedText(), 'ello-w');
        expect(handle('start'), findsOneWidget);
        expect(handle('end'), findsOneWidget);
        expect(keyboardShows(tester), raised);
        final writes = await captureClipboard(
          tester,
          () => tester.tap(find.text('复制')),
        );
        expect(writes.single['text'], 'ello-w');
        // The menu closed; the selection stays and its handles still adjust
        // it, and the adjusted selection gets its menu again.
        expect(c.selectedText(), 'ello-w');
        expect(tester.testTextInput.isVisible, isFalse);
        final drag = await tester.startGesture(
          tester.getCenter(handle('end')),
          kind: _touch,
        );
        await tester.pump();
        await drag.moveBy(Offset(3 * cell.width, 0));
        await tester.pump();
        expect(c.selectedText(), 'ello-worl');
        await drag.up();
        await tester.pumpAndSettle();
        expect(c.selectedText(), 'ello-worl');
        expect(find.text('复制'), findsOneWidget);
        expect(
          keyboardShows(tester),
          raised,
          reason: 'a handle drag is no tap',
        );
        expect(b.keys, isEmpty);
        expect(b.scrolls, isEmpty);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: a selection follows its text when the grown viewport pulls history back into view',
    (tester) => onAndroid(() async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 900);
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.reset);
      await mount(tester);
      try {
        // Three scrolled-off lines sit in the local scrollback above the
        // screen; the selection is made on the live prompt line.
        c.applyFrame(_gridFrame(rows: 2, history: 3, revision: 2));
        await tester.pump();
        await tester.tapAt(cellAt(3), kind: _touch);
        await tester.pumpAndSettle();
        await select(tester, [cellAt(1), cellAt(6)]);
        expect(c.selectedText(), 'ello-w');
        // The keyboard closes; the terminal keeps its cursor at the bottom
        // and pulls the newest history lines into the grown viewport: every
        // visible line moves down by three rows.
        tester.view.viewInsets = const FakeViewPadding();
        await tester.pumpAndSettle();
        final cell = view.currentState!.cellSize;
        final lines =
            (tester.getSize(find.byType(TerminalView)).height / cell.height)
                .floor();
        c.applyFrame(
          _gridFrame(
            revision: 3,
            rows: lines,
            history: 0,
            lines: const [
              'history-aaa',
              'history-bbb',
              'history-ccc',
              'hello-world',
            ],
          ),
        );
        await tester.pump();
        await tester.pumpAndSettle();
        expect(c.selectionStart, const Point(1, 3));
        expect(c.selectionEnd, const Point(6, 3));
        expect(c.selectedText(), 'ello-w');
        final writes = await captureClipboard(
          tester,
          () => tester.tap(find.text('复制')),
        );
        expect(writes.single['text'], 'ello-w');
        // Rewritten text still drops it: the proof is the text, not the size.
        c.applyFrame(_gridFrame(rows: 2, history: 3, revision: 4));
        await tester.pump();
        await select(tester, [cellAt(1), cellAt(6)]);
        await dismissMenu(tester);
        c.applyFrame(
          _gridFrame(
            revision: 5,
            rows: lines,
            history: 0,
            lines: const [
              'history-1',
              'history-2',
              'history-3',
              'other-text!!',
            ],
          ),
        );
        await tester.pump();
        expect(c.selectionStart, isNull);
        expect(c.selectedText(), isEmpty);
      } finally {
        await unmount(tester);
      }
    }),
  );

  testWidgets(
    'Android: a dialog closing over the workbench returns neither focus nor keyboard; the workbench\'s own focus requests stay quiet',
    (tester) => onAndroid(() async {
      b = TouchBackend();
      c = TerminalController(b);
      await c.start();
      c.phase = 'Connected';
      c.generation = 1;
      c.applyFrame(fixture(line: 'hello-world'));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                Row(
                  children: [
                    TextButton(
                      key: const ValueKey('open-field-dialog'),
                      onPressed: () => showDialog<void>(
                        context: view.currentContext!,
                        builder: (dialogContext) => AlertDialog(
                          content: TextField(
                            autofocus: true,
                            controller: TextEditingController(),
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(dialogContext),
                              child: const Text('close-field'),
                            ),
                          ],
                        ),
                      ),
                      child: const Text('field'),
                    ),
                    TextButton(
                      key: const ValueKey('open-plain-dialog'),
                      onPressed: () => showDialog<void>(
                        context: view.currentContext!,
                        builder: (dialogContext) => AlertDialog(
                          content: const Text('plain'),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(dialogContext),
                              child: const Text('close-plain'),
                            ),
                          ],
                        ),
                      ),
                      child: const Text('plain'),
                    ),
                  ],
                ),
                Expanded(
                  child: TerminalView(key: view, controller: c),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      try {
        int shows() => keyboardShows(tester);
        final node = tester
            .widget<Focus>(
              find
                  .descendant(
                    of: find.byType(TerminalView),
                    matching: find.byType(Focus),
                  )
                  .first,
            )
            .focusNode!;
        // The workbench's own request (a tab switch, a new session) is
        // granted but raises nothing: on the touch shell only a tap does.
        view.currentState!.focusTerminal();
        await tester.pumpAndSettle();
        expect(node.hasFocus, isTrue);
        expect(shows(), 0);
        Offset tapCell() {
          final cell = view.currentState!.cellSize;
          return tester.getTopLeft(find.byType(TerminalView)) +
              Offset(2 * cell.width + 2, cell.height / 2);
        }

        Future<void> tapTerminal() async {
          await tester.tapAt(tapCell(), kind: _touch);
          await tester.pumpAndSettle();
        }

        await tapTerminal();
        final raised = shows();
        expect(raised, 1);
        // A dialog with a text field: the field takes the focus and the
        // keyboard; closing it hands the focus back to the scope's last
        // focused node — this terminal — which refuses it.
        await tester.tap(find.byKey(const ValueKey('open-field-dialog')));
        await tester.pumpAndSettle();
        expect(node.hasFocus, isFalse);
        expect(
          shows(),
          greaterThan(raised),
          reason: 'the field shows the keyboard',
        );
        final forField = shows();
        await tester.tap(find.text('close-field'));
        await tester.pumpAndSettle();
        expect(find.text('close-field'), findsNothing);
        expect(node.hasFocus, isFalse, reason: 'the focus must not come back');
        expect(shows(), forField, reason: 'the keyboard must not come back');
        // A dialog without a field: the same on both counts.
        await tester.tap(find.byKey(const ValueKey('open-plain-dialog')));
        await tester.pumpAndSettle();
        expect(node.hasFocus, isFalse);
        await tester.tap(find.text('close-plain'));
        await tester.pumpAndSettle();
        expect(node.hasFocus, isFalse);
        expect(shows(), forField);
        // A second dialog after the refused restore lands nowhere as well:
        // the terminal left the scope's history with the first refusal.
        await tester.tap(find.byKey(const ValueKey('open-plain-dialog')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('close-plain'));
        await tester.pumpAndSettle();
        expect(node.hasFocus, isFalse);
        expect(shows(), forField);
        // Only the tap brings the keyboard back.
        await tapTerminal();
        expect(shows(), forField + 1);
        expect(node.hasFocus, isTrue);
        expect(tester.testTextInput.isVisible, isTrue);
        expect(b.keys, isEmpty);
      } finally {
        await unmount(tester);
      }
    }),
  );
}
