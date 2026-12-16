import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/view.dart';

import 'support/fake_backend.dart';
import 'support/terminal_cleanup.dart';

/// A four-row screen over ten content lines, six of them history, paged by
/// the core's own rules: a scroll request moves the viewport and publishes
/// a frame event exactly as the Rust bridge does after `scroll_terminal`.
class PagedBackend extends FakeBackend {
  final lines = [for (var i = 0; i < 10; i++) 'row-0$i'];
  int history = 6, offset = 0, output = 0, revision = 1;
  bool mouseReporting = false;
  final scrolls = <int>[];

  PagedBackend() {
    // The fake core retains the same ten content rows the frames show
    // (each padded to the frame's eight columns), so a copy reads the rows
    // that scrolled out of the viewport like the Rust core does.
    grid = [for (final line in lines) line.padRight(8).split('')];
  }

  rust.RenderFrame snapshot() => pagedFrame(
    lines,
    history: history,
    offset: offset,
    output: output,
    revision: revision,
    mouse: mouseReporting,
  );

  @override
  Future<void> scroll(int id, int lines) async {
    scrolls.add(lines);
    final next = (offset + lines).clamp(0, history);
    if (next == offset) return;
    offset = next;
    revision++;
    events.add(rust.BridgeEvent(kind: 'frame', generation: 1, requestId: 0));
  }

  @override
  Future<rust.RenderFrame?> frame(int id) async {
    frames++;
    return snapshot();
  }
}

rust.RenderFrame pagedFrame(
  List<String> lines, {
  int history = 6,
  int offset = 0,
  int output = 0,
  int revision = 1,
  bool mouse = false,
}) {
  final first = history - offset;
  return rust.RenderFrame(
    revision: revision,
    contentRevision: 1,
    outputLines: output,
    sizeLocked: false,
    searchRevision: null,
    searchSpans: [],
    columns: 8,
    rows: 4,
    full: true,
    changedRows: List.generate(
      4,
      (y) => rust.RenderRow(
        index: y,
        cells: lines[first + y]
            .padRight(8)
            .split('')
            .map(
              (c) => rust.RenderCell(
                text: c,
                foreground: 0xffffffff,
                background: 0xff10151d,
                flags: 0,
              ),
            )
            .toList(),
      ),
    ),
    cursorColumn: 0,
    cursorRow: 3,
    cursorVisible: true,
    cursorShape: 2,
    cursorBlink: false,
    cursorColor: 0xffffffff,
    background: 0xff10151d,
    alternateScreen: false,
    mouseReporting: mouse,
    historyLines: history,
    displayOffset: offset,
  );
}

/// Lets the frame event a scroll published travel through the stream and
/// the frame pull so the controller has applied it.
Future<void> settleFrames(
  WidgetTester tester,
  TerminalController c,
  PagedBackend backend,
) async {
  for (var n = 0; n < 20 && c.metadata?.revision != backend.revision; n++) {
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  }
  expect(c.metadata?.revision, backend.revision);
}

/// The whole sweep across the paged screen, from the first retained line to
/// the last: what the copy of a selection that crossed the viewport returns.
const allRows =
    'row-00\nrow-01\nrow-02\nrow-03\nrow-04\nrow-05\nrow-06\nrow-07\nrow-08\nrow-09';

Future<String?> captureClipboard(
  WidgetTester tester,
  Future<void> Function() action,
) async {
  final writes = <String>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      writes.add((call.arguments as Map)['text'] as String);
    }
    return null;
  });
  try {
    await action();
  } finally {
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  }
  return writes.isEmpty ? null : writes.first;
}

void main() {
  Future<(TerminalController, PagedBackend, GlobalKey<TerminalViewState>)>
  mount(WidgetTester tester, {bool mouse = false}) async {
    final b = PagedBackend()..mouseReporting = mouse;
    final c = TerminalController(b);
    await c.start();
    c.phase = 'Connected';
    c.generation = 1;
    c.applyFrame(b.snapshot());
    final key = GlobalKey<TerminalViewState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: TerminalView(key: key, controller: c),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (c, b, key);
  }

  testWidgets(
    'wheel paging while the button is held extends the selection and the copy matches the highlight',
    (tester) async {
      final (c, b, key) = await mount(tester);
      final cell = key.currentState!.cellSize;
      final origin = tester.getTopLeft(find.byType(TerminalView));
      Offset at(int column, int row) =>
          origin + Offset(cell.width * (column + .5), cell.height * (row + .5));
      c.copyOnSelection = true;
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      try {
        // Anchor on row-09 col 5, drag to the top row: row-06..row-09.
        await mouse.down(at(5, 3));
        await tester.pump();
        await mouse.moveTo(at(0, 0));
        await tester.pump();
        expect(c.selectedText(), 'row-06\nrow-07\nrow-08\nrow-09');
        // One wheel notch into history pages the viewport by three lines
        // while the button stays held: the anchor keeps its text (now past
        // the bottom edge) and the focus follows the pointer's row, so the
        // selection grew by exactly the lines the wheel paged in.
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: at(0, 0),
            scrollDelta: const Offset(0, -3),
          ),
        );
        await settleFrames(tester, c, b);
        expect(b.scrolls, [3]);
        expect(c.metadata!.displayOffset, 3);
        expect(c.selectionEnd, const Point(0, 0));
        expect(c.selectionStart!.y, greaterThan(3));
        expect(c.selectedText(), 'row-03\nrow-04\nrow-05\nrow-06');
        // A second notch pages on; the selection keeps extending.
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: at(0, 0),
            scrollDelta: const Offset(0, -3),
          ),
        );
        await settleFrames(tester, c, b);
        expect(c.metadata!.displayOffset, 6);
        expect(c.selectedText(), 'row-00\nrow-01\nrow-02\nrow-03');
        // Releasing copies the whole selection, read from the core's
        // content rows: the viewport shows row-00..row-03 only, but the
        // user swept from row-09 (now three rows past the bottom edge) up
        // to row-00 — every highlighted row, visible or not, is copied.
        expect(c.selectionStart, const Point(5, 9));
        expect(c.selectionEnd, const Point(0, 0));
        final copied = await captureClipboard(tester, () async {
          await mouse.up();
          await tester.pumpAndSettle();
        });
        expect(copied, allRows);
        final request = b.selectionRequests.single;
        expect(
          (request.startRow, request.startColumn),
          (0, 0),
          reason: 'the focus row 0 is content row 0 at offset 6',
        );
        expect(
          (request.endRow, request.endColumn),
          (9, 5),
          reason: 'the anchor three rows past the bottom is content row 9',
        );
        expect((request.historyLines, request.outputLines), (6, 0));
        // The finished selection stays on its content lines: wheeling back
        // down brings its end back on screen with the same text, and the
        // copy still names the whole sweep, not just the visible four rows.
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: at(0, 0),
            scrollDelta: const Offset(0, 3),
          ),
        );
        await settleFrames(tester, c, b);
        expect(c.metadata!.displayOffset, 3);
        expect(c.selectionStart, const Point(5, 6));
        expect(c.selectionEnd, const Point(0, -3));
        expect(c.selectedText(), 'row-03\nrow-04\nrow-05\nrow-06');
        expect(await c.selectionText(), allRows);
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: at(0, 0),
            scrollDelta: const Offset(0, 3),
          ),
        );
        await settleFrames(tester, c, b);
        expect(c.metadata!.displayOffset, 0);
        expect(c.selectionStart, const Point(5, 3));
        expect(c.selectionEnd, const Point(0, -6));
        expect(c.selectedText(), 'row-06\nrow-07\nrow-08\nrow-09');
        expect(await c.selectionText(), allRows);
        expect(b.selectionRequests.last.startRow, 0);
        expect(b.selectionRequests.last.endRow, 9);
        expect(tester.takeException(), isNull);
      } finally {
        await mouse.removePointer();
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );

  testWidgets(
    'holding the drag at the top edge auto-scrolls the history and the selection follows',
    (tester) async {
      final (c, b, key) = await mount(tester);
      final cell = key.currentState!.cellSize;
      final origin = tester.getTopLeft(find.byType(TerminalView));
      Offset at(int column, int row) =>
          origin + Offset(cell.width * (column + .5), cell.height * (row + .5));
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      try {
        await mouse.down(at(5, 3));
        await tester.pump();
        // The pointer rests in the outer half of the first row.
        await mouse.moveTo(origin + Offset(cell.width * .5, cell.height * .25));
        await tester.pump();
        expect(b.scrolls, isEmpty);
        for (var tick = 1; tick <= 3; tick++) {
          await tester.pump(const Duration(milliseconds: 50));
          await settleFrames(tester, c, b);
          expect(b.scrolls, hasLength(tick));
          expect(b.scrolls.last, 1);
        }
        expect(c.metadata!.displayOffset, 3);
        expect(c.selectionStart, const Point(5, 6));
        expect(c.selectionEnd, const Point(0, 0));
        expect(c.selectedText(), 'row-03\nrow-04\nrow-05\nrow-06');
        // Leaving the edge stops the paging; so does releasing the button.
        await mouse.moveTo(at(0, 2));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(b.scrolls, hasLength(3));
        await mouse.moveTo(origin + Offset(cell.width * .5, cell.height * .25));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(b.scrolls, hasLength(4));
        await settleFrames(tester, c, b);
        await mouse.up();
        await tester.pump();
        final settled = b.scrolls.length;
        await tester.pump(const Duration(milliseconds: 300));
        expect(b.scrolls, hasLength(settled));
        expect(c.selectedText(), 'row-02\nrow-03\nrow-04\nrow-05');
        expect(tester.takeException(), isNull);
      } finally {
        await mouse.removePointer();
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );

  testWidgets(
    'a mouse-reporting program keeps receiving the wheel; no local paging or edge scroll',
    (tester) async {
      final (c, b, key) = await mount(tester, mouse: true);
      final cell = key.currentState!.cellSize;
      final origin = tester.getTopLeft(find.byType(TerminalView));
      Offset at(int column, int row) =>
          origin + Offset(cell.width * (column + .5), cell.height * (row + .5));
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      try {
        await mouse.down(at(5, 3));
        await tester.pump();
        await mouse.moveTo(origin + Offset(cell.width * .5, cell.height * .25));
        await tester.pump();
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: at(0, 0),
            scrollDelta: const Offset(0, -3),
          ),
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(b.scrolls, isEmpty);
        expect(b.mouseActions, [0, 2, 3]);
        // The mirrored selection stays screen-based for the remote program.
        expect(c.metadata!.displayOffset, 0);
        expect(c.selectedText(), 'row-06\nrow-07\nrow-08\nrow-09');
        await mouse.up();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      } finally {
        await mouse.removePointer();
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );
}
