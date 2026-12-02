import 'dart:ui' as ui;
import 'dart:async';
import 'dart:math';

import 'package:hspterm/terminal/caret_navigation.dart';

import 'package:hspterm/terminal/backend.dart';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/view.dart';

import 'support/fake_backend.dart';

// Wide-glyph grid flags mirrored from the Rust core (alacritty cell flags).
const wideLead = 32, wideSpacer = 64;

rust.RenderCell cell(String text, {int flags = 0}) => rust.RenderCell(
  text: text,
  foreground: 0xffffffff,
  background: 0xff10151d,
  flags: flags,
);

/// "$ 中文": the CJK glyphs occupy lead+spacer cell pairs like the grid the
/// Rust core publishes.
List<rust.RenderCell> promptRow() => [
  cell(r'$'),
  cell(' '),
  cell('中', flags: wideLead),
  cell('', flags: wideSpacer),
  cell('文', flags: wideLead),
  cell('', flags: wideSpacer),
];

rust.RenderFrame frame(
  List<rust.RenderCell> row0, {
  int cursorColumn = 0,
  int cursorRow = 0,
  bool mouse = false,
  bool alternate = false,
  List<rust.RenderCell>? row1,
  List<rust.RenderCell>? row2,
  bool cursorVisible = true,
  int revision = 1,
}) {
  final blank = List.generate(row0.length, (_) => cell(' '));
  return rust.RenderFrame(
    revision: revision,
    contentRevision: revision,
    outputLines: 0,
    sizeLocked: false,
    searchRevision: null,
    searchSpans: [],
    columns: row0.length,
    rows: row2 == null ? 2 : 3,
    full: true,
    changedRows: [
      rust.RenderRow(index: 0, cells: row0),
      rust.RenderRow(index: 1, cells: row1 ?? blank),
      if (row2 != null) rust.RenderRow(index: 2, cells: row2),
    ],
    cursorColumn: cursorColumn,
    cursorRow: cursorRow,
    cursorVisible: cursorVisible,
    cursorShape: 0,
    cursorBlink: false,
    cursorColor: 0xffffffff,
    background: 0xff10151d,
    alternateScreen: alternate,
    mouseReporting: mouse,
    historyLines: 0,
    displayOffset: 0,
  );
}

class PointerBackend extends FakeBackend implements TerminalTmuxPointerBackend {
  String route = 'handled';
  Completer<String>? pending;
  final clicks = <(int, int, String, rust.TerminalCursorMove)>[];
  @override
  Future<String> tmuxClickCursor(
    int id,
    int generation,
    String pane,
    rust.TerminalCursorMove movement,
  ) async {
    clicks.add((id, generation, pane, movement));
    return pending?.future ?? route;
  }
}

void main() {
  testWidgets('connected paint milestone belongs to the first painted grid', (
    tester,
  ) async {
    final c = TerminalController(FakeBackend());
    c.applyFrame(frame(promptRow(), cursorColumn: 2));
    var paints = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: TerminalView(
          controller: c,
          onFirstConnectedPaint: () => paints++,
        ),
      ),
    );
    expect(paints, 0);
    c.phase = 'Connected';
    c.applyFrame(frame(promptRow(), cursorColumn: 2, revision: 2));
    await tester.pump();
    expect(paints, 1);
    c.applyFrame(frame(promptRow(), cursorColumn: 4, revision: 3));
    await tester.pump();
    expect(paints, 1);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  test('soft wraps count wide glyphs and wrap placeholders only once', () {
    final rows = [
      [
        cell('a'),
        cell('中', flags: wideLead),
        cell('', flags: wideSpacer),
        cell('', flags: 1024 | 16),
      ],
      [
        cell('文', flags: wideLead),
        cell('', flags: wideSpacer),
        cell('z'),
        cell(' '),
      ],
    ];
    expect(caretDistance(rows, const Point(1, 0), const Point(2, 1)), 2);
    expect(caretDistance(rows, const Point(2, 1), const Point(2, 0)), -2);
    expect(caretDistance(rows, const Point(1, 0), const Point(3, 1)), 3);
    rows[0][3] = cell(' ');
    expect(caretDistance(rows, const Point(1, 0), const Point(2, 1)), 0);
  });

  test(
    'hard line proof requires exact echo and excludes padding and output',
    () {
      final rows = [
        [cell('>'), cell('a'), cell(' '), cell(' ')],
        [cell('b'), cell(' '), cell(' '), cell(' ')],
        [cell('o'), cell('u'), cell('t'), cell(' ')],
      ];
      const start = Point(1, 0), end = Point(1, 1);
      expect(confirmCaretPaste(rows, start, end, 'a\nc'), isNull);
      final edit = confirmCaretPaste(rows, start, end, 'a\nb')!;
      expect(caretDistance(rows, end, start, edit: edit), -3);
      expect(caretDistance(rows, end, const Point(3, 0), edit: edit), 0);
      expect(caretDistance(rows, start, const Point(1, 2), edit: edit), 0);
      rows[1] = List.of(rows[1]);
      expect(caretDistance(rows, end, start, edit: edit), 0);
    },
  );

  test('input-line gate distinguishes prompt shapes from painted output', () {
    final prompt = [
      [cell(r'$'), cell(' '), cell('h'), cell('i'), cell(' '), cell(' ')],
      [cell(' '), cell(' '), cell(' '), cell(' '), cell(' '), cell(' ')],
    ];
    const caret = Point(4, 0);
    // A prompt awaiting input at the bottom of the screen qualifies.
    expect(
      caretClickTargetsInputLine(prompt, caret, const Point(2, 0)),
      isTrue,
    );
    // A caret sitting mid-text — where the first click leaves it — still
    // targets the input line: the input-line shape is the qualification,
    // not the caret resting at the row's text end.
    final midline = [
      [cell('a'), cell('b'), cell('c'), cell('d'), cell(' '), cell(' ')],
      [cell(' '), cell(' '), cell(' '), cell(' '), cell(' '), cell(' ')],
    ];
    expect(
      caretClickTargetsInputLine(midline, const Point(1, 0), const Point(3, 0)),
      isTrue,
    );
    // With the shell proof the same mid-text click is authorized as well.
    expect(
      caretClickTargetsInputLine(
        midline,
        const Point(1, 0),
        const Point(3, 0),
        shellProof: true,
      ),
      isTrue,
    );
    // Output painted below the caret row marks a full-screen application;
    // terminal chrome (tmux status line) below it does not, and neither does
    // a shell integration proof (background-job output under the prompt).
    final painted = [
      [cell('m'), cell('e'), cell('n'), cell('u'), cell(' '), cell(' ')],
      [cell('n'), cell('a'), cell('m'), cell('e'), cell(' '), cell(' ')],
      [cell('f'), cell('o'), cell('o'), cell('t'), cell(' '), cell(' ')],
    ];
    expect(
      caretClickTargetsInputLine(painted, const Point(5, 1), const Point(2, 1)),
      isFalse,
    );
    expect(
      caretClickTargetsInputLine(
        painted,
        const Point(5, 1),
        const Point(2, 1),
        chromeBelow: true,
      ),
      isTrue,
    );
    expect(
      caretClickTargetsInputLine(
        painted,
        const Point(5, 1),
        const Point(2, 1),
        shellProof: true,
      ),
      isTrue,
    );
    // Backward cross-row clicks still need the verified multiline edit
    // region: a canonical-mode program parks its caret at a wrapped line's
    // end, where an upward click would only spray literal arrow noise.
    final wrap = [
      [cell('1'), cell('2'), cell('3'), cell('4', flags: 16)],
      [cell('5'), cell(' ')],
    ];
    expect(
      caretClickTargetsInputLine(wrap, const Point(1, 1), const Point(2, 0)),
      isFalse,
    );
  });

  test('a same-row click in the blank tail clamps to the used input', () {
    final rows = [
      [
        cell(r'$'),
        cell(' '),
        cell('h'),
        cell('i'),
        cell(' '),
        cell(' '),
        cell(' '),
        cell(' '),
      ],
      List.generate(8, (_) => cell(' ')),
    ];
    // Click far right of the typed input: nothing to walk over, so the
    // echo stream cannot fill with ^[[C pairs.
    expect(caretDistance(rows, const Point(4, 0), const Point(7, 0)), 0);
    // A click past the used text still bounds the walk to that text.
    expect(caretDistance(rows, const Point(2, 0), const Point(7, 0)), 2);
  });

  test('a forward cross-row click walks the soft wrap with ArrowRight', () {
    // '$ abcd' soft-wraps; 'ef' continues the input on row 1; the caret
    // sits mid-line after 'a' (one click or an arrow walk in). Readline
    // walks one character per Right press across the wrapped boundary, so
    // the click becomes a pure ArrowRight burst of the flat distance.
    final rows = [
      [
        cell(r'$'),
        cell(' '),
        cell('a'),
        cell('b'),
        cell('c'),
        cell('d', flags: 16),
      ],
      [cell('e'), cell('f'), cell(' '), cell(' '), cell(' '), cell(' ')],
    ];
    const caret = Point(2, 0);
    expect(caretClickTargetsInputLine(rows, caret, const Point(1, 1)), isTrue);
    expect(caretDistance(rows, caret, const Point(1, 1)), 5);
    // The blank tail of the continuation row clamps to the used text.
    expect(caretClickTargetsInputLine(rows, caret, const Point(4, 1)), isTrue);
    expect(caretDistance(rows, caret, const Point(4, 1)), 6);
    // A backward (upward) target still needs the verified edit region.
    expect(
      caretClickTargetsInputLine(rows, const Point(1, 1), const Point(2, 0)),
      isFalse,
    );
  });

  test('forward walks fail closed off the wrap chain or onto blank rows', () {
    // No wrap flag: the caret row ends the line; row 1 is separate output.
    final hard = [
      [cell(r'$'), cell(' '), cell('a'), cell('b'), cell(' '), cell(' ')],
      [cell('x'), cell(' '), cell(' '), cell(' '), cell(' '), cell(' ')],
    ];
    expect(
      caretClickTargetsInputLine(hard, const Point(2, 0), const Point(1, 1)),
      isFalse,
    );
    // Deferred wrap: the full row wraps but the row below is blank — a
    // click there must not burst over the full rows above it.
    final deferred = [
      [cell('a'), cell('b'), cell('c'), cell('d', flags: 16)],
      [cell(' '), cell(' '), cell(' '), cell(' ')],
    ];
    expect(
      caretClickTargetsInputLine(
        deferred,
        const Point(1, 0),
        const Point(2, 1),
      ),
      isFalse,
    );
    expect(caretDistance(deferred, const Point(1, 0), const Point(2, 1)), 0);
    // Painted rows below the run: a full-screen application, not an input.
    final painted = [
      [cell('a'), cell('b'), cell('c'), cell('d', flags: 16)],
      [cell('e'), cell('f'), cell(' '), cell(' ')],
      [cell('o'), cell('u'), cell('t'), cell(' ')],
    ];
    expect(
      caretClickTargetsInputLine(painted, const Point(1, 0), const Point(1, 1)),
      isFalse,
    );
    // chromeBelow (tmux status line) and shellProof waive exactly that
    // below-run check — never the wrap chain itself.
    expect(
      caretClickTargetsInputLine(
        painted,
        const Point(1, 0),
        const Point(1, 1),
        chromeBelow: true,
      ),
      isTrue,
    );
    expect(
      caretClickTargetsInputLine(
        painted,
        const Point(1, 0),
        const Point(1, 1),
        shellProof: true,
      ),
      isTrue,
    );
    expect(caretDistance(painted, const Point(1, 0), const Point(1, 1)), 4);
    expect(
      caretClickTargetsInputLine(
        painted,
        const Point(1, 0),
        const Point(1, 2),
        chromeBelow: true,
      ),
      isFalse,
    );
    // A chain interrupted by a hard row end never reaches the row below it.
    final gap = [
      [cell('a'), cell('b'), cell('c'), cell('d', flags: 16)],
      [cell('e'), cell(' '), cell(' '), cell(' ')],
      [cell('g'), cell(' '), cell(' '), cell(' ')],
    ];
    expect(
      caretClickTargetsInputLine(gap, const Point(1, 0), const Point(1, 2)),
      isFalse,
    );
  });

  for (final tmux in [false, true]) {
    testWidgets('unproved cross-row click sends nothing with tmux=$tmux', (
      tester,
    ) async {
      final backend = PointerBackend();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      if (tmux) {
        c.tmuxReadonly = false;
        c.tmuxLocalSelection = true;
        c.reportTmuxShell('%3', false);
      }
      final key = GlobalKey<TerminalViewState>();
      c.applyFrame(
        frame(
          [
            cell('1'),
            cell('2'),
            cell('3'),
            cell('4'),
            cell('5'),
            cell('6', flags: 16),
          ],
          cursorRow: 1,
          cursorColumn: 2,
          row1: [
            cell('7'),
            cell('8'),
            cell(' '),
            cell(' '),
            cell(' '),
            cell(' '),
          ],
          mouse: tmux,
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TerminalView(key: key, controller: c),
          ),
        ),
      );
      final size = key.currentState!.cellSize;
      final origin = tester.getTopLeft(find.byType(TerminalView));
      final click = await tester.startGesture(
        origin + Offset(2.5 * size.width, .5 * size.height),
        kind: ui.PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
      );
      await click.up();
      await tester.pump();
      if (tmux) {
        // The probe still runs; the movement carries no steps, so the
        // guarded remote script cannot inject keys into a non-shell pane.
        final movement = backend.clicks.single.$4;
        expect((movement.row, movement.column, movement.steps), (0, 2, 0));
        expect(backend.keys, isEmpty);
        expect(backend.mouseActions, isEmpty);
      } else {
        expect(backend.keys, isEmpty);
      }
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    });
  }

  testWidgets('clicks above the prompt or in its blank tail send no keys', (
    tester,
  ) async {
    final backend = FakeBackend();
    final controller = TerminalController(backend);
    await controller.start();
    controller.phase = 'Connected';
    controller.generation = 1;
    final key = GlobalKey<TerminalViewState>();
    // The shape a non-raw CLI leaves behind: output rows above, a prompt
    // row at the bottom with the caret after the typed input.
    controller.applyFrame(
      frame(
        [
          for (final value in 'output1'.split('')) cell(value),
          ...List.generate(3, (_) => cell(' ')),
        ],
        row1: [
          for (final value in 'output2'.split('')) cell(value),
          ...List.generate(3, (_) => cell(' ')),
        ],
        row2: [
          cell(r'$'),
          cell(' '),
          cell('h'),
          cell('i'),
          ...List.generate(6, (_) => cell(' ')),
        ],
        cursorRow: 2,
        cursorColumn: 4,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(find.byType(TerminalView));
    final cellSize = key.currentState!.cellSize;
    Offset at(int column, int row) =>
        origin +
        Offset((column + .5) * cellSize.width, (row + .5) * cellSize.height);
    Future<void> click(Offset position) async {
      final gesture = await tester.startGesture(
        position,
        kind: ui.PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
      );
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
    }

    // Clicking an output row above the prompt: not the input line.
    await click(at(5, 0));
    // Clicking the blank tail right of the typed input: nothing to walk.
    await click(at(8, 2));
    expect(backend.keys, isEmpty);
    // Clicking inside the typed input still moves the line editor's caret.
    await click(at(2, 2));
    expect(backend.keys.map((input) => input.key), List.filled(2, 'ArrowLeft'));

    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  testWidgets('a second click after the caret moved mid-line still moves', (
    tester,
  ) async {
    final backend = FakeBackend();
    final controller = TerminalController(backend);
    await controller.start();
    controller.phase = 'Connected';
    controller.generation = 1;
    // Plain bash or tmux: no shell-integration proof, just the input-line
    // shape at the bottom of the screen.
    final key = GlobalKey<TerminalViewState>();
    controller.applyFrame(
      frame([
        cell(r'$'),
        cell(' '),
        cell('h'),
        cell('i'),
        ...List.generate(4, (_) => cell(' ')),
      ], cursorColumn: 4),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(find.byType(TerminalView));
    final cellSize = key.currentState!.cellSize;
    Offset at(int column, int row) =>
        origin +
        Offset((column + .5) * cellSize.width, (row + .5) * cellSize.height);
    Future<void> click(Offset position) async {
      final gesture = await tester.startGesture(
        position,
        kind: ui.PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
      );
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
    }

    // First click positions the caret mid-line…
    await click(at(2, 0));
    expect(backend.keys.map((input) => input.key), List.filled(2, 'ArrowLeft'));
    // …and the echo leaves it there: typed text to its right.
    controller.applyFrame(
      frame(
        [
          cell(r'$'),
          cell(' '),
          cell('h'),
          cell('i'),
          ...List.generate(4, (_) => cell(' ')),
        ],
        cursorColumn: 2,
        revision: 2,
      ),
    );
    await tester.pumpAndSettle();
    // The second click must still position instead of demanding manual
    // arrow keys to walk the caret back to the line end first.
    await click(at(3, 0));
    expect(
      backend.keys.where((input) => input.key == 'ArrowRight'),
      hasLength(1),
    );
    expect(backend.keys, hasLength(3));

    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  testWidgets('a cross-row click on the wrapped input sends ArrowRight', (
    tester,
  ) async {
    final backend = FakeBackend();
    final controller = TerminalController(backend);
    await controller.start();
    controller.phase = 'Connected';
    controller.generation = 1;
    final key = GlobalKey<TerminalViewState>();
    // '$ abcd' soft-wraps onto 'ef'; the caret sits mid-line after 'a'.
    // Clicking the continuation row below must walk the caret there with
    // pure ArrowRight presses — never ArrowUp/Down, which readline binds
    // to history browsing.
    controller.applyFrame(
      frame(
        [
          cell(r'$'),
          cell(' '),
          cell('a'),
          cell('b'),
          cell('c'),
          cell('d', flags: 16),
        ],
        cursorColumn: 2,
        row1: [
          cell('e'),
          cell('f'),
          cell(' '),
          cell(' '),
          cell(' '),
          cell(' '),
        ],
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(find.byType(TerminalView));
    final cellSize = key.currentState!.cellSize;
    final gesture = await tester.startGesture(
      origin + Offset(1.5 * cellSize.width, 1.5 * cellSize.height),
      kind: ui.PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
    );
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    // b, c, d on the wrapped row plus e on the continuation: five presses.
    expect(
      backend.keys.map((input) => input.key),
      List.filled(5, 'ArrowRight'),
    );

    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  testWidgets('a click on the blank row under a full wrap sends nothing', (
    tester,
  ) async {
    final backend = FakeBackend();
    final controller = TerminalController(backend);
    await controller.start();
    controller.phase = 'Connected';
    controller.generation = 1;
    final key = GlobalKey<TerminalViewState>();
    // 'abcdef' exactly fills the row (deferred wrap): the row below is
    // blank. A click on that blank row is not caret movement — walking it
    // would replay the literal `^[[C` echo bug into non-raw programs.
    controller.applyFrame(
      frame(
        [
          cell('a'),
          cell('b'),
          cell('c'),
          cell('d'),
          cell('e'),
          cell('f', flags: 16),
        ],
        cursorColumn: 1,
        row1: List.generate(6, (_) => cell(' ')),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(find.byType(TerminalView));
    final cellSize = key.currentState!.cellSize;
    final gesture = await tester.startGesture(
      origin + Offset(2.5 * cellSize.width, 1.5 * cellSize.height),
      kind: ui.PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
    );
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(backend.keys, isEmpty);

    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  testWidgets('a full-screen primary-screen painter gets no caret keys', (
    tester,
  ) async {
    final backend = FakeBackend();
    final c = TerminalController(backend);
    await c.start();
    c.phase = 'Connected';
    c.generation = 1;
    final key = GlobalKey<TerminalViewState>();
    // A TUI painting the whole primary screen: content below and around
    // the caret, indistinguishable from a line editor only by cursor
    // visibility — which is not enough.
    c.applyFrame(
      frame(
        [
          for (final value in 'menu01'.split('')) cell(value),
          cell(' '),
          cell(' '),
        ],
        row1: [
          for (final value in 'name:'.split('')) cell(value),
          cell(' '),
          cell(' '),
          cell(' '),
        ],
        row2: [
          for (final value in 'footer'.split('')) cell(value),
          cell(' '),
          cell(' '),
        ],
        cursorRow: 1,
        cursorColumn: 5,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: c),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(find.byType(TerminalView));
    final cellSize = key.currentState!.cellSize;
    final gesture = await tester.startGesture(
      origin + Offset(2.5 * cellSize.width, 1.5 * cellSize.height),
      kind: ui.PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
    );
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(backend.keys, isEmpty);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets(
    'fresh multiline paste confirms cross-line clicks until another edit',
    (tester) async {
      final backend = FakeBackend();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      c.applyFrame(
        frame([cell('>'), cell(' '), cell(' '), cell(' ')], cursorColumn: 1),
      );
      await c.paste('a\r\nb', true);
      final echo = frame(
        [cell('>'), cell('a'), cell(' '), cell(' ')],
        row1: [cell('b'), cell(' '), cell(' '), cell(' ')],
        cursorRow: 1,
        cursorColumn: 1,
        revision: 2,
      );
      c.applyFrame(echo);
      await c.moveCaret(echo, const Point(1, 0));
      expect(backend.keys.map((key) => key.key), List.filled(3, 'ArrowLeft'));
      await c.text('x');
      await c.moveCaret(echo, const Point(1, 0));
      expect(backend.keys, hasLength(3));
      c.dispose();
    },
  );

  for (final localSelection in [true, false]) {
    for (final nativeMouse in [true, false]) {
      testWidgets(
        'tmux routes actual inner mouse=$nativeMouse local selection=$localSelection',
        (tester) async {
          final backend = PointerBackend()
            ..route = nativeMouse ? 'mouse' : 'handled';
          final c = TerminalController(backend);
          await c.start();
          c.phase = 'Connected';
          c.generation = 1;
          c.tmuxReadonly = false;
          c.tmuxLocalSelection = localSelection;
          // The pane runs a shell at its prompt, so a same-row click is
          // caret movement for its line editor.
          c.reportTmuxShell('%3', true);
          c.applyFrame(
            frame(
              [...promptRow(), cell(' '), cell(' ')],
              cursorColumn: 2,
              mouse: true,
              alternate: true,
            ),
          );
          final key = GlobalKey<TerminalViewState>();
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: TerminalView(key: key, controller: c),
              ),
            ),
          );
          await tester.pumpAndSettle();
          final size = key.currentState!.cellSize;
          final origin = tester.getTopLeft(find.byType(TerminalView));
          final gesture = await tester.startGesture(
            origin + Offset(4.5 * size.width, .5 * size.height),
            kind: ui.PointerDeviceKind.mouse,
            buttons: kPrimaryMouseButton,
          );
          await tester.pump();
          await gesture.up();
          await tester.pumpAndSettle();
          expect(backend.clicks, hasLength(1));
          final movement = backend.clicks.single.$4;
          expect(
            (backend.clicks.single.$2, backend.clicks.single.$3),
            (1, '%3'),
          );
          expect((movement.column, movement.row, movement.steps), (4, 0, 1));
          expect(backend.keys, isEmpty);
          expect(
            backend.mouseActions,
            nativeMouse || !localSelection ? [0, 1] : <int>[],
          );
          await tester.pumpWidget(const SizedBox());
          c.dispose();
        },
      );
    }
  }
  testWidgets('non-mouse alternate-screen TUI click stays inert', (
    tester,
  ) async {
    final backend = FakeBackend();
    final c = TerminalController(backend);
    await c.start();
    c.phase = 'Connected';
    c.generation = 1;
    c.applyFrame(frame(promptRow(), cursorColumn: 2, alternate: true));
    final key = GlobalKey<TerminalViewState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: c),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final size = key.currentState!.cellSize;
    final origin = tester.getTopLeft(find.byType(TerminalView));
    final gesture = await tester.startGesture(
      origin + Offset(4.5 * size.width, .5 * size.height),
      kind: ui.PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
    );
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    // Fullscreen applications own their own input; a synthesized arrow
    // stream would only feed literal echo noise or a TUI's key bindings.
    expect(backend.keys, isEmpty);
    expect(backend.mouseActions, isEmpty);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });
  test(
    'tmux mid-line caret click moves without the pane shell proof',
    () async {
      final backend = PointerBackend()..route = 'handled';
      final c = TerminalController(backend);
      await c.start();
      try {
        c.phase = 'Connected';
        c.generation = 1;
        c.tmuxReadonly = false;
        final original = frame([
          cell('a'),
          cell('b'),
          cell('c'),
          cell('d'),
          cell(' '),
          cell(' '),
        ], cursorColumn: 1);
        c.applyFrame(original);
        // The pane runs a non-shell program (a plain CLI) and the caret
        // sits mid-text, typed input to its right. The same-row input-line
        // shape still qualifies the click: one click per prompt was the
        // over-tightened behavior this replaces. Only the guarded remote
        // script may act, never local keys.
        c.reportTmuxShell('%3', false);
        await c.clickTmuxCursor(
          original,
          const Point(3, 0),
          mouseForwarded: false,
        );
        expect(backend.clicks.single.$4.steps, 2);
        expect(backend.keys, isEmpty);
        expect(backend.mouseActions, isEmpty);
        // The pane reporting its foreground shell authorizes it too; the
        // proof just also vouches for unshaped panes.
        c.reportTmuxShell('%3', true);
        await c.clickTmuxCursor(
          original,
          const Point(3, 0),
          mouseForwarded: false,
        );
        expect(backend.clicks[1].$4.steps, 2);
        expect(backend.keys, isEmpty);
      } finally {
        c.dispose();
      }
    },
  );
  test(
    'tmux forward cross-row click carries the flat wrap distance as steps',
    () async {
      final backend = PointerBackend()..route = 'handled';
      final c = TerminalController(backend);
      await c.start();
      try {
        c.phase = 'Connected';
        c.generation = 1;
        c.tmuxReadonly = false;
        // The pane is not a proved shell; the click is the forward
        // soft-wrap walk, so the guarded remote script receives the flat
        // character distance as Right steps (it re-verifies geometry,
        // mouse flags and pane mode itself before sending).
        c.reportTmuxShell('%3', false);
        final original = frame(
          [
            cell(r'$'),
            cell(' '),
            cell('a'),
            cell('b'),
            cell('c'),
            cell('d', flags: 16),
          ],
          cursorColumn: 2,
          row1: [
            cell('e'),
            cell('f'),
            cell(' '),
            cell(' '),
            cell(' '),
            cell(' '),
          ],
        );
        c.applyFrame(original);
        await c.clickTmuxCursor(
          original,
          const Point(1, 1),
          mouseForwarded: false,
        );
        final movement = backend.clicks.single.$4;
        expect((movement.row, movement.column, movement.steps), (1, 1, 5));
        expect(backend.keys, isEmpty);
        expect(backend.mouseActions, isEmpty);
      } finally {
        c.dispose();
      }
    },
  );
  test(
    'ignored tmux click is not replayed and the next click can run',
    () async {
      final backend = PointerBackend()..route = 'ignored';
      final c = TerminalController(backend);
      await c.start();
      try {
        c.phase = 'Connected';
        c.generation = 1;
        c.tmuxReadonly = false;
        c.reportTmuxShell('%3', false);
        final original = frame(promptRow(), cursorColumn: 2, mouse: true);
        c.applyFrame(original);
        const target = Point(4, 0);
        await c.clickTmuxCursor(original, target, mouseForwarded: false);
        expect(backend.clicks, hasLength(1));
        expect(backend.mouseActions, isEmpty);
        expect(backend.keys, isEmpty);

        backend.route = 'mouse';
        await c.clickTmuxCursor(original, target, mouseForwarded: false);
        expect(backend.clicks, hasLength(2));
        expect(backend.mouseActions, hasLength(2));
      } finally {
        c.dispose();
      }
    },
  );
  testWidgets(
    'pending tmux probe is not replayed and reconnect cannot receive a late mouse pair',
    (tester) async {
      final backend = PointerBackend()..pending = Completer<String>();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      c.generation = 1;
      c.tmuxReadonly = false;
      c.tmuxLocalSelection = true;
      c.reportTmuxShell('%3', false);
      final original = frame(promptRow(), cursorColumn: 2, mouse: true);
      c.applyFrame(original);
      const target = Point(4, 0);
      final first = c.clickTmuxCursor(original, target, mouseForwarded: false);
      final second = c.clickTmuxCursor(original, target, mouseForwarded: false);
      await tester.pump();
      expect(backend.clicks, hasLength(1));
      c.generation++;
      backend.pending!.complete('mouse');
      await tester.pump();
      await first;
      await second;
      expect(backend.mouseActions, isEmpty);
      await c.clickTmuxCursor(original, target, mouseForwarded: false);
      expect(
        backend.clicks,
        hasLength(1),
        reason: 'old pane metadata cannot cross a reconnect',
      );
      c.dispose();
    },
  );
  testWidgets('click on a wide glyph right half snaps to its lead', (
    tester,
  ) async {
    final backend = FakeBackend();
    final controller = TerminalController(backend);
    await controller.start();
    controller.phase = 'Connected';
    controller.generation = 1;
    // The caret sits mid-line (text after it), which only a proven line
    // editor may reposition by click.
    controller.shellInputReady = true;
    final key = GlobalKey<TerminalViewState>();
    controller.applyFrame(frame(promptRow(), cursorColumn: 2));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(find.byType(TerminalView));
    final cell = key.currentState!.cellSize;
    Offset at(int column, int row) =>
        origin + Offset((column + .5) * cell.width, (row + .5) * cell.height);
    Future<void> click(Offset position) async {
      final gesture = await tester.startGesture(
        position,
        kind: ui.PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
      );
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
    }

    int sent(String name) =>
        backend.keys.where((input) => input.key == name).length;

    // Caret sits on 中's lead cell; the click lands on 文's trailing
    // spacer half. One character to the right (文), not a three-column
    // walk over the spacer cells.
    await click(at(5, 0));
    expect(sent('ArrowRight'), 1);
    expect(sent('ArrowLeft'), 0);
    expect(backend.keys.every((input) => input.modifiers == 0), isTrue);

    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  testWidgets('click past the line end clamps to the last glyph', (
    tester,
  ) async {
    final backend = FakeBackend();
    final controller = TerminalController(backend);
    await controller.start();
    controller.phase = 'Connected';
    controller.generation = 1;
    // Caret at the row start with text after it: proven line editor, or
    // the gate would read the row as painted output.
    controller.shellInputReady = true;
    final key = GlobalKey<TerminalViewState>();
    controller.applyFrame(frame(promptRow(), cursorColumn: 0));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(find.byType(TerminalView));
    final cell = key.currentState!.cellSize;
    final beyond = origin + Offset((9.5) * cell.width, .5 * cell.height);
    // Column 9 is beyond the 6-column grid; the click clamps to 文.
    final gesture = await tester.startGesture(
      beyond,
      kind: ui.PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
    );
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    // $, space and 中 separate the caret from 文: three characters.
    expect(backend.keys.where((input) => input.key == 'ArrowRight').length, 3);
    expect(backend.keys.where((input) => input.key == 'ArrowLeft').length, 0);

    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  testWidgets('moves left across wide glyphs count one step each', (
    tester,
  ) async {
    final backend = FakeBackend();
    final controller = TerminalController(backend);
    await controller.start();
    controller.phase = 'Connected';
    controller.generation = 1;
    final key = GlobalKey<TerminalViewState>();
    controller.applyFrame(frame(promptRow(), cursorColumn: 6));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(find.byType(TerminalView));
    final cell = key.currentState!.cellSize;
    final click = origin + Offset(.5 * cell.width, .5 * cell.height);
    final gesture = await tester.startGesture(
      click,
      kind: ui.PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
    );
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    // $, space, 中 — 文 is crossed together with its spacer as one step.
    expect(backend.keys.where((input) => input.key == 'ArrowLeft').length, 3);
    expect(backend.keys.where((input) => input.key == 'ArrowRight'), isEmpty);

    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  testWidgets(
    'clicking the caret cell, another row or with shift sends nothing',
    (tester) async {
      final backend = FakeBackend();
      final controller = TerminalController(backend);
      await controller.start();
      controller.phase = 'Connected';
      controller.generation = 1;
      final key = GlobalKey<TerminalViewState>();
      controller.applyFrame(frame(promptRow(), cursorColumn: 2));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TerminalView(key: key, controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final origin = tester.getTopLeft(find.byType(TerminalView));
      final cell = key.currentState!.cellSize;
      Offset at(int column, int row) =>
          origin + Offset((column + .5) * cell.width, (row + .5) * cell.height);
      Future<void> click(Offset position) async {
        final gesture = await tester.startGesture(
          position,
          kind: ui.PointerDeviceKind.mouse,
          buttons: kPrimaryMouseButton,
        );
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
      }

      // Same cell: zero displacement.
      await click(at(2, 0));
      expect(backend.keys, isEmpty);
      // A click on the row below the caret is not caret movement.
      await click(at(2, 1));
      expect(backend.keys, isEmpty);
      // Shift+click keeps the local selection semantics.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await click(at(4, 0));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(
        backend.keys.where((input) => input.key.startsWith('Arrow')),
        isEmpty,
      );

      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    },
  );

  testWidgets('mouse reporting keeps forwarding clicks as mouse events', (
    tester,
  ) async {
    final backend = FakeBackend();
    final controller = TerminalController(backend);
    await controller.start();
    controller.phase = 'Connected';
    controller.generation = 1;
    final key = GlobalKey<TerminalViewState>();
    controller.applyFrame(frame(promptRow(), cursorColumn: 2, mouse: true));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(find.byType(TerminalView));
    final cell = key.currentState!.cellSize;
    final click = origin + Offset(4.5 * cell.width, .5 * cell.height);
    final gesture = await tester.startGesture(
      click,
      kind: ui.PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
    );
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(backend.mouseActions, [0, 1]);
    expect(backend.keys, isEmpty);

    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });

  testWidgets('a drag on the caret row still selects instead of moving', (
    tester,
  ) async {
    final backend = FakeBackend();
    final controller = TerminalController(backend);
    await controller.start();
    controller.phase = 'Connected';
    controller.generation = 1;
    final key = GlobalKey<TerminalViewState>();
    controller.applyFrame(frame(promptRow(), cursorColumn: 2));
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: controller),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final origin = tester.getTopLeft(find.byType(TerminalView));
    final cell = key.currentState!.cellSize;
    Offset at(int column, int row) =>
        origin + Offset((column + .5) * cell.width, (row + .5) * cell.height);
    final gesture = await tester.startGesture(
      at(0, 0),
      kind: ui.PointerDeviceKind.mouse,
      buttons: kPrimaryMouseButton,
    );
    await tester.pump();
    await gesture.moveTo(at(4, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(controller.selectedText(), contains('中文'));
    expect(backend.keys, isEmpty);

    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });
}
