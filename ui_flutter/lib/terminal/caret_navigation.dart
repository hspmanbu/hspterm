import 'dart:math';

import '../src/rust/api.dart';

const _wrap = 16, _wideTail = 64, _hidden = 256, _wrapSpacer = 1024;
const _nonCharacter = _wideTail | _wrapSpacer;
const _maxRows = 16;
const _maxSteps = 512;

bool _validRow(List<List<RenderCell>> rows, int y) =>
    y >= 0 && y < rows.length && rows[y].isNotEmpty;

bool _wraps(List<RenderCell> row) => row.last.flags & _wrap != 0;

int _snap(List<RenderCell> row, int x) {
  final column = x.clamp(0, row.length - 1);
  return column > 0 && row[column].flags & _wideTail != 0 ? column - 1 : column;
}

int _compare(Point<int> a, Point<int> b) =>
    a.y == b.y ? a.x.compareTo(b.x) : a.y.compareTo(b.y);

bool _rowBlank(List<RenderCell> row) {
  for (final cell in row) {
    if (cell.text.trim().isNotEmpty) return false;
  }
  return true;
}

/// Index of the first row at or after [from] that does not continue the
/// wrapped line (the caret row's run ends there).
int _wrapRunEnd(List<List<RenderCell>> rows, int from) {
  var y = from;
  while (_validRow(rows, y) && _wraps(rows[y])) {
    y++;
  }
  return y;
}

/// Whether a plain click at [click] targets the line editor's current input
/// line, so synthesized caret keys are meaningful for it. The screen alone
/// cannot tell a shell prompt from a program that merely printed one, so
/// every unproved case fails closed: no keys are sent, and programs that
/// never entered raw mode cannot echo them as literal `^[[C` noise.
///
/// An unproved click qualifies when the visible caret shares its row
/// (readline edits one line) and nothing is painted below that row (the
/// input line is the bottom-most content, not a full-screen application).
/// The caret may sit mid-text: after the first positioning click — or any
/// arrow-key walk — it always does, so demanding blank text right of it
/// would allow exactly one click per prompt before the gate sealed itself
/// shut. A [ConfirmedCaretEdit] region proves the clicked span is echoed
/// input and allows crossing its rows. A soft-wrapped input line admits
/// exactly one more unproved walk: forward (the target row below the caret
/// row, reached over the caret row's wrap chain onto the continuation
/// text), because readline traverses a wrapped line one character per
/// pure ArrowRight press (pty-verified against real bash). Backward and
/// hard-break targets stay edit-region-only: a canonical-mode program
/// parks its caret at the end of a wrapped echo, so an upward click would
/// spray literal arrow noise there. [shellProof] is the plain-shell
/// integration proof, or a tmux pane whose foreground command is a shell;
/// a proved line editor is trusted even when the rows below the caret are
/// not blank (background-job output), so it waives the shape check.
/// [chromeBelow] lets terminal chrome (tmux's status line) sit under the
/// input row.
bool caretClickTargetsInputLine(
  List<List<RenderCell>> rows,
  Point<int> cursor,
  Point<int> click, {
  ConfirmedCaretEdit? edit,
  bool shellProof = false,
  bool chromeBelow = false,
}) {
  if (!_validRow(rows, cursor.y) || !_validRow(rows, click.y)) return false;
  final verified =
      edit != null && edit.contains(rows, cursor) && edit.contains(rows, click);
  if (verified) return true;
  // Cross-row walks: the verified edit region anywhere, or one unproved
  // forward walk over the caret row's soft-wrap chain.
  if (click.y != cursor.y) {
    if (click.y < cursor.y) return false;
    for (var y = cursor.y; y < click.y; y++) {
      if (!_validRow(rows, y) || !_wraps(rows[y])) return false;
    }
    // The target row must carry input text: a blank row under a wrapping
    // caret row is the deferred-wrap edge (or plain empty screen), never a
    // walk target — walking it would send keys for the full rows above.
    if (_rowBlank(rows[click.y])) return false;
    if (!chromeBelow && !shellProof) {
      // The wrapped run is the bottom-most content: nothing painted below
      // the input line's last row.
      final end = _wrapRunEnd(rows, click.y);
      for (var y = end + 1; y < rows.length; y++) {
        if (!_rowBlank(rows[y])) return false;
      }
    }
    return true;
  }
  if (!chromeBelow && !shellProof) {
    for (var y = cursor.y + 1; y < rows.length; y++) {
      if (!_rowBlank(rows[y])) return false;
    }
  }
  return true;
}

/// Signed number of horizontal key presses. A soft wrap contributes no key:
/// readline walks one character per pure Left/Right press across wrapped
/// display rows (pty-verified), so the count is the flat character distance
/// over the wrap chain. A hard break contributes one only inside a verified
/// multiline edit. An unproved walk onto an entirely blank final row counts
/// nothing: blank space under a (possibly deferred) wrap is not input text.
int caretDistance(
  List<List<RenderCell>> rows,
  Point<int> cursor,
  Point<int> click, {
  ConfirmedCaretEdit? edit,
}) {
  if (!_validRow(rows, cursor.y) || !_validRow(rows, click.y)) return 0;
  cursor = Point(_snap(rows[cursor.y], cursor.x), cursor.y);
  click = Point(_snap(rows[click.y], click.x), click.y);
  final direction = _compare(click, cursor);
  if (direction == 0) return 0;
  final first = direction > 0 ? cursor : click;
  final last = direction > 0 ? click : cursor;
  if (last.y - first.y >= _maxRows) return 0;
  // Read the optional proof only in the checked branch. In Release AOT, the
  // previous loop could load edit.start.y before checking the proof.
  List<int> editEnds = const [];
  var editStartRow = 0;
  if (edit != null && edit.contains(rows, first) && edit.contains(rows, last)) {
    editEnds = edit.ends;
    editStartRow = edit.start.y;
  }
  final verified = editEnds.isNotEmpty;
  var steps = 0;
  for (var y = first.y; y <= last.y; y++) {
    if (!_validRow(rows, y)) return 0;
    final row = rows[y];
    final start = y == first.y ? first.x : 0;
    var end = y == last.y ? last.x : row.length;
    if (!verified && y == last.y && !_wraps(row)) {
      // A click in the unused tail of the final visual row can land at end
      // of input, but must not send extra keys (which can accept
      // suggestions). The same bound applies to a same-row click: the blank
      // tail of the input line is not a walk target.
      var used = row.length;
      while (used > start &&
          row[used - 1].flags & _nonCharacter == 0 &&
          row[used - 1].text.trim().isEmpty) {
        used--;
      }
      // A cross-row walk onto an entirely blank row targets empty space,
      // never input text: the full rows above it must not become a burst.
      if (last.y != first.y && used == 0) return 0;
      end = min(end, max(used, cursor.y == y ? cursor.x : 0));
    }
    final hardEnd = y < last.y && !_wraps(row);
    var stop = end;
    if (verified) {
      final editEnd = editEnds[y - editStartRow];
      if (hardEnd) {
        stop = editEnd;
      } else if (end > editEnd) {
        return 0;
      }
    } else if (hardEnd) {
      return 0;
    }
    for (var x = start; x < stop; x++) {
      if (row[x].flags & _hidden != 0) return 0;
      if (row[x].flags & _nonCharacter == 0) steps++;
    }
    if (hardEnd) steps++;
    if (steps > _maxSteps) return 0;
  }
  return direction.sign * steps;
}

/// Match a fresh, bracketed multiline paste against the visible grid. Require
/// exact echo at the old caret and an end caret at the expected position.
/// Only cell boundaries are retained after confirmation.
ConfirmedCaretEdit? confirmCaretPaste(
  List<List<RenderCell>> rows,
  Point<int> start,
  Point<int> cursor,
  String text,
) {
  if (cursor.y <= start.y ||
      cursor.y - start.y >= _maxRows ||
      !_validRow(rows, cursor.y) ||
      !_validRow(rows, start.y)) {
    return null;
  }
  final ends = <int>[];
  var offset = 0;
  for (var y = start.y; y <= cursor.y; y++) {
    if (!_validRow(rows, y)) return null;
    final row = rows[y];
    final from = y == start.y ? start.x : 0;
    if (from < 0 || from >= row.length) return null;
    var end = from;
    while (end < row.length && offset < text.length && text[offset] != '\n') {
      final cell = row[end++];
      if (cell.flags & _hidden != 0) return null;
      if (cell.flags & _nonCharacter != 0) continue;
      if (cell.text.isEmpty || !text.startsWith(cell.text, offset)) return null;
      offset += cell.text.length;
    }
    // The rendered caret is after the wide lead and its trailing cell.
    if (end < row.length && row[end].flags & _wideTail != 0) end++;
    final softEnd = _wraps(row);
    if (softEnd && end == row.length - 1 && row[end].flags & _wrapSpacer != 0) {
      end++;
    }
    ends.add(end);
    if (y == cursor.y) {
      if (end != cursor.x || offset != text.length) return null;
    } else if (softEnd) {
      if (end != row.length || offset == text.length || text[offset] == '\n') {
        return null;
      }
      continue;
    } else {
      if (offset == text.length || text[offset] != '\n') return null;
      offset++;
    }
    // Text to the right must be blank. It may otherwise be unrelated output
    // or an existing suffix whose editing boundary we do not know.
    for (var x = end; x < row.length; x++) {
      if (row[x].flags & (_hidden | _nonCharacter) != 0 ||
          row[x].text.trim().isNotEmpty) {
        return null;
      }
    }
  }
  return ConfirmedCaretEdit(
    start,
    cursor,
    ends,
    rows.sublist(start.y, cursor.y + 1),
  );
}

class ConfirmedCaretEdit {
  ConfirmedCaretEdit(this.start, this.end, this.ends, this._rows);
  final Point<int> start, end;
  final List<int> ends;
  final List<List<RenderCell>> _rows;

  bool isCurrent(List<List<RenderCell>> rows) {
    if (end.y >= rows.length) return false;
    for (var i = 0; i < _rows.length; i++) {
      if (!identical(rows[start.y + i], _rows[i])) return false;
    }
    return true;
  }

  bool contains(List<List<RenderCell>> rows, Point<int> point) =>
      point.y >= start.y &&
      point.y <= end.y &&
      (point.y != start.y || point.x >= start.x) &&
      point.x <= ends[point.y - start.y] &&
      isCurrent(rows);
}
