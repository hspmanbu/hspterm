import 'package:flutter/material.dart';

import 'editor_text_controller.dart';
import 'file_editor.dart' show editorEncodings;

/// Bottom strip: caret line/column, selection size, indent unit, encoding,
/// line ending, soft wrap and whitespace marks. Items that can change open a
/// popup; the two toggles flip in place. Rebuilt only from the text
/// controller and the preferences, so caret moves never rebuild the dialog.
class FileEditorStatus extends StatefulWidget {
  const FileEditorStatus({
    super.key,
    required this.controller,
    required this.lines,
    required this.preferences,
    required this.encoding,
    required this.lineEnding,
    required this.formatEditable,
    required this.onEncoding,
    required this.onLineEnding,
  });
  final EditorTextController controller;
  final EditorLines lines;
  final EditorPreferences preferences;
  final String encoding, lineEnding;
  final bool formatEditable;
  final ValueChanged<String> onEncoding, onLineEnding;

  static const lineEndings = {
    'preserve': '保留原文',
    'lf': 'LF',
    'crlf': 'CRLF',
    'cr': 'CR',
  };

  /// What Enter inserts: the document's own ending when the setting keeps
  /// the original, else the chosen ending.
  static String eolLabel(String setting, String text) {
    if (setting != 'preserve') return lineEndings[setting] ?? setting;
    final n = text.indexOf('\n');
    if (n > 0 && text.codeUnitAt(n - 1) == 0x0d) return 'CRLF · 保留原文';
    return 'LF · 保留原文';
  }

  @override
  State<FileEditorStatus> createState() => _FileEditorStatusState();
}

class _FileEditorStatusState extends State<FileEditorStatus> {
  final _indentAnchor = GlobalKey(),
      _encodingAnchor = GlobalKey(),
      _eolAnchor = GlobalKey();
  late final Listenable _listenable = Listenable.merge([
    widget.controller,
    widget.preferences,
  ]);

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _listenable,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final controller = widget.controller,
            lines = widget.lines,
            prefs = widget.preferences;
        final text = controller.text;
        lines.update(
          text,
          tabWidth: prefs.indent.width,
          countCells: !prefs.wrap,
        );
        final selection = controller.value.selection;
        final offset = selection.isValid ? selection.extentOffset : 0;
        final line = lines.lineAt(offset),
            column = offset - lines.startOf(line) + 1;
        final selected = selection.isValid && !selection.isCollapsed
            ? selection.end - selection.start
            : 0;
        final indent = prefs.indent;
        final editable = widget.formatEditable;
        return Material(
          key: const ValueKey('editor-status-bar'),
          color: scheme.surfaceContainerHighest.withValues(alpha: .45),
          child: SizedBox(
            height: 24,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _StatusItem(
                    id: 'editor-status-position',
                    label: '行 ${line + 1}，列 $column',
                    tooltip: '当前光标位置',
                  ),
                  if (selected > 0)
                    _StatusItem(
                      id: 'editor-status-selection',
                      label: '已选 $selected 字符',
                    ),
                  _StatusItem(
                    id: 'editor-status-indent',
                    anchor: _indentAnchor,
                    label: indent.useTabs
                        ? '制表符: ${indent.width}'
                        : '空格: ${indent.width}',
                    tooltip: '缩进类型与宽度（Tab 键插入）',
                    onTap: () async {
                      final choice = await _popup<EditorIndentSettings>(
                        _indentAnchor,
                        [
                          for (final useTabs in [false, true])
                            for (final width in const [2, 4, 8])
                              PopupMenuItem(
                                value: EditorIndentSettings(
                                  useTabs: useTabs,
                                  width: width,
                                ),
                                child: _menuLabel(
                                  useTabs ? '制表符 Tab · $width' : '空格 · $width',
                                  indent.useTabs == useTabs &&
                                      indent.width == width,
                                ),
                              ),
                        ],
                      );
                      if (choice != null) prefs.indent = choice;
                    },
                  ),
                  _StatusItem(
                    id: 'editor-status-encoding',
                    anchor: _encodingAnchor,
                    label: editorEncodings[widget.encoding] ?? widget.encoding,
                    tooltip: '文件编码（点击更改）',
                    onTap: editable
                        ? () async {
                            final choice = await _popup<String>(
                              _encodingAnchor,
                              [
                                for (final e in editorEncodings.entries)
                                  PopupMenuItem(
                                    value: e.key,
                                    child: _menuLabel(
                                      e.value,
                                      e.key == widget.encoding,
                                    ),
                                  ),
                              ],
                            );
                            if (choice != null) widget.onEncoding(choice);
                          }
                        : null,
                  ),
                  _StatusItem(
                    id: 'editor-status-eol',
                    anchor: _eolAnchor,
                    label: FileEditorStatus.eolLabel(widget.lineEnding, text),
                    tooltip: '换行符（Enter 按此插入；点击更改）',
                    onTap: editable
                        ? () async {
                            final choice = await _popup<String>(_eolAnchor, [
                              for (final e
                                  in FileEditorStatus.lineEndings.entries)
                                PopupMenuItem(
                                  value: e.key,
                                  child: _menuLabel(
                                    e.value,
                                    e.key == widget.lineEnding,
                                  ),
                                ),
                            ]);
                            if (choice != null) widget.onLineEnding(choice);
                          }
                        : null,
                  ),
                  _StatusItem(
                    id: 'editor-status-wrap',
                    label: prefs.wrap ? '自动换行' : '不自动换行',
                    tooltip: '长行软换行（关闭后水平滚动）',
                    selected: prefs.wrap,
                    onTap: () => prefs.set(wrap: !prefs.wrap),
                  ),
                  _StatusItem(
                    id: 'editor-status-whitespace',
                    label: '空白标记',
                    tooltip: '显示空格与制表符标记',
                    selected: prefs.showWhitespace,
                    onTap: () =>
                        prefs.set(showWhitespace: !prefs.showWhitespace),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _menuLabel(String text, bool checked) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      SizedBox(
        width: 20,
        child: checked ? const Icon(Icons.check, size: 16) : null,
      ),
      Text(text),
    ],
  );

  Future<T?> _popup<T>(GlobalKey anchor, List<PopupMenuEntry<T>> items) {
    final box = anchor.currentContext?.findRenderObject() as RenderBox?;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (box == null || overlay == null) return Future<T?>.value();
    final rect = RelativeRect.fromRect(
      Rect.fromPoints(
        box.localToGlobal(Offset.zero, ancestor: overlay),
        box.localToGlobal(box.size.bottomLeft(Offset.zero), ancestor: overlay),
      ),
      Offset.zero & overlay.size,
    );
    return showMenu<T>(context: context, position: rect, items: items);
  }
}

class _StatusItem extends StatelessWidget {
  const _StatusItem({
    required this.id,
    required this.label,
    this.tooltip = '',
    this.anchor,
    this.selected = false,
    this.onTap,
  });
  final String id, label, tooltip;
  final GlobalKey? anchor;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final child = KeyedSubtree(
      key: anchor,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            color: selected ? scheme.primary : scheme.onSurfaceVariant,
            fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
          ),
        ),
      ),
    );
    final tappable = onTap == null
        ? child
        : InkWell(
            onTap: onTap,
            mouseCursor: SystemMouseCursors.click,
            child: child,
          );
    if (tooltip.isEmpty) {
      return KeyedSubtree(key: ValueKey(id), child: tappable);
    }
    return Tooltip(key: ValueKey(id), message: tooltip, child: tappable);
  }
}
