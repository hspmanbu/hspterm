import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../platform/touch_shell.dart';
import '../terminal/editor_style.dart';
import 'editor_text_controller.dart';

/// Horizontal padding of the text field; the no-wrap width and the overlays
/// agree with it.
const editorPad = 10.0;

/// Scroll behavior without the framework scrollbar: the pane draws its own so
/// the vertical thumb stays at the viewport edge while the text scrolls
/// sideways in no-wrap mode.
class _NoScrollbarBehaviour extends MaterialScrollBehavior {
  const _NoScrollbarBehaviour();
  @override
  Widget buildScrollbar(
    BuildContext context,
    Widget child,
    ScrollableDetails details,
  ) => child;
}

class _Colors {
  const _Colors(
    this.paper,
    this.gutter,
    this.divider,
    this.line,
    this.number,
    this.currentNumber,
    this.match,
    this.currentMatch,
    this.matchBorder,
    this.bracketFill,
    this.bracket,
    this.mark,
  );
  final Color paper,
      gutter,
      divider,
      line,
      number,
      currentNumber,
      match,
      currentMatch,
      matchBorder,
      bracketFill,
      bracket,
      mark;

  factory _Colors.of(BuildContext context) {
    final theme = Theme.of(context), scheme = theme.colorScheme;
    final light = theme.brightness == Brightness.light;
    final paper = Color.alphaBlend(
      Colors.white.withValues(alpha: light ? .3 : .035),
      scheme.surface,
    );
    return _Colors(
      paper,
      Color.alphaBlend(
        scheme.onSurface.withValues(alpha: light ? .035 : .06),
        paper,
      ),
      theme.dividerColor,
      scheme.primary.withValues(alpha: light ? .1 : .14),
      scheme.onSurfaceVariant,
      scheme.primary,
      scheme.tertiary.withValues(alpha: light ? .38 : .3),
      scheme.tertiary.withValues(alpha: .55),
      scheme.onSurface.withValues(alpha: .35),
      scheme.primary.withValues(alpha: .12),
      scheme.primary,
      scheme.onSurfaceVariant.withValues(alpha: .55),
    );
  }
}

/// The editing surface of the built-in editor: a fixed line-number gutter,
/// the current-line band, search/bracket/whitespace overlays around one
/// [TextField], soft wrap with horizontal scrolling when off, Tab/Shift+Tab
/// re-indentation and auto-indent on Enter. Overlays are painted from the
/// caret geometry of the visible logical lines only, so the per-frame cost
/// does not grow with the document; the line index is rebuilt only when the
/// text string changes.
class FileEditorPane extends StatefulWidget {
  const FileEditorPane({
    super.key,
    required this.controller,
    required this.focus,
    required this.preferences,
    required this.search,
    required this.undo,
    required this.newLine,
    required this.enabled,
    required this.readOnly,
    required this.autofocus,
    required this.style,
  });
  final EditorTextController controller;
  final FocusNode focus;
  final EditorPreferences preferences;
  final EditorSearch search;
  final UndoHistoryController undo;

  /// Line ending to use on a first line that has no predecessor.
  final String Function() newLine;
  final bool enabled, readOnly, autofocus;
  final TextStyle style;

  @override
  State<FileEditorPane> createState() => FileEditorPaneState();
}

class FileEditorPaneState extends State<FileEditorPane> {
  final _scroll = ScrollController();
  final _hScroll = ScrollController();
  final _lines = EditorLines();
  final _field = GlobalKey();
  final _layout = ValueNotifier<int>(0);
  late final _enter = EditorEnterFormatter(
    lines: _lines,
    settings: () => widget.preferences.indent,
    defaultNewLine: () => widget.newLine(),
  );
  late final Listenable _repaint = Listenable.merge([
    widget.controller,
    _scroll,
    _hScroll,
    _layout,
    widget.search,
    widget.preferences,
  ]);
  double _cell = 14;
  TextStyle? _cellStyle;
  TextScaler? _cellScaler;

  /// Visible logical lines painted by the gutter in the last frame.
  @visibleForTesting
  int firstVisibleLine = -1, lastVisibleLine = -1;

  EditorLines get lines => _lines;
  double get cellWidth => _cell;
  ScrollController get scroll => _scroll;

  @override
  void initState() {
    super.initState();
    // EditableText uses this external node without touching its key handler,
    // so Tab is seen here before the text-editing shortcuts swallow it.
    widget.focus.onKeyEvent = _onKey;
    widget.undo.onUndo.addListener(_suspendEnterFormatter);
    widget.undo.onRedo.addListener(_suspendEnterFormatter);
    // Text changes do not rebuild the dialog (the controller only announces
    // dirty/persisted flips), so the index is kept current here instead.
    widget.controller.addListener(_syncLines);
    _syncLines();
  }

  void _suspendEnterFormatter() => _enter.suspendForHistory();

  /// Reindexes when the text changed and decides tab expansion before the
  /// field builds its span. Cheap (identity check) when nothing changed.
  void _syncLines() {
    final width = widget.preferences.indent.width;
    _lines.update(
      widget.controller.text,
      tabWidth: width,
      countCells: !widget.preferences.wrap,
    );
    widget.controller.expandTabs = _lines.tabsExpanded;
    widget.controller.tabWidth = width;
    widget.controller.cellWidth = _cell;
  }

  @override
  void dispose() {
    widget.controller.removeListener(_syncLines);
    widget.focus.onKeyEvent = null;
    widget.undo.onUndo.removeListener(_suspendEnterFormatter);
    widget.undo.onRedo.removeListener(_suspendEnterFormatter);
    _layout.dispose();
    _scroll.dispose();
    _hScroll.dispose();
    super.dispose();
  }

  RenderEditable? _render() {
    EditableTextState? result;
    void visit(Element element) {
      if (element is StatefulElement && element.state is EditableTextState) {
        result = element.state as EditableTextState;
      } else {
        element.visitChildren(visit);
      }
    }

    _field.currentContext?.visitChildElements(visit);
    return result?.renderEditable;
  }

  bool get _editable => widget.enabled && !widget.readOnly;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final hardware = HardwareKeyboard.instance;
    if (hardware.isControlPressed ||
        hardware.isAltPressed ||
        hardware.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.tab) {
      return indent(outdent: hardware.isShiftPressed)
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.home) {
      // No auto-repeat: holding Home must not toggle between the first
      // non-blank character and column 0.
      if (event is KeyRepeatEvent) return KeyEventResult.ignored;
      return _home(isShiftPressed: hardware.isShiftPressed);
    }
    return KeyEventResult.ignored;
  }

  /// Light-editor Home: to the first non-blank character of the line, then to
  /// column 0 on the next press (Shift keeps the selection anchor).
  KeyEventResult _home({required bool isShiftPressed}) {
    final value = widget.controller.value;
    final selection = value.selection;
    if (!selection.isValid || !_editable) return KeyEventResult.ignored;
    _syncLines();
    final text = widget.controller.text;
    final caret = selection.extentOffset, line = _lines.lineAt(caret);
    final start = _lines.startOf(line), end = _lines.contentEnd(text, line);
    var firstText = start;
    while (firstText < end &&
        (text.codeUnitAt(firstText) == 0x20 ||
            text.codeUnitAt(firstText) == 0x09)) {
      firstText++;
    }
    final target = caret > firstText
        ? firstText
        : (caret == firstText ? start : firstText);
    widget.controller.selection = isShiftPressed
        ? TextSelection(baseOffset: selection.baseOffset, extentOffset: target)
        : TextSelection.collapsed(offset: target);
    return KeyEventResult.handled;
  }

  /// Scrolls [offset] into view without taking focus (find-bar navigation).
  void reveal(int offset) {
    EditableTextState? result;
    void visit(Element element) {
      if (element is StatefulElement && element.state is EditableTextState) {
        result = element.state as EditableTextState;
      } else {
        element.visitChildren(visit);
      }
    }

    _field.currentContext?.visitChildElements(visit);
    result?.bringIntoView(TextPosition(offset: offset));
  }

  /// Tab (or Shift+Tab with [outdent]) for the keyboard and the touch strip.
  /// Returns whether the text changed.
  bool indent({bool outdent = false}) {
    if (!_editable) return false;
    _syncLines();
    final value = widget.controller.value;
    if (value.composing.isValid && !value.composing.isCollapsed) return false;
    final next = editorIndentSelection(
      value,
      _lines,
      widget.preferences.indent,
      outdent: outdent,
    );
    if (next == null) return false;
    widget.controller.value = next;
    return true;
  }

  String? _visibleText;
  double _visibleScroll = double.nan;
  Size? _visibleSize;
  _Visible? _visibleCache;

  /// Visible lines for this frame, recomputed only when the text, the scroll
  /// offset or the viewport changed. No-wrap mode places lines arithmetically
  /// (one row per line); soft wrap binary-searches the caret geometry.
  _Visible _visible(RenderEditable render, _Geometry geometry) {
    final text = widget.controller.text;
    final offset = _scroll.hasClients ? _scroll.offset : 0.0;
    final size = render.size;
    final cached = _visibleCache;
    if (cached != null &&
        identical(_visibleText, text) &&
        _visibleScroll == offset &&
        _visibleSize == size) {
      return cached;
    }
    final starts = _lines.starts, lineHeight = render.preferredLineHeight;
    int first, last;
    List<double> tops;
    if (!widget.preferences.wrap) {
      first = math.max(0, ((offset - lineHeight) / lineHeight).floor() + 1);
      if (first > starts.length) first = starts.length;
      last = math.min(
        starts.length,
        ((size.height + offset) / lineHeight).ceil(),
      );
      tops = [for (var i = first; i < last; i++) i * lineHeight - offset];
    } else {
      var lo = 0, hi = starts.length;
      while (lo < hi) {
        final mid = (lo + hi) ~/ 2;
        if (render.getLocalRectForCaret(TextPosition(offset: starts[mid])).top +
                lineHeight <
            0) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      first = lo;
      final list = <double>[];
      var i = first;
      while (i < starts.length) {
        final top = render
            .getLocalRectForCaret(TextPosition(offset: starts[i]))
            .top;
        if (top > size.height) break;
        list.add(top);
        i++;
      }
      last = i;
      tops = list;
    }
    _visibleText = text;
    _visibleScroll = offset;
    _visibleSize = size;
    return _visibleCache = _Visible(first, last, tops);
  }

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    if (_cellStyle != widget.style || _cellScaler != scaler) {
      _cellStyle = widget.style;
      _cellScaler = scaler;
      _cell = editorCellWidth(widget.style, scaler);
    }
    final controller = widget.controller, prefs = widget.preferences;
    // The line scan decides tab expansion before the field builds its span.
    _syncLines();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _layout.value++;
    });
    final touch = touchShell;
    final theme = Theme.of(context);
    final colors = _Colors.of(context);
    final geometry = _Geometry(this);
    final strut = StrutStyle.fromTextStyle(
      widget.style,
      forceStrutHeight: true,
    );
    final field = ScrollConfiguration(
      behavior: const _NoScrollbarBehaviour(),
      child: TextField(
        key: const ValueKey('editor-content'),
        controller: controller,
        focusNode: widget.focus,
        scrollController: _scroll,
        undoController: widget.undo,
        inputFormatters: [_enter],
        enabled: widget.enabled,
        readOnly: widget.readOnly,
        // Android opens the file for reading first: the keyboard comes on
        // tap, editing and saving back stay.
        autofocus: widget.autofocus,
        expands: true,
        minLines: null,
        maxLines: null,
        textAlignVertical: TextAlignVertical.top,
        keyboardType: TextInputType.multiline,
        textInputAction: TextInputAction.newline,
        autocorrect: false,
        // No enableSuggestions:false here: Android maps it to the visible-
        // password input type and the system 安全键盘 takes over (see
        // terminalInputConfiguration).
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
        style: widget.style,
        strutStyle: strut,
        selectionHeightStyle: ui.BoxHeightStyle.max,
        selectionWidthStyle: ui.BoxWidthStyle.max,
        decoration: const InputDecoration(
          isDense: true,
          border: InputBorder.none,
          contentPadding: EdgeInsets.symmetric(
            horizontal: editorPad,
            vertical: 8,
          ),
        ),
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final digits = _lines.count.toString().length;
        final gutter = math.max(44.0, digits * _cell + 20);
        final viewport = math.max(0.0, constraints.maxWidth - gutter);
        // One extra pixel per cell: the test font and some fallback faces are
        // a fraction wider than the measured cell, and a wrap here would put
        // the no-wrap field back onto a second row.
        final contentWidth = prefs.wrap
            ? viewport
            : math.max(
                viewport,
                _lines.maxCells * (_cell + 1) + editorPad * 2 + 2,
              );
        Widget paper = Stack(
          fit: StackFit.expand,
          children: [
            Positioned.fill(
              child: CustomPaint(
                key: const ValueKey('editor-paper'),
                painter: _PaperPainter(context, geometry, colors, _repaint),
              ),
            ),
            KeyedSubtree(key: _field, child: field),
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  key: const ValueKey('editor-marks'),
                  painter: _MarksPainter(context, geometry, colors, _repaint),
                ),
              ),
            ),
          ],
        );
        if (!prefs.wrap) {
          paper = ScrollConfiguration(
            behavior: const _NoScrollbarBehaviour(),
            child: Scrollbar(
              key: const ValueKey('editor-horizontal-scrollbar'),
              controller: _hScroll,
              thumbVisibility: !touch,
              interactive: true,
              notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
              child: SingleChildScrollView(
                controller: _hScroll,
                scrollDirection: Axis.horizontal,
                child: SizedBox(width: contentWidth, child: paper),
              ),
            ),
          );
        }
        final selection = Color.alphaBlend(
          theme.textSelectionTheme.selectionColor ??
              theme.colorScheme.primary.withValues(alpha: .3),
          colors.paper,
        );
        return Scrollbar(
          controller: _scroll,
          thumbVisibility: !touch,
          interactive: true,
          notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: gutter,
                child: CustomPaint(
                  key: const ValueKey('editor-line-numbers'),
                  painter: _GutterPainter(context, geometry, colors, _repaint),
                ),
              ),
              Expanded(
                child: TextSelectionTheme(
                  data: theme.textSelectionTheme.copyWith(
                    selectionColor: selection,
                  ),
                  child: paper,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// The logical lines a frame can show, with their tops in the editable's
/// coordinates (scroll applied). Computed once per text/scroll/size change
/// and shared by the three painters, so a frame costs one binary search plus
/// the visible lines instead of three times that.
class _Visible {
  _Visible(this.first, this.last, this.tops);
  final int first, last; // [first, last) in line numbers
  final List<double> tops; // tops[i - first] for i in [first, last]
}

/// Caret geometry of the visible logical lines, converted into the coordinate
/// space of whichever box paints.
class _Geometry {
  _Geometry(this.state);
  final FileEditorPaneState state;

  RenderEditable? get render => state._render();
  EditorLines get lines => state.lines;
  EditorTextController get controller => state.widget.controller;
  EditorSearch get search => state.widget.search;
  EditorPreferences get prefs => state.widget.preferences;

  Rect caret(RenderBox box, RenderEditable render, int offset) {
    final r = render.getLocalRectForCaret(TextPosition(offset: offset));
    return box.globalToLocal(render.localToGlobal(r.topLeft)) & r.size;
  }

  /// Vertical offset of the editable inside [box]: the gutter and the paper
  /// sit in different subtrees of one row, so this is one conversion.
  double deltaY(RenderBox box, RenderEditable render) =>
      box.globalToLocal(render.localToGlobal(Offset.zero)).dy;

  _Visible visible(RenderEditable render) => state._visible(render, this);
}

class _GutterPainter extends CustomPainter {
  _GutterPainter(this.context, this.geometry, this.colors, Listenable repaint)
    : super(repaint: repaint);
  final BuildContext context;
  final _Geometry geometry;
  final _Colors colors;

  @override
  void paint(Canvas canvas, Size size) {
    geometry.state._syncLines();
    final render = geometry.render;
    final box = context.findRenderObject() as RenderBox?;
    if (render == null || box == null || !render.hasSize || !box.hasSize) {
      return;
    }
    canvas.drawRect(Offset.zero & size, Paint()..color = colors.gutter);
    final visible = geometry.visible(render);
    geometry.state.firstVisibleLine = visible.first;
    geometry.state.lastVisibleLine = visible.last;
    final dy = geometry.deltaY(box, render);
    final lineHeight = render.preferredLineHeight;
    final selection = geometry.controller.value.selection;
    final current = selection.isValid
        ? geometry.lines.lineAt(selection.extentOffset)
        : 0;
    final style = geometry.state.widget.style.copyWith(color: colors.number);
    final currentStyle = geometry.state.widget.style.copyWith(
      color: colors.currentNumber,
    );
    final band = Paint()..color = colors.line;
    final label = TextPainter(
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    );
    try {
      for (var i = visible.first; i < visible.last; i++) {
        final top = visible.tops[i - visible.first] + dy;
        if (i == current) {
          canvas.drawRect(Rect.fromLTWH(0, top, size.width, lineHeight), band);
        }
        label.text = TextSpan(
          text: '${i + 1}',
          style: i == current ? currentStyle : style,
        );
        label.layout();
        label.paint(
          canvas,
          Offset(
            size.width - 8 - label.width,
            top + (lineHeight - label.height) / 2,
          ),
        );
      }
    } finally {
      label.dispose();
    }
    canvas.drawRect(
      Rect.fromLTWH(size.width - 1, 0, 1, size.height),
      Paint()..color = colors.divider,
    );
  }

  @override
  bool shouldRepaint(covariant _GutterPainter oldDelegate) => true;
}

/// Behind the text: paper colour, current-line band and search matches.
class _PaperPainter extends CustomPainter {
  _PaperPainter(this.context, this.geometry, this.colors, Listenable repaint)
    : super(repaint: repaint);
  final BuildContext context;
  final _Geometry geometry;
  final _Colors colors;

  @override
  void paint(Canvas canvas, Size size) {
    geometry.state._syncLines();
    final render = geometry.render;
    final box = context.findRenderObject() as RenderBox?;
    if (render == null || box == null || !render.hasSize || !box.hasSize) {
      return;
    }
    canvas.drawRect(Offset.zero & size, Paint()..color = colors.paper);
    final visible = geometry.visible(render);
    final dy = geometry.deltaY(box, render);
    final lineHeight = render.preferredLineHeight;
    final selection = geometry.controller.value.selection;
    final current = selection.isValid
        ? geometry.lines.lineAt(selection.extentOffset)
        : 0;
    if (current >= visible.first && current < visible.last) {
      final top = visible.tops[current - visible.first] + dy;
      // A wrapped line covers several rows: its bottom is the next line's
      // top, else the end of its last row.
      final double bottom;
      if (current + 1 < visible.last) {
        bottom = visible.tops[current + 1 - visible.first] + dy;
      } else if (current + 1 < geometry.lines.count) {
        bottom = geometry
            .caret(
              box,
              render,
              geometry.lines.contentEnd(geometry.controller.text, current),
            )
            .bottom;
      } else {
        bottom = top + lineHeight;
      }
      canvas.drawRect(
        Rect.fromLTRB(0, top, size.width, math.max(bottom, top + lineHeight)),
        Paint()..color = colors.line,
      );
    }
    final search = geometry.search;
    if (!search.active || search.matches.isEmpty) return;
    final starts = geometry.lines.starts;
    final from = starts[visible.first];
    final to = visible.last < starts.length
        ? starts[visible.last]
        : geometry.controller.text.length;
    for (var i = 0; i < search.matches.length; i++) {
      final m = search.matches[i];
      if (m.end < from || m.start > to) continue;
      for (final textBox in render.getBoxesForSelection(
        TextSelection(baseOffset: m.start, extentOffset: m.end),
      )) {
        final r = textBox.toRect();
        final rect =
            box.globalToLocal(render.localToGlobal(r.topLeft)) & r.size;
        canvas.drawRect(
          rect,
          Paint()
            ..color = i == search.current ? colors.currentMatch : colors.match,
        );
        if (i == search.current) {
          canvas.drawRect(
            rect.inflate(.5),
            Paint()
              ..style = PaintingStyle.stroke
              ..strokeWidth = 1
              ..color = colors.matchBorder,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _PaperPainter oldDelegate) => true;
}

/// Above the text: bracket pair outline and whitespace marks (middle dot for
/// spaces, arrow for tabs). Marks come from a per-line layout of the visible
/// text with the same style, placeholders and width as the field, so their
/// cost is independent of the document size.
class _MarksPainter extends CustomPainter {
  _MarksPainter(this.context, this.geometry, this.colors, Listenable repaint)
    : super(repaint: repaint);
  final BuildContext context;
  final _Geometry geometry;
  final _Colors colors;

  @override
  void paint(Canvas canvas, Size size) {
    geometry.state._syncLines();
    final render = geometry.render;
    final box = context.findRenderObject() as RenderBox?;
    if (render == null || box == null || !render.hasSize || !box.hasSize) {
      return;
    }
    final controller = geometry.controller;
    final text = controller.text;
    final selection = controller.value.selection;
    if (selection.isValid && selection.isCollapsed && text.isNotEmpty) {
      final pair = editorBracketMatch(text, selection.extentOffset);
      if (pair != null) {
        final outline = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.5
          ..color = colors.bracket;
        final fill = Paint()..color = colors.bracketFill;
        for (final offset in [pair.$1, pair.$2]) {
          for (final textBox in render.getBoxesForSelection(
            TextSelection(baseOffset: offset, extentOffset: offset + 1),
          )) {
            final r = textBox.toRect();
            final rect =
                box.globalToLocal(render.localToGlobal(r.topLeft)) & r.size;
            final shape = RRect.fromRectAndRadius(
              rect.inflate(1),
              const Radius.circular(2),
            );
            canvas.drawRRect(shape, fill);
            canvas.drawRRect(shape, outline);
          }
        }
      }
    }
    if (!geometry.prefs.showWhitespace) return;
    final visible = geometry.visible(render);
    final dy = geometry.deltaY(box, render);
    final starts = geometry.lines.starts;
    final state = geometry.state;
    final style = controller.renderedStyle ?? state.widget.style;
    final scaler = MediaQuery.textScalerOf(context);
    final cell = state.cellWidth;
    final tabWidth = geometry.prefs.indent.width;
    final expanded = controller.expandTabs;
    final lineHeight = render.preferredLineHeight;
    final dot = Paint()..color = colors.mark;
    final arrow = TextPainter(
      text: TextSpan(
        text: '→',
        style: style.copyWith(
          color: colors.mark,
          fontSize: (style.fontSize ?? 14) * .8,
        ),
      ),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
    )..layout();
    final arrowOffset = Offset(0, (lineHeight - arrow.height) / 2);
    final line = TextPainter(
      textDirection: TextDirection.ltr,
      textScaler: scaler,
    );
    try {
      for (var i = visible.first; i < visible.last; i++) {
        final from = starts[i], to = geometry.lines.contentEnd(text, i);
        var spaces = false, tabs = false;
        for (var k = from; k < to; k++) {
          final cu = text.codeUnitAt(k);
          if (cu == 0x20) spaces = true;
          if (cu == 0x09) tabs = true;
        }
        if (!spaces && !tabs) continue;
        final lineText = text.substring(from, to);
        if (expanded && tabs) {
          // One placeholder per tab, exactly as the field renders it.
          final children = <InlineSpan>[];
          final sizes = <PlaceholderDimensions>[];
          var start = 0;
          var j = lineText.indexOf('\t');
          while (j >= 0) {
            if (j > start) {
              children.add(TextSpan(text: lineText.substring(start, j)));
            }
            sizes.add(
              PlaceholderDimensions(
                size: Size(cell * tabWidth, 0),
                alignment: PlaceholderAlignment.baseline,
                baseline: TextBaseline.alphabetic,
              ),
            );
            children.add(
              WidgetSpan(
                alignment: PlaceholderAlignment.baseline,
                baseline: TextBaseline.alphabetic,
                child: SizedBox(width: cell * tabWidth, height: 0),
              ),
            );
            start = j + 1;
            j = lineText.indexOf('\t', start);
          }
          if (start < lineText.length) {
            children.add(TextSpan(text: lineText.substring(start)));
          }
          line.text = TextSpan(style: style, children: children);
          line.setPlaceholderDimensions(sizes);
        } else {
          line.text = TextSpan(style: style, text: lineText);
          line.setPlaceholderDimensions(const []);
        }
        line.layout(maxWidth: render.size.width);
        // x = 0 is the paragraph's left edge; caret(before a tab) is reported
        // at the tab's end by the engine, so only y is taken from geometry.
        final origin = Offset(0, visible.tops[i - visible.first] + dy);
        for (var k = from; k < to; k++) {
          final cu = text.codeUnitAt(k);
          if (cu != 0x20 && cu != 0x09) continue;
          final offset =
              origin +
              line.getOffsetForCaret(TextPosition(offset: k - from), Rect.zero);
          if (cu == 0x20) {
            canvas.drawCircle(
              offset + Offset(cell / 2, lineHeight * .72),
              1.1,
              dot,
            );
          } else {
            arrow.paint(canvas, offset + arrowOffset);
          }
        }
      }
    } finally {
      line.dispose();
      arrow.dispose();
    }
  }

  @override
  bool shouldRepaint(covariant _MarksPainter oldDelegate) => true;
}
