import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Tab runs beyond this count are drawn one cell wide instead of as
/// placeholders. Every placeholder is a render child of the editable and
/// costs layout time on each text change (measured: about 0.7 ms per
/// placeholder per relayout in the test environment), so huge tab-heavy
/// documents keep the pre-existing one-cell rendering rather than stall.
const editorTabPlaceholderCap = 1500;

/// Line index of the document: line starts, the widest line in cells and the
/// tab-run count. Rebuilt only when the text string changes; scrolling, caret
/// moves and status updates reuse it (binary search).
class EditorLines {
  String? _text;
  List<int> _starts = <int>[0];
  int _maxCells = 0, _tabRuns = 0, _tabWidth = 4;
  bool _expanded = true;

  /// Reindexes when [text] is a new string; scrolling and caret moves reuse
  /// it. Tabs expand to [tabWidth] cells unless the document has more tabs
  /// than [editorTabPlaceholderCap] (see [EditorTextController]).
  ///
  /// Line starts come from native `indexOf`; the per-character cell count
  /// (needed only for the no-wrap width) is a separate pass that soft-wrap
  /// mode skips, so a 16 MiB edit does not pay for it.
  void update(String text, {required int tabWidth, bool countCells = false}) {
    if (identical(_text, text) &&
        _tabWidth == tabWidth &&
        (!countCells || _cellsKnown)) {
      return;
    }
    if (identical(_text, text) && _tabWidth == tabWidth && countCells) {
      _countCells(text, tabWidth);
      return;
    }
    _text = text;
    _tabWidth = tabWidth;
    _tabRuns = _countTabRuns(text);
    _expanded = _tabRuns <= editorTabPlaceholderCap;
    final starts = <int>[0];
    var i = text.indexOf('\n');
    while (i >= 0) {
      starts.add(i + 1);
      i = text.indexOf('\n', i + 1);
    }
    _starts = starts;
    _cellsKnown = false;
    _maxCells = 0;
    if (countCells) _countCells(text, tabWidth);
  }

  bool _cellsKnown = false;

  void _countCells(String text, int tabWidth) {
    final expanded = _expanded;
    var cells = 0, maxCells = 0;
    for (var i = 0; i < text.length; i++) {
      final cu = text.codeUnitAt(i);
      if (cu == 0x0a) {
        if (maxCells < cells) maxCells = cells;
        cells = 0;
        continue;
      }
      if (cu == 0x09) {
        cells += expanded ? tabWidth : 1;
        continue;
      }
      if (cu < 0x20) continue; // CR and other controls take no cells
      if (cu < 0x7f) {
        cells += 1;
        continue;
      }
      cells += 2; // upper bound for CJK (1.67 cells) and emoji
      if (cu >= 0xd800 && cu <= 0xdbff && i + 1 < text.length) {
        final next = text.codeUnitAt(i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) i++;
      }
    }
    if (maxCells < cells) maxCells = cells;
    _maxCells = maxCells;
    _cellsKnown = true;
  }

  /// Tab characters, stopping at the cap + 1 so a tab-heavy 16 MiB file is
  /// not walked to the end just to decide. Each tab is one placeholder (a
  /// placeholder stands for exactly one code unit, so consecutive tabs cannot
  /// share one without shifting every offset after them).
  static int _countTabRuns(String text) {
    var tabs = 0;
    var i = text.indexOf('\t');
    while (i >= 0) {
      if (++tabs > editorTabPlaceholderCap) return tabs;
      i = text.indexOf('\t', i + 1);
    }
    return tabs;
  }

  int get count => _starts.length;
  int get maxCells => _maxCells;
  int get tabRuns => _tabRuns;
  bool get tabsExpanded => _expanded;
  List<int> get starts => _starts;

  int startOf(int line) => _starts[line];

  /// End of the line's visible content: before CR or LF.
  int contentEnd(String text, int line) {
    var end = line + 1 < _starts.length ? _starts[line + 1] - 1 : text.length;
    if (end > _starts[line] && text.codeUnitAt(end - 1) == 0x0d) end--;
    return end;
  }

  /// Line containing [offset]; an offset at text length is the last line.
  int lineAt(int offset) {
    final starts = _starts;
    var lo = 0, hi = starts.length - 1;
    while (lo < hi) {
      final mid = (lo + hi + 1) ~/ 2;
      if (starts[mid] <= offset) {
        lo = mid;
      } else {
        hi = mid - 1;
      }
    }
    return lo;
  }
}

class EditorIndentSettings {
  const EditorIndentSettings({this.useTabs = false, this.width = 4});
  final bool useTabs;
  final int width;
  String get unit => useTabs ? '\t' : ' ' * width;
  EditorIndentSettings copyWith({bool? useTabs, int? width}) =>
      EditorIndentSettings(
        useTabs: useTabs ?? this.useTabs,
        width: width ?? this.width,
      );
}

/// Returns [value] with its selection indented or outdented by one unit, or
/// null when nothing changes. Light-editor convention: Tab with a collapsed
/// or single-line selection replaces the selection with one unit; Tab over
/// several lines (and Shift+Tab over any selection) re-indents whole lines
/// and keeps the selection spanning the same text.
TextEditingValue? editorIndentSelection(
  TextEditingValue value,
  EditorLines lines,
  EditorIndentSettings settings, {
  required bool outdent,
}) {
  final text = value.text;
  final selection = value.selection;
  if (!selection.isValid || (text.isEmpty && outdent)) return null;
  final start = math.min(selection.baseOffset, selection.extentOffset),
      end = math.max(selection.baseOffset, selection.extentOffset);
  final first = lines.lineAt(start), last = lines.lineAt(end);
  if (first == last && !outdent) {
    final unit = settings.unit;
    return value.copyWith(
      text: text.replaceRange(start, end, unit),
      selection: TextSelection.collapsed(offset: start + unit.length),
      composing: TextRange.empty,
    );
  }
  // A selection ending at the start of its last line selects nothing there,
  // so Tab leaves that line alone (Shift+Tab still outdents it).
  final lastLine = !outdent && last > first && end == lines.startOf(last)
      ? last - 1
      : last;
  final out = StringBuffer();
  var delta = 0, firstDelta = 0, lastDelta = 0;
  for (var line = first; line <= lastLine; line++) {
    final from = lines.startOf(line), to = lines.contentEnd(text, line);
    final body = text.substring(from, to);
    int change;
    if (outdent) {
      var cut = 0;
      if (body.startsWith('\t')) {
        cut = 1;
      } else {
        while (cut < settings.width &&
            cut < body.length &&
            body.codeUnitAt(cut) == 0x20) {
          cut++;
        }
      }
      out.write(body.substring(cut));
      change = -cut;
    } else {
      out.write(settings.unit);
      out.write(body);
      change = settings.unit.length;
    }
    delta += change;
    if (line == first) firstDelta = change;
    if (line == lastLine) lastDelta = delta;
    // Keep the line break exactly as it was (LF or CRLF).
    if (line + 1 < lines.count) {
      out.write(text.substring(to, lines.startOf(line + 1)));
    }
  }
  final newText =
      '${text.substring(0, lines.startOf(first))}$out${text.substring(lines.startOf(lastLine + 1))}';
  final newStart = start == lines.startOf(first)
      ? start
      : math.max(lines.startOf(first), start + firstDelta);
  // A skipped last line keeps its start, but the offsets before it moved.
  final newEnd = lastLine != last
      ? end + delta
      : end == lines.startOf(last)
      ? end
      : math.max(lines.startOf(last), end + lastDelta);
  return value.copyWith(
    text: newText,
    selection: TextSelection(
      baseOffset: selection.baseOffset == start ? newStart : newEnd,
      extentOffset: selection.extentOffset == start ? newStart : newEnd,
    ),
    composing: TextRange.empty,
  );
}

/// Line ending the document already uses, for Enter on a line that has no
/// predecessor. [setting] is the controller's line-ending choice.
String editorDocumentNewLine(String text, String setting) {
  final n = text.indexOf('\n');
  if (n > 0 && text.codeUnitAt(n - 1) == 0x0d) return '\r\n';
  if (n >= 0) return '\n';
  return setting == 'crlf' ? '\r\n' : '\n';
}

/// Enter inherits the indentation of the line above (only when that line has
/// content, so repeated Enter on a blank indented line does not drift right)
/// and inserts the line ending that line uses, so CRLF files stay CRLF.
///
/// Only a single LF inserted at a collapsed caret counts as Enter. Undo and
/// redo suspend the formatter: a redone newline deletion must restore the
/// exact recorded value, otherwise the framework's undo consistency check
/// fires.
class EditorEnterFormatter extends TextInputFormatter {
  EditorEnterFormatter({
    required this.lines,
    required this.settings,
    required this.defaultNewLine,
  });
  final EditorLines lines;

  /// Reads the live indent unit so a status-bar change applies at once.
  final EditorIndentSettings Function() settings;
  final String Function() defaultNewLine;
  bool _suspended = false;

  void suspendForHistory() {
    _suspended = true;
    // The whole undo/redo chain is synchronous; the next platform edit can
    // only arrive in a later event.
    scheduleMicrotask(() => _suspended = false);
  }

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (_suspended) return newValue;
    final old = oldValue.text, text = newValue.text, caret = oldValue.selection;
    if (!caret.isCollapsed || !newValue.selection.isCollapsed) return newValue;
    if (oldValue.composing.isValid && !oldValue.composing.isCollapsed) {
      return newValue;
    }
    final i = caret.baseOffset;
    if (i < 0 || i > old.length) return newValue;
    if (text.length != old.length + 1 || text.codeUnitAt(i) != 0x0a) {
      return newValue;
    }
    if (text.substring(0, i) != old.substring(0, i) ||
        text.substring(i + 1) != old.substring(i)) {
      return newValue;
    }
    final lineStart = i == 0 ? 0 : old.lastIndexOf('\n', i - 1) + 1;
    var j = lineStart;
    while (j < i && (old.codeUnitAt(j) == 0x20 || old.codeUnitAt(j) == 0x09)) {
      j++;
    }
    final indent = j < i && old.codeUnitAt(j) != 0x0d
        ? old.substring(lineStart, j)
        : '';
    final eol = lineStart >= 2 && old.codeUnitAt(lineStart - 2) == 0x0d
        ? '\r\n'
        : lineStart > 0
        ? '\n'
        : defaultNewLine();
    if (eol == '\n' && indent.isEmpty) return newValue;
    return newValue.copyWith(
      text: '${text.substring(0, i)}$eol$indent${text.substring(i + 1)}',
      selection: TextSelection.collapsed(
        offset: i + eol.length + indent.length,
      ),
      composing: TextRange.empty,
    );
  }
}

const _bracketPairs = {'(': ')', '[': ']', '{': '}'};
const _bracketScanLimit = 50000;

/// Offsets of the bracket pair around [caret]: the bracket at the caret or
/// just before it, and its partner. Null when there is none, or when the
/// partner is farther than 50k characters (unmatched openers in huge files
/// must not cost a full scan per caret move).
(int, int)? editorBracketMatch(String text, int caret) {
  if (text.isEmpty || caret < 0 || caret > text.length) return null;
  for (final i in [caret, caret - 1]) {
    if (i < 0 || i >= text.length) continue;
    final c = text[i];
    final opener = _bracketPairs[c];
    if (opener != null) {
      var depth = 0;
      for (var k = i + 1; k < text.length && k <= i + _bracketScanLimit; k++) {
        final d = text[k];
        if (d == c) {
          depth++;
        } else if (d == opener && --depth < 0) {
          return (i, k);
        }
      }
      continue;
    }
    if (!_bracketPairs.containsValue(c)) continue;
    final String openerChar = _bracketPairs.entries
        .firstWhere((e) => e.value == c)
        .key;
    var depth = 0;
    for (var k = i - 1; k >= 0 && k >= i - _bracketScanLimit; k--) {
      final d = text[k];
      if (d == c) {
        depth++;
      } else if (d == openerChar && --depth < 0) {
        return (k, i);
      }
    }
  }
  return null;
}

bool _isWordUnit(int cu) {
  if (cu <= 0x20 || cu == 0x7f) return false;
  if (cu <= 0x7f) {
    return !(cu >= 0x21 && cu <= 0x2f ||
        cu >= 0x3a && cu <= 0x40 ||
        cu >= 0x5b && cu <= 0x60 ||
        cu >= 0x7b && cu <= 0x7e);
  }
  if (cu >= 0x3000 && cu <= 0x303f) return false; // CJK punctuation
  if (cu >= 0xff00 && cu <= 0xffef) return false; // full-width forms
  return true;
}

String _escapeRegExp(String s) => s.replaceAllMapped(
  RegExp(r'[-[\]{}()*+?.,\\^$|#\s]'),
  (m) => '\\${m.group(0)}',
);

/// Find/replace over the document. Matches are recomputed from scratch on
/// every query, option or text change and capped at [matchCap] (navigation
/// and highlighting work on the first matches; Replace All still covers the
/// whole file). Regex is Dart's backtracking engine; an invalid pattern is
/// reported in [error] rather than thrown.
class EditorSearch extends ChangeNotifier {
  static const matchCap = 2000;
  static final _group = RegExp(r'\$(\$|\d+)');
  String query = '';
  bool caseSensitive = false, wholeWord = false, regex = false;
  final List<TextRange> matches = [];
  final List<RegExpMatch> _raw = [];

  /// Match objects behind [matches], for replacement templates with groups.
  RegExpMatch? rawMatch(int index) =>
      index >= 0 && index < _raw.length ? _raw[index] : null;
  bool truncated = false;
  String? error;
  int current = -1;
  RegExp? _pattern;

  bool get active => query.isNotEmpty && error == null;
  int get count => matches.length;

  void configure({
    String? query,
    bool? caseSensitive,
    bool? wholeWord,
    bool? regex,
  }) {
    this.query = query ?? this.query;
    this.caseSensitive = caseSensitive ?? this.caseSensitive;
    this.wholeWord = wholeWord ?? this.wholeWord;
    this.regex = regex ?? this.regex;
    _pattern = null;
  }

  RegExp? _compile() {
    if (_pattern != null) return _pattern;
    if (query.isEmpty) return null;
    try {
      _pattern = RegExp(
        regex ? query : _escapeRegExp(query),
        caseSensitive: caseSensitive,
      );
      error = null;
    } on FormatException catch (e) {
      error = e.message;
      _pattern = null;
    }
    return _pattern;
  }

  /// Recomputes matches and keeps the current match on the one nearest to
  /// [caret] (the first at or after it, else the last one).
  void refresh(String text, int caret) {
    final pattern = _compile();
    matches.clear();
    _raw.clear();
    truncated = false;
    current = -1;
    if (pattern != null) {
      for (final m in pattern.allMatches(text)) {
        if (matches.length >= matchCap) {
          truncated = true;
          break;
        }
        if (wholeWord && !_wholeWord(text, m.start, m.end)) continue;
        matches.add(TextRange(start: m.start, end: m.end));
        _raw.add(m);
      }
      for (var i = 0; i < matches.length; i++) {
        if (matches[i].start >= caret) {
          current = i;
          break;
        }
      }
      if (current < 0 && matches.isNotEmpty) current = matches.length - 1;
    }
    notifyListeners();
  }

  bool _wholeWord(String text, int start, int end) =>
      (start == 0 || !_isWordUnit(text.codeUnitAt(start - 1))) &&
      (end == text.length || !_isWordUnit(text.codeUnitAt(end)));

  /// Index of the next/previous match relative to the current one.
  int step(bool forward) {
    if (matches.isEmpty) return -1;
    if (current < 0) return forward ? 0 : matches.length - 1;
    return (current + (forward ? 1 : -1)) % matches.length;
  }

  void moveTo(int index) {
    current = index;
    notifyListeners();
  }

  /// Reconciles [selection] with the current match: the next Enter moves to
  /// the next match only once the selection sits on the current one.
  void followSelection(TextSelection selection) {
    if (matches.isEmpty || !selection.isValid) return;
    for (var i = 0; i < matches.length; i++) {
      if (matches[i].start == selection.start &&
          matches[i].end == selection.end) {
        if (current != i) moveTo(i);
        return;
      }
    }
  }

  String replacementFor(Match m, String template) {
    if (!regex) return template;
    return template.replaceAllMapped(_group, (g) {
      final token = g.group(1)!;
      if (token == r'$') return r'$';
      final group = int.tryParse(token);
      return group == null ? g.group(0)! : (m.group(group) ?? '');
    });
  }

  /// Replaces every match in the file (never capped). Returns the new text
  /// and the replacement count.
  (String, int) replaceAll(String text, String template) {
    final pattern = _compile();
    if (pattern == null) return (text, 0);
    final out = StringBuffer();
    var last = 0, count = 0;
    for (final m in pattern.allMatches(text)) {
      if (wholeWord && !_wholeWord(text, m.start, m.end)) continue;
      out.write(text.substring(last, m.start));
      out.write(replacementFor(m, template));
      last = m.end;
      count++;
    }
    if (count == 0) return (text, 0);
    out.write(text.substring(last));
    return ('$out', count);
  }
}

/// View settings of the built-in editor: soft wrap, whitespace marks and the
/// indent unit. Kept for the application session so reopening a file keeps
/// the choices; they are not persisted to the vault.
class EditorPreferences extends ChangeNotifier {
  EditorPreferences({
    this.wrap = true,
    this.showWhitespace = false,
    EditorIndentSettings? indent,
  }) : _indent = indent ?? const EditorIndentSettings();

  static final EditorPreferences instance = EditorPreferences();

  bool wrap;
  bool showWhitespace;
  EditorIndentSettings _indent;
  EditorIndentSettings get indent => _indent;

  set indent(EditorIndentSettings value) {
    if (value.width == _indent.width && value.useTabs == _indent.useTabs) {
      return;
    }
    _indent = value;
    notifyListeners();
  }

  void set({bool? wrap, bool? showWhitespace}) {
    if (wrap != null) this.wrap = wrap;
    if (showWhitespace != null) this.showWhitespace = showWhitespace;
    notifyListeners();
  }
}

/// Text controller of the built-in editor. The text is exactly the file
/// content (tabs stay tabs, so saving and copy/paste are byte-faithful); only
/// the rendered span differs: each run of tabs becomes an inline placeholder
/// [tabWidth] cells wide. Flutter draws '\t' one space wide whatever the font
/// says (measured: tab == space advance for JetBrainsMono, a fallback face
/// and a font that maps U+0009), so without this a tab-indented file shows
/// every level as one space — the "indentation does not line up" report.
class EditorTextController extends TextEditingController {
  int tabWidth = 4;
  double cellWidth = 0;

  /// False when the document has more tab runs than [editorTabPlaceholderCap];
  /// the pane decides this from its line scan before the field builds.
  bool expandTabs = true;

  /// Style the editable last built the span with (the field's merged style).
  TextStyle? get renderedStyle => _style;

  String? _text;
  TextStyle? _style;
  TextRange _composing = TextRange.empty;
  int _tabWidth = 0;
  double _cell = 0;
  TextSpan? _span;

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final text = this.text;
    final composing = withComposing && value.isComposingRangeValid
        ? value.composing
        : TextRange.empty;
    if (identical(_text, text) &&
        _style == style &&
        _composing == composing &&
        _tabWidth == tabWidth &&
        _cell == cellWidth &&
        _span != null) {
      return _span!;
    }
    _text = text;
    _style = style;
    _composing = composing;
    _tabWidth = tabWidth;
    _cell = cellWidth;
    final underline = composing.isValid
        ? (style?.merge(
                const TextStyle(decoration: TextDecoration.underline),
              ) ??
              const TextStyle(decoration: TextDecoration.underline))
        : null;
    final firstTab = expandTabs && cellWidth > 0 ? text.indexOf('\t') : -1;
    if (firstTab < 0) {
      _span = composing.isValid && !composing.isCollapsed
          ? TextSpan(
              style: style,
              children: <InlineSpan>[
                TextSpan(text: text.substring(0, composing.start)),
                TextSpan(
                  style: underline,
                  text: text.substring(composing.start, composing.end),
                ),
                TextSpan(text: text.substring(composing.end)),
              ],
            )
          : TextSpan(style: style, text: text);
      return _span!;
    }
    final children = <InlineSpan>[];
    void segment(int from, int to) {
      if (from >= to) return;
      if (composing.isValid && composing.start < to && composing.end > from) {
        final a = math.max(composing.start, from),
            b = math.min(composing.end, to);
        if (from < a) children.add(TextSpan(text: text.substring(from, a)));
        children.add(TextSpan(style: underline, text: text.substring(a, b)));
        if (b < to) children.add(TextSpan(text: text.substring(b, to)));
      } else {
        children.add(TextSpan(text: text.substring(from, to)));
      }
    }

    var start = 0;
    var i = firstTab;
    final width = cellWidth * tabWidth;
    while (i >= 0) {
      segment(start, i);
      children.add(
        WidgetSpan(
          alignment: PlaceholderAlignment.baseline,
          baseline: TextBaseline.alphabetic,
          child: SizedBox(width: width, height: 0),
        ),
      );
      start = i + 1;
      i = text.indexOf('\t', start);
    }
    segment(start, text.length);
    _span = TextSpan(style: style, children: children);
    return _span!;
  }
}
