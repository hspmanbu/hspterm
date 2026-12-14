import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'editor_text_controller.dart';

/// Find/replace strip above the text (Ctrl+F / Ctrl+H, or 查找 on the touch
/// strip). Enter / Shift+Enter step through matches; Esc returns to the
/// editor. The query preselects the editor's single-line selection. Edits
/// go through the text controller, so they are ordinary undoable changes.
class FileEditorFindBar extends StatefulWidget {
  const FileEditorFindBar({
    super.key,
    required this.controller,
    required this.search,
    required this.editorFocus,
    required this.replaceVisible,
    required this.canReplace,
    required this.onClose,
    required this.onReveal,
    this.autofocus = true,
  });
  final EditorTextController controller;
  final EditorSearch search;
  final FocusNode editorFocus;
  final bool replaceVisible, canReplace, autofocus;

  /// Scrolls the editor to an offset; the editor itself does not take focus.
  final ValueChanged<int> onReveal;
  final VoidCallback onClose;

  @override
  State<FileEditorFindBar> createState() => _FileEditorFindBarState();
}

class _FileEditorFindBarState extends State<FileEditorFindBar> {
  final _query = TextEditingController();
  final _replacement = TextEditingController();
  final _queryFocus = FocusNode(debugLabel: 'editor-find'),
      _replaceFocus = FocusNode(debugLabel: 'editor-replace');
  late bool _showReplace = widget.replaceVisible;

  @override
  void initState() {
    super.initState();
    _queryFocus.onKeyEvent = _onQueryKey;
    _replaceFocus.onKeyEvent = _onQueryKey;
    final selection = widget.controller.value.selection;
    if (selection.isValid && !selection.isCollapsed) {
      final selected = widget.controller.text.substring(
        selection.start,
        selection.end,
      );
      if (!selected.contains('\n')) _query.text = selected;
    }
    widget.search.configure(query: _query.text);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _refresh(anchor: selection.isValid ? selection.start : 0);
      if (widget.autofocus) {
        _queryFocus.requestFocus();
        _query.selection = TextSelection(
          baseOffset: 0,
          extentOffset: _query.text.length,
        );
      }
    });
  }

  @override
  void didUpdateWidget(covariant FileEditorFindBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Ctrl+H on an open bar reveals the replace row.
    if (widget.replaceVisible && !_showReplace) {
      setState(() => _showReplace = true);
    }
  }

  @override
  void dispose() {
    _queryFocus.onKeyEvent = null;
    _replaceFocus.onKeyEvent = null;
    _query.dispose();
    _replacement.dispose();
    _queryFocus.dispose();
    _replaceFocus.dispose();
    super.dispose();
  }

  /// Anchor for the next search: an explicit offset, else the start of the
  /// current match (so a query change keeps the neighbourhood), else the caret.
  void _refresh({int? anchor}) {
    final search = widget.search;
    final selection = widget.controller.value.selection;
    final caret =
        anchor ??
        (search.current >= 0 && search.current < search.matches.length
            ? search.matches[search.current].start
            : selection.isValid
            ? selection.extentOffset
            : 0);
    search.refresh(widget.controller.text, caret);
    // A query or option change selects the nearest match and shows it, as
    // light editors do; the editor itself keeps no focus.
    final index = search.current;
    if (index >= 0 && index < search.matches.length) {
      final m = search.matches[index];
      widget.controller.selection = TextSelection(
        baseOffset: m.start,
        extentOffset: m.end,
      );
      widget.onReveal(m.start);
    }
  }

  KeyEventResult _onQueryKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      widget.onClose();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      if (node == _replaceFocus) {
        _replace(all: false);
      } else {
        _step(forward: !HardwareKeyboard.instance.isShiftPressed);
      }
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  void _step({required bool forward}) {
    final search = widget.search;
    if (search.matches.isEmpty) return;
    _select(search.step(forward));
  }

  void _select(int index) {
    final search = widget.search;
    if (index < 0 || index >= search.matches.length) return;
    final m = search.matches[index];
    search.moveTo(index);
    widget.controller.selection = TextSelection(
      baseOffset: m.start,
      extentOffset: m.end,
    );
    widget.onReveal(m.start);
  }

  void _onQueryChanged(String value) {
    widget.search.configure(query: value);
    _refresh();
  }

  void _toggle({bool? caseSensitive, bool? wholeWord, bool? regex}) {
    widget.search.configure(
      caseSensitive: caseSensitive,
      wholeWord: wholeWord,
      regex: regex,
    );
    _refresh();
  }

  /// Replace replaces the current match once it is the selection; the first
  /// press on an unselected match only selects it. The caret is anchored
  /// after the replacement so a replacement that matches the query is not
  /// found again.
  void _replace({required bool all}) {
    final search = widget.search, controller = widget.controller;
    final text = controller.text, selection = controller.value.selection;
    if (all) {
      final (next, count) = search.replaceAll(text, _replacement.text);
      if (count == 0) return;
      controller.value = TextEditingValue(
        text: next,
        selection: const TextSelection.collapsed(offset: 0),
      );
      search.refresh(next, 0);
      return;
    }
    final index = search.current;
    final m = index >= 0 && index < search.matches.length
        ? search.matches[index]
        : null;
    if (m == null) return;
    if (!(selection.isValid &&
        selection.start == m.start &&
        selection.end == m.end)) {
      _select(index);
      return;
    }
    final raw = search.rawMatch(index);
    final replacement = raw == null
        ? _replacement.text
        : search.replacementFor(raw, _replacement.text);
    final next = text.replaceRange(m.start, m.end, replacement);
    controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: m.start + replacement.length),
    );
    widget.onReveal(m.start);
    search.refresh(next, m.start + replacement.length);
  }

  Widget _toggleButton(
    String key,
    String label,
    bool selected,
    String tooltip,
    VoidCallback onTap,
  ) => IconButton(
    key: ValueKey(key),
    tooltip: tooltip,
    isSelected: selected,
    onPressed: onTap,
    visualDensity: VisualDensity.compact,
    icon: Text(
      label,
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: selected
            ? Theme.of(context).colorScheme.onSecondaryContainer
            : Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context), scheme = theme.colorScheme;
    final search = widget.search;
    final fieldStyle = theme.textTheme.bodyMedium?.copyWith(
      fontFamily: 'JetBrainsMono',
      fontSize: 13,
      height: 1.3,
    );
    final decoration = InputDecoration(
      isDense: true,
      filled: false,
      border: const OutlineInputBorder(),
      contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
    );
    final canEdit = widget.canReplace;
    return ListenableBuilder(
      listenable: search,
      builder: (context, _) {
        final String count;
        if (search.error != null) {
          count = '正则错误';
        } else if (search.query.isEmpty) {
          count = '';
        } else if (search.matches.isEmpty) {
          count = '无结果';
        } else {
          count = search.truncated
              ? '${search.current + 1} / ${EditorSearch.matchCap}+'
              : '${search.current + 1} / ${search.count}';
        }
        return Material(
          key: const ValueKey('editor-find-bar'),
          color: scheme.surfaceContainerHighest.withValues(alpha: .5),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(6, 4, 4, 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    if (widget.canReplace)
                      IconButton(
                        key: const ValueKey('editor-find-toggle-replace'),
                        tooltip: _showReplace ? '隐藏替换' : '替换',
                        onPressed: () =>
                            setState(() => _showReplace = !_showReplace),
                        visualDensity: VisualDensity.compact,
                        icon: Icon(
                          _showReplace ? Icons.expand_more : Icons.expand_less,
                          size: 18,
                        ),
                      )
                    else
                      const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        key: const ValueKey('editor-find-query'),
                        controller: _query,
                        focusNode: _queryFocus,
                        onChanged: _onQueryChanged,
                        style: fieldStyle,
                        autocorrect: false,
                        smartDashesType: SmartDashesType.disabled,
                        smartQuotesType: SmartQuotesType.disabled,
                        textInputAction: TextInputAction.search,
                        onSubmitted: (_) => _step(forward: true),
                        decoration: decoration.copyWith(
                          hintText: '查找',
                          suffixText: count,
                        ),
                      ),
                    ),
                    _toggleButton(
                      'editor-find-case',
                      'Aa',
                      search.caseSensitive,
                      '区分大小写',
                      () {
                        _toggle(caseSensitive: !search.caseSensitive);
                      },
                    ),
                    _toggleButton(
                      'editor-find-word',
                      '词',
                      search.wholeWord,
                      '全词匹配',
                      () {
                        _toggle(wholeWord: !search.wholeWord);
                      },
                    ),
                    _toggleButton(
                      'editor-find-regex',
                      '.*',
                      search.regex,
                      '正则表达式',
                      () {
                        _toggle(regex: !search.regex);
                      },
                    ),
                    IconButton(
                      key: const ValueKey('editor-find-previous'),
                      tooltip: '上一个（Shift+Enter）',
                      onPressed: search.matches.isEmpty
                          ? null
                          : () => _step(forward: false),
                      icon: const Icon(Icons.keyboard_arrow_up, size: 20),
                    ),
                    IconButton(
                      key: const ValueKey('editor-find-next'),
                      tooltip: '下一个（Enter）',
                      onPressed: search.matches.isEmpty
                          ? null
                          : () => _step(forward: true),
                      icon: const Icon(Icons.keyboard_arrow_down, size: 20),
                    ),
                    IconButton(
                      key: const ValueKey('editor-find-close'),
                      tooltip: '关闭（Esc）',
                      onPressed: widget.onClose,
                      icon: const Icon(Icons.close, size: 18),
                    ),
                  ],
                ),
                if (_showReplace) ...[
                  const SizedBox(height: 4),
                  Row(
                    children: [
                      const SizedBox(width: 48),
                      Expanded(
                        child: TextField(
                          key: const ValueKey('editor-find-replacement'),
                          controller: _replacement,
                          focusNode: _replaceFocus,
                          style: fieldStyle,
                          autocorrect: false,
                          enabled: canEdit,
                          smartDashesType: SmartDashesType.disabled,
                          smartQuotesType: SmartQuotesType.disabled,
                          onSubmitted: (_) => _replace(all: false),
                          decoration: decoration.copyWith(hintText: '替换为'),
                        ),
                      ),
                      TextButton(
                        key: const ValueKey('editor-find-replace'),
                        onPressed: canEdit && search.matches.isNotEmpty
                            ? () => _replace(all: false)
                            : null,
                        child: const Text('替换'),
                      ),
                      TextButton(
                        key: const ValueKey('editor-find-replace-all'),
                        onPressed: canEdit && search.matches.isNotEmpty
                            ? () => _replace(all: true)
                            : null,
                        child: const Text('全部'),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}
