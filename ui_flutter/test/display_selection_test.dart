import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/src/rust/api.dart';
import 'package:hspterm/terminal/backend.dart';
import 'package:hspterm/terminal/controller.dart';

RenderFrame frame({
  int color = 0xffeeeeee,
  int flags = 0,
  int revision = 1,
  int content = 1,
  int columns = 20,
  int offset = 0,
  int history = 0,
  bool alternate = false,
  bool mouse = false,
  String text = 'ERROR',
}) => RenderFrame(
  revision: revision,
  contentRevision: content,
  outputLines: 0,
  sizeLocked: false,
  columns: columns,
  rows: 2,
  full: true,
  changedRows: List.generate(
    2,
    (y) => RenderRow(
      index: y,
      cells: (y == 0 ? text : '')
          .padRight(columns)
          .split('')
          .map(
            (c) => RenderCell(
              text: c,
              foreground: color,
              background: 0xff10151d,
              flags: flags,
            ),
          )
          .toList(),
    ),
  ),
  cursorColumn: 0,
  cursorRow: 0,
  cursorVisible: false,
  cursorShape: 0,
  cursorBlink: false,
  cursorColor: 0xffeeeeee,
  background: 0xff10151d,
  alternateScreen: alternate,
  mouseReporting: mouse,
  historyLines: history,
  displayOffset: offset,
  searchSpans: const [],
);

/// A four-row viewport over ten content lines `row-00`..`row-09`: six
/// history rows above a four-row screen. The Rust core keeps a scrolled
/// view stationary while output scrolls in (offset and history grow
/// together) and slides the content only once the history sits at its
/// limit; [output] is that monotonic output scroll count.
RenderFrame paged({
  int offset = 0,
  int history = 6,
  int output = 0,
  int revision = 1,
  int content = 1,
  List<String>? lines,
  bool alternate = false,
  bool mouse = false,
}) {
  final text = lines ?? [for (var i = 0; i < 10; i++) 'row-0$i'];
  final first = history - offset;
  return RenderFrame(
    revision: revision,
    contentRevision: content,
    outputLines: output,
    sizeLocked: false,
    columns: 8,
    rows: 4,
    full: true,
    changedRows: List.generate(
      4,
      (y) => RenderRow(
        index: y,
        cells: text[first + y]
            .padRight(8)
            .split('')
            .map(
              (c) => RenderCell(
                text: c,
                foreground: 0xffeeeeee,
                background: 0xff10151d,
                flags: 0,
              ),
            )
            .toList(),
      ),
    ),
    cursorColumn: 0,
    cursorRow: 3,
    cursorVisible: false,
    cursorShape: 0,
    cursorBlink: false,
    cursorColor: 0xffeeeeee,
    background: 0xff10151d,
    alternateScreen: alternate,
    mouseReporting: mouse,
    historyLines: history,
    displayOffset: offset,
    searchSpans: const [],
  );
}

void main() {
  test('selection survives unrelated content revisions, but selected text and geometry still invalidate it', () async {
    final c = TerminalController(const NativeTerminalBackend());
    try {
      c.applyFrame(frame());
      c.select(const Point(0, 0), const Point(4, 0));
      c.applyFrame(frame(revision: 2, color: 0xff112233, flags: 8));
      expect(c.selectedText(), 'ERROR');
      c.applyFrame(frame(revision: 3, text: 'OTHER'));
      expect(c.selectedText(), isEmpty);
      c.select(const Point(0, 0), const Point(4, 0));
      c.applyFrame(frame(revision: 4, text: 'OTHER', content: 2));
      expect(c.selectedText(), 'OTHER');
      c.select(const Point(0, 0), const Point(4, 0));
      c.applyFrame(frame(revision: 5, content: 2, columns: 21));
      expect(c.selectedText(), isEmpty);
    } finally {
      await c.shutdown();
      c.dispose();
    }
  });
  test('alternate screen, mouse capture and hidden mappings cannot retain a stale selection', () async {
    final c = TerminalController(const NativeTerminalBackend());
    try {
      for (final next in [
        frame(alternate: true),
        frame(mouse: true),
        frame(flags: 1024),
        frame(flags: 32),
        frame(revision: 2, text: 'OTHER'),
      ]) {
        c.applyFrame(frame());
        c.select(const Point(0, 0), const Point(4, 0));
        c.applyFrame(next);
        expect(c.selectedText(), isEmpty);
        expect(c.selectionStart, isNull);
      }
    } finally {
      await c.shutdown();
      c.dispose();
    }
  });
  test('a viewport change keeps the selection on its content lines, not its screen rows', () async {
    final c = TerminalController(const NativeTerminalBackend());
    try {
      // Offset 0 shows row-06..row-09; the selection covers row-07.
      c.applyFrame(paged());
      c.select(const Point(0, 1), const Point(5, 1));
      expect(c.selectedText(), 'row-07');
      // Paging two lines into history moves the viewport up: the same text
      // now sits on screen row 3 and the selection follows it there.
      c.applyFrame(paged(offset: 2, revision: 2));
      expect(c.selectionStart, const Point(0, 3));
      expect(c.selectionEnd, const Point(5, 3));
      expect(c.selectedText(), 'row-07');
      // Paged past the top of the viewport the endpoint stays on its content
      // line (off-screen); nothing is highlighted, so nothing is copied,
      // and the selection is not pinned to whatever the screen row shows.
      c.applyFrame(paged(offset: 4, revision: 3));
      expect(c.selectionStart!.y, greaterThanOrEqualTo(4));
      expect(c.selectedText(), isEmpty);
      // Scrolling back brings the same selection back on screen.
      c.applyFrame(paged(offset: 1, revision: 4));
      expect(c.selectedText(), 'row-07');
      // A frame whose content under the remapped selection differs cannot
      // keep it: the text the user selected is gone.
      c.applyFrame(
        paged(
          offset: 2,
          revision: 5,
          content: 2,
          lines: [for (var i = 0; i < 10; i++) i == 7 ? 'CHANGED' : 'row-0$i'],
        ),
      );
      expect(c.selectionStart, isNull);
      // A multi-row selection: the start scrolls off the top while the end
      // stays visible; the copy covers exactly the highlighted rows.
      c.applyFrame(paged(offset: 4, revision: 6, content: 3));
      c.select(const Point(0, 0), const Point(5, 2));
      expect(c.selectedText(), 'row-02\nrow-03\nrow-04');
      c.applyFrame(paged(offset: 2, revision: 7, content: 3));
      expect(c.selectionStart, const Point(0, -2));
      expect(c.selectionEnd, const Point(5, 0));
      expect(c.selectedText(), 'row-04');
    } finally {
      await c.shutdown();
      c.dispose();
    }
  });
  test(
    'the touch shell keeps its rule: a viewport that moved drops the selection',
    () async {
      final c = TerminalController(const NativeTerminalBackend());
      touchShellOverride = true;
      try {
        c.applyFrame(paged());
        c.select(const Point(0, 1), const Point(5, 1));
        expect(c.selectedText(), 'row-07');
        c.applyFrame(paged(offset: 2, revision: 2));
        expect(c.selectionStart, isNull);
        // Output that leaves the viewport alone still keeps it.
        c.applyFrame(paged(offset: 2, revision: 3));
        c.select(const Point(0, 3), const Point(5, 3));
        c.applyFrame(paged(offset: 2, revision: 4, content: 2));
        expect(c.selectedText(), 'row-07');
      } finally {
        touchShellOverride = null;
        await c.shutdown();
        c.dispose();
      }
    },
  );
  test('wheel paging under a held drag extends the selection and the copy matches the highlight', () async {
    final c = TerminalController(const NativeTerminalBackend());
    try {
      // The drag anchors on row-09 col 5 and the pointer rests on the top
      // row (row-06 col 0), as the view's pointer path selects it.
      c.applyFrame(paged());
      c.select(const Point(5, 3), const Point(0, 0));
      expect(c.selectedText(), 'row-06\nrow-07\nrow-08\nrow-09');
      final anchor = c.contentLine(3);
      expect(anchor, 9);
      // Two wheel notches into history: the controller first moves both
      // endpoints onto their content lines (the anchor leaves the screen,
      // the focus stays under the pointer), exactly as for a finished
      // selection...
      c.applyFrame(paged(offset: 2, revision: 2));
      expect(c.selectionStart, const Point(5, 5));
      expect(c.selectionEnd, const Point(0, 2));
      // ...then the view re-applies the anchored drag with the pointer's
      // row: the selection grew by the two lines the wheel paged in.
      c.select(Point(5, c.viewportRow(anchor)), const Point(0, 0));
      expect(c.selectionStart, const Point(5, 5));
      expect(c.selectionEnd, const Point(0, 0));
      expect(c.selectedText(), 'row-04\nrow-05\nrow-06\nrow-07');
      // Paging on to the top of the history keeps extending it.
      c.applyFrame(paged(offset: 6, revision: 3));
      c.select(Point(5, c.viewportRow(anchor)), const Point(0, 0));
      expect(c.selectionStart, const Point(5, 9));
      expect(c.selectedText(), 'row-00\nrow-01\nrow-02\nrow-03');
      // Wheeling back down: the anchor returns to its row and the selection
      // ends at the pointer again — the copy is the highlighted text.
      c.applyFrame(paged(revision: 4, content: 3));
      c.select(Point(5, c.viewportRow(anchor)), const Point(0, 0));
      expect(c.selectedText(), 'row-06\nrow-07\nrow-08\nrow-09');
    } finally {
      await c.shutdown();
      c.dispose();
    }
  });
  test('output that scrolls in leaves a selection on its text, output that rewrites it clears it', () async {
    final c = TerminalController(const NativeTerminalBackend());
    try {
      // Scrolled back two lines, the view stationary while a line scrolls
      // in (offset and history grow together, history not yet full).
      c.applyFrame(paged(offset: 2));
      c.select(const Point(0, 1), const Point(5, 1));
      expect(c.selectedText(), 'row-05');
      c.applyFrame(
        paged(
          offset: 3,
          history: 7,
          output: 1,
          revision: 2,
          content: 2,
          lines: [
            for (var i = 0; i < 11; i++) 'row-${i.toString().padLeft(2, '0')}',
          ],
        ),
      );
      expect(c.selectionStart, const Point(0, 1));
      expect(c.selectedText(), 'row-05');
      // History at its limit: the oldest row falls off while the view stays
      // put, so every retained line's index shifts by one; the selection
      // still identifies its text and keeps its screen row.
      c.applyFrame(
        paged(offset: 2, history: 6, output: 5, revision: 3, content: 3),
      );
      c.select(const Point(0, 1), const Point(5, 1));
      expect(c.selectedText(), 'row-05');
      c.applyFrame(
        paged(
          offset: 3,
          history: 6,
          output: 6,
          revision: 4,
          content: 4,
          lines: [
            for (var i = 1; i <= 10; i++) 'row-${i.toString().padLeft(2, '0')}',
          ],
        ),
      );
      expect(c.selectionStart, const Point(0, 1));
      expect(c.selectedText(), 'row-05');
      // At the live bottom a new line pushes the screen up: the selection
      // moves with its text rather than staying on the screen row.
      c.applyFrame(paged(output: 6, revision: 5, content: 5));
      c.select(const Point(0, 1), const Point(5, 1));
      expect(c.selectedText(), 'row-07');
      c.applyFrame(
        paged(
          history: 7,
          output: 7,
          revision: 6,
          content: 6,
          lines: [
            for (var i = 0; i < 11; i++) 'row-${i.toString().padLeft(2, '0')}',
          ],
        ),
      );
      expect(c.selectionStart, const Point(0, 0));
      expect(c.selectedText(), 'row-07');
      // The same scroll with the selected line rewritten clears it.
      c.applyFrame(
        paged(
          history: 7,
          output: 7,
          revision: 7,
          content: 7,
          lines: [
            for (var i = 0; i < 11; i++)
              i == 7 ? 'REWROTE' : 'row-${i.toString().padLeft(2, '0')}',
          ],
        ),
      );
      expect(c.selectionStart, isNull);
    } finally {
      await c.shutdown();
      c.dispose();
    }
  });
}
