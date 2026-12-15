import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/src/rust/editors.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/editor_style.dart';
import 'package:hspterm/workbench/editor_controller.dart';
import 'package:hspterm/workbench/editor_text_controller.dart';
import 'package:hspterm/workbench/file_editor.dart';
import 'package:hspterm/workbench/file_editor_pane.dart';

import 'support/fake_backend.dart';

EditorSummary row({String encoding = 'utf8', String ending = 'lf'}) =>
    EditorSummary(
      id: 'edit-fixture',
      hostId: 'host-fixture',
      address: 'fixture.invalid',
      port: 22,
      username: 'fixture',
      path: '/files/中文.txt',
      revision: 1,
      savedRevision: 1,
      encoding: encoding,
      lineEnding: ending,
      terminalId: 17,
      active: true,
    );

class Fake implements EditorBackend {
  Fake(this.text, {this.ending = 'lf'});
  final String text, ending;
  final updates = <String>[];
  @override
  int begin(String token) => 1;
  @override
  EditorProgress? progress(String token, int operation) => null;
  @override
  Future<EditorDocument> prepare(
    String token,
    int operation, {
    String? inputEncoding,
  }) async => EditorDocument(
    summary: row(ending: ending),
    text: text,
  );
  @override
  Future<EditorSummary> update(
    String token,
    int revision,
    String text,
    String encoding,
    String lineEnding,
  ) async {
    updates.add(text);
    return row(ending: lineEnding);
  }

  @override
  Future<EditorSummary> save(
    String token,
    int operation,
    int revision,
    int terminal,
    int generation,
  ) async => row();
  @override
  Future<EditorSummary> bind(
    String token,
    int terminal,
    int generation,
  ) async => row();
  @override
  Future<void> cancel(String token, int operation) async {}
  @override
  Future<void> close(String token, bool keepDraft) async {}
}

TerminalController source() => TerminalController(FakeBackend())
  ..id = 17
  ..generation = 4
  ..phase = 'Connected';

/// Loads the bundled editor font so widths are the real ones (the test font
/// is monospace by construction and would hide a broken fallback chain).
Future<void> loadEditorFont() async {
  final data = await rootBundle.load('assets/fonts/JetBrainsMono-Regular.ttf');
  await (FontLoader('JetBrainsMono')..addFont(Future.value(data))).load();
}

Future<RemoteEditorController> openEditor(
  WidgetTester tester,
  Fake fake, {
  EditorPreferences? preferences,
  Size? size,
}) async {
  final editor = RemoteEditorController(
    'editor-ui',
    backend: fake,
    source: source(),
  );
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size ?? const Size(1000, 700);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: RemoteEditorDialog(controller: editor, preferences: preferences),
    ),
  );
  await tester.pumpAndSettle();
  return editor;
}

Future<void> closeEditor(
  WidgetTester tester,
  RemoteEditorController editor,
) async {
  await tester.pumpWidget(const SizedBox());
  await editor.close(keepDraft: false);
  editor.dispose();
}

/// Lets the undo history commit its pending entry (500 ms throttle).
Future<void> commitUndo(WidgetTester tester) =>
    tester.pump(const Duration(milliseconds: 600));

RenderEditable renderOf(WidgetTester tester) => tester
    .state<EditableTextState>(
      find.descendant(
        of: find.byKey(const ValueKey('editor-content')),
        matching: find.byType(EditableText),
      ),
    )
    .renderEditable;

FileEditorPaneState paneOf(WidgetTester tester) =>
    tester.state<FileEditorPaneState>(find.byType(FileEditorPane));

Future<void> press(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  bool control = false,
}) async {
  if (control) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(key);
  if (control) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pumpAndSettle();
}

Future<void> shiftTab(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.tab);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.pumpAndSettle();
}

/// Enter through the IME path (desktop embedders and soft keyboards insert
/// the newline as text, not as a key event).
Future<void> enterAt(
  WidgetTester tester,
  RemoteEditorController editor,
  int offset,
) async {
  final text = editor.content.text;
  editor.content.selection = TextSelection.collapsed(offset: offset);
  await tester.pump();
  tester.testTextInput.updateEditingValue(
    TextEditingValue(
      text: '${text.substring(0, offset)}\n${text.substring(offset)}',
      selection: TextSelection.collapsed(offset: offset + 1),
    ),
  );
  await tester.pump();
}

void main() {
  setUp(() {
    EditorPreferences.instance
      ..set(wrap: true, showWhitespace: false)
      ..indent = const EditorIndentSettings();
  });

  testWidgets(
    'JetBrainsMono renders space as wide as every character and tabs as the configured width',
    (tester) async {
      await loadEditorFont();
      late TextStyle style;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              style = plainEditorStyle(context);
              return const SizedBox();
            },
          ),
        ),
      );
      expect(style.fontFamily, 'JetBrainsMono');
      expect(
        style.fontFamilyFallback,
        containsAll(['Cascadia Mono', 'Consolas', 'monospace']),
      );
      expect(style.letterSpacing, 0);
      expect(style.wordSpacing, 0);
      double width(String s) => (TextPainter(
        text: TextSpan(text: s, style: style),
        textDirection: TextDirection.ltr,
      )..layout()).width;
      final cell = editorCellWidth(style, TextScaler.noScaling);
      for (final probe in ['a', 'M', 'i', '0', ' ', 'W', '.']) {
        expect(
          width(probe),
          closeTo(cell, 0.01),
          reason: '"$probe" must be one cell',
        );
      }
      expect(width('    '), closeTo(cell * 4, 0.01));
      // Without the placeholder span Flutter draws '\t' one space wide.
      expect(width('\t'), closeTo(cell, 0.01));

      final fake = Fake('\tindented\n\t\tx = 1;\nplain\n');
      final editor = await openEditor(tester, fake);
      final render = renderOf(tester);
      Offset caret(int offset) =>
          render.getLocalRectForCaret(TextPosition(offset: offset)).topLeft;
      final lineHeight = render.preferredLineHeight;
      final cellPx = paneOf(tester).cellWidth;
      expect(cellPx, closeTo(cell, 0.01));
      // Line 1: the tab is four cells wide; a character after it is one.
      expect(caret(0).dx, closeTo(0, 0.6));
      expect(caret(1).dx, closeTo(cellPx * 4, 0.6));
      expect(caret(2).dx - caret(1).dx, closeTo(cellPx, 0.6));
      final secondLine = caret(11);
      expect(secondLine.dy, closeTo(lineHeight, 0.6));
      // Line 2 starts with two tabs: eight cells before "x". Measured from
      // the newline: the engine snaps a selection that starts exactly at
      // column 0 before a tab past that tab (known limitation).
      final tabBoxes = render
          .getBoxesForSelection(
            const TextSelection(baseOffset: 10, extentOffset: 13),
          )
          .map((b) => b.toRect())
          .toList();
      expect(tabBoxes.length, greaterThanOrEqualTo(2));
      expect(tabBoxes[0].left, closeTo(0, 0.6));
      expect(tabBoxes[0].width, closeTo(cellPx * 4, 0.6));
      expect(tabBoxes[1].right, closeTo(cellPx * 8, 0.6));
      expect(caret(13).dx, closeTo(cellPx * 9, 0.6));
      expect(caret(14).dx - caret(13).dx, closeTo(cellPx, 0.6));
      // The document itself is byte-faithful: tabs stay tabs through save.
      expect(editor.content.text, startsWith('\tindented\n\t\tx'));
      await tester.tap(find.byKey(const ValueKey('editor-content')));
      await tester.pumpAndSettle();
      editor.content.selection = TextSelection.collapsed(
        offset: editor.content.text.length,
      );
      await tester.pump();
      tester.testTextInput.enterText('${editor.content.text}z\n');
      await tester.pump(const Duration(milliseconds: 600));
      expect(fake.updates.single, '\tindented\n\t\tx = 1;\nplain\nz\n');
      expect(tester.takeException(), isNull);
      await closeEditor(tester, editor);
    },
  );

  testWidgets(
    'line numbers follow the scroll position and the status bar reports caret and selection',
    (tester) async {
      final fake = Fake(List.generate(60, (i) => 'line $i\n').join());
      final editor = await openEditor(tester, fake);
      final pane = paneOf(tester);
      expect(pane.firstVisibleLine, 0);
      expect(pane.lastVisibleLine, greaterThan(0));
      expect(pane.lastVisibleLine, lessThanOrEqualTo(60));
      expect(find.text('行 1，列 1'), findsOneWidget);
      expect(find.text('UTF-8'), findsOneWidget);
      expect(find.text('LF'), findsOneWidget);
      expect(find.text('空格: 4'), findsOneWidget);
      expect(find.text('自动换行'), findsOneWidget);
      final lineHeight = renderOf(tester).preferredLineHeight;
      pane.scroll.jumpTo(lineHeight * 20.5);
      await tester.pump();
      expect(pane.firstVisibleLine, 20);
      expect(pane.lastVisibleLine, greaterThan(20));
      pane.scroll.jumpTo(0);
      await tester.pump();
      expect(pane.firstVisibleLine, 0);
      editor.content.selection = const TextSelection(
        baseOffset: 16,
        extentOffset: 13,
      );
      await tester.pumpAndSettle();
      expect(find.text('行 2，列 7'), findsOneWidget);
      expect(find.text('已选 3 字符'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await closeEditor(tester, editor);
    },
  );

  testWidgets(
    'Tab and Shift+Tab re-indent whole lines, undo and redo restore them',
    (tester) async {
      final fake = Fake('alpha\nbeta\ngamma\n');
      final editor = await openEditor(tester, fake);
      await tester.tap(find.byKey(const ValueKey('editor-content')));
      await tester.pumpAndSettle();
      editor.content.selection = const TextSelection(
        baseOffset: 6,
        extentOffset: 12,
      );
      await tester.pump();
      await press(tester, LogicalKeyboardKey.tab);
      expect(editor.content.text, 'alpha\n    beta\n    gamma\n');
      final selection = editor.content.selection;
      expect(selection.start, 6);
      expect(selection.end, 20);
      await commitUndo(tester);
      await press(tester, LogicalKeyboardKey.tab);
      expect(editor.content.text, 'alpha\n        beta\n        gamma\n');
      await commitUndo(tester);
      await press(tester, LogicalKeyboardKey.keyZ, control: true);
      expect(editor.content.text, 'alpha\n    beta\n    gamma\n');
      await press(tester, LogicalKeyboardKey.keyY, control: true);
      expect(editor.content.text, 'alpha\n        beta\n        gamma\n');
      await shiftTab(tester);
      expect(editor.content.text, 'alpha\n    beta\n    gamma\n');
      await shiftTab(tester);
      expect(editor.content.text, 'alpha\nbeta\ngamma\n');
      // Collapsed caret: Tab inserts one unit right there, undoably.
      editor.content.selection = const TextSelection.collapsed(offset: 6);
      await tester.pump();
      await press(tester, LogicalKeyboardKey.tab);
      expect(editor.content.text, 'alpha\n    beta\ngamma\n');
      expect(editor.content.selection.baseOffset, 10);
      // A single-line selection is replaced by the unit (light-editor rule).
      editor.content.value = const TextEditingValue(
        text: 'alpha\nbeta\ngamma\n',
        selection: TextSelection(baseOffset: 6, extentOffset: 10),
      );
      await tester.pump();
      await press(tester, LogicalKeyboardKey.tab);
      expect(editor.content.text, 'alpha\n    \ngamma\n');
      // A selection ending at the start of its last line leaves that line alone.
      editor.content.value = const TextEditingValue(
        text: 'alpha\nbeta\ngamma\n',
        selection: TextSelection(baseOffset: 6, extentOffset: 11),
      );
      await tester.pump();
      await press(tester, LogicalKeyboardKey.tab);
      expect(editor.content.text, 'alpha\n    beta\ngamma\n');
      expect(editor.content.selection.end, 15);
      // A leading tab character is one outdent unit.
      editor.content.value = const TextEditingValue(
        text: '\t\talpha\n',
        selection: TextSelection.collapsed(offset: 0),
      );
      await tester.pump();
      await shiftTab(tester);
      expect(editor.content.text, '\talpha\n');
      expect(tester.takeException(), isNull);
      await closeEditor(tester, editor);
    },
  );

  testWidgets(
    'Home goes to the first non-blank character, then to column 0; find reveals off-screen matches',
    (tester) async {
      final body = List.generate(80, (i) => '    line $i\n').join();
      final fake = Fake('    alpha\n$body    target\n');
      final editor = await openEditor(tester, fake, size: const Size(600, 400));
      await tester.tap(find.byKey(const ValueKey('editor-content')));
      await tester.pumpAndSettle();
      editor.content.selection = const TextSelection.collapsed(offset: 8);
      await tester.pump();
      await press(tester, LogicalKeyboardKey.home);
      expect(editor.content.selection.baseOffset, 4);
      await press(tester, LogicalKeyboardKey.home);
      expect(editor.content.selection.baseOffset, 0);
      await press(tester, LogicalKeyboardKey.home);
      expect(editor.content.selection.baseOffset, 4);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(editor.content.selection.start, 0);
      expect(editor.content.selection.end, 4);
      // Find: the last match is far below the viewport and must be scrolled to.
      editor.content.selection = const TextSelection.collapsed(offset: 0);
      await tester.pump();
      await press(tester, LogicalKeyboardKey.keyF, control: true);
      await tester.enterText(
        find.byKey(const ValueKey('editor-find-query')),
        'target',
      );
      await tester.pumpAndSettle();
      expect(find.text('1 / 1'), findsOneWidget);
      expect(paneOf(tester).scroll.offset, greaterThan(0));
      expect(editor.content.selection.start, fake.text.indexOf('target'));
      expect(tester.takeException(), isNull);
      await closeEditor(tester, editor);
    },
  );

  testWidgets('Tab inserts a tab character when the indent unit is tabs', (
    tester,
  ) async {
    final prefs = EditorPreferences(
      indent: const EditorIndentSettings(useTabs: true, width: 4),
    );
    final fake = Fake('a\nb\n');
    final editor = await openEditor(tester, fake, preferences: prefs);
    await tester.tap(find.byKey(const ValueKey('editor-content')));
    await tester.pumpAndSettle();
    editor.content.selection = const TextSelection.collapsed(offset: 2);
    await tester.pump();
    expect(find.text('制表符: 4'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.tab);
    expect(editor.content.text, 'a\n\tb\n');
    expect(editor.content.selection.baseOffset, 3);
    expect(tester.takeException(), isNull);
    await closeEditor(tester, editor);
  });

  testWidgets('Enter inherits indentation and keeps the file line ending', (
    tester,
  ) async {
    final fake = Fake('    def foo():\n        return 1\n');
    final editor = await openEditor(tester, fake);
    await tester.tap(find.byKey(const ValueKey('editor-content')));
    await tester.pumpAndSettle();
    // Enter at the end of the first (indented) line.
    await enterAt(tester, editor, 14);
    expect(editor.content.text, '    def foo():\n    \n        return 1\n');
    expect(editor.content.selection.baseOffset, 19);
    // Enter on a whitespace-only line starts at column 0.
    await enterAt(tester, editor, 19);
    expect(editor.content.text, '    def foo():\n    \n\n        return 1\n');
    expect(editor.content.selection.baseOffset, 20);
    // A paste with several line breaks is not touched.
    editor.content.selection = const TextSelection.collapsed(offset: 0);
    await tester.pump();
    tester.testTextInput.enterText('x\ny\n${editor.content.text}');
    await tester.pump();
    expect(editor.content.text, startsWith('x\ny\n    def foo():\n    \n\n'));
    await closeEditor(tester, editor);
    // A CRLF file gets CRLF from Enter.
    final crlf = await openEditor(tester, Fake('a\r\nb\n', ending: 'crlf'));
    expect(find.text('CRLF'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('editor-content')));
    await tester.pumpAndSettle();
    await enterAt(tester, crlf, 1);
    expect(crlf.content.text, 'a\r\n\r\nb\n');
    expect(crlf.content.selection.baseOffset, 3);
    expect(tester.takeException(), isNull);
    await closeEditor(tester, crlf);
  });

  testWidgets(
    'find bar highlights matches, steps with Enter and replaces all undoably',
    (tester) async {
      final fake = Fake('foo bar\nfoo baz\nfoobar\n');
      final editor = await openEditor(tester, fake);
      await tester.tap(find.byKey(const ValueKey('editor-content')));
      await tester.pumpAndSettle();
      editor.content.selection = const TextSelection.collapsed(offset: 0);
      await tester.pump();
      await press(tester, LogicalKeyboardKey.keyF, control: true);
      expect(find.byKey(const ValueKey('editor-find-bar')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('editor-find-replacement')),
        findsNothing,
      );
      await tester.enterText(
        find.byKey(const ValueKey('editor-find-query')),
        'foo',
      );
      await tester.pumpAndSettle();
      expect(find.text('1 / 3'), findsOneWidget);
      await press(tester, LogicalKeyboardKey.enter);
      expect(find.text('2 / 3'), findsOneWidget);
      expect(
        editor.content.text.substring(
          editor.content.selection.start,
          editor.content.selection.end,
        ),
        'foo',
      );
      expect(editor.content.selection.start, 8);
      // Whole word drops the "foobar" hit; the current match stays the second one.
      await tester.tap(find.byKey(const ValueKey('editor-find-word')));
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('editor-find-regex')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('editor-find-query')),
        'f(o+)',
      );
      await tester.pumpAndSettle();
      expect(find.text('2 / 2'), findsOneWidget);
      await press(tester, LogicalKeyboardKey.keyH, control: true);
      expect(
        find.byKey(const ValueKey('editor-find-replacement')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const ValueKey('editor-find-replacement')),
        r'F$1',
      );
      await tester.tap(find.byKey(const ValueKey('editor-find-replace-all')));
      await tester.pumpAndSettle();
      expect(editor.content.text, 'Foo bar\nFoo baz\nfoobar\n');
      await commitUndo(tester);
      // Escape returns to the editor; the replacement is one undoable change.
      await press(tester, LogicalKeyboardKey.escape);
      expect(find.byKey(const ValueKey('editor-find-bar')), findsNothing);
      await press(tester, LogicalKeyboardKey.keyZ, control: true);
      expect(editor.content.text, 'foo bar\nfoo baz\nfoobar\n');
      expect(tester.takeException(), isNull);
      await closeEditor(tester, editor);
    },
  );

  testWidgets(
    'replace steps one match at a time and never refinds its own replacement',
    (tester) async {
      final fake = Fake('ab cd\n');
      final editor = await openEditor(tester, fake);
      await tester.tap(find.byKey(const ValueKey('editor-content')));
      await tester.pumpAndSettle();
      editor.content.selection = const TextSelection.collapsed(offset: 0);
      await tester.pump();
      await press(tester, LogicalKeyboardKey.keyH, control: true);
      await tester.enterText(
        find.byKey(const ValueKey('editor-find-query')),
        'cd',
      );
      await tester.enterText(
        find.byKey(const ValueKey('editor-find-replacement')),
        'cdcd',
      );
      await tester.pumpAndSettle();
      expect(find.text('1 / 1'), findsOneWidget);
      // The query already selected the match, so Replace rewrites it at once.
      expect(editor.content.selection.start, 3);
      await tester.tap(find.byKey(const ValueKey('editor-find-replace')));
      await tester.pumpAndSettle();
      expect(editor.content.text, 'ab cdcd\n');
      expect(editor.content.selection.isCollapsed, isTrue);
      expect(editor.content.selection.start, 7);
      // Anchored after the replacement, the next hit is not the "cd" the
      // replacement just wrote; it wraps back to the earlier one, and the
      // first press on an unselected match only selects it.
      expect(find.text('2 / 2'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('editor-find-replace')));
      await tester.pumpAndSettle();
      expect(editor.content.text, 'ab cdcd\n');
      expect(editor.content.selection.start, 5);
      await tester.tap(find.byKey(const ValueKey('editor-find-replace')));
      await tester.pumpAndSettle();
      expect(editor.content.text, 'ab cdcdcd\n');
      expect(tester.takeException(), isNull);
      await closeEditor(tester, editor);
    },
  );

  testWidgets(
    'status bar items change indent, encoding, line ending and soft wrap',
    (tester) async {
      final prefs = EditorPreferences();
      final fake = Fake('${'x' * 160}\nshort\n');
      final editor = await openEditor(
        tester,
        fake,
        preferences: prefs,
        size: const Size(700, 600),
      );
      // Fresh render object each time: toggling wrap rebuilds the field.
      double caretDy(int offset) =>
          renderOf(tester)
              .getLocalRectForCaret(TextPosition(offset: offset))
              .topLeft
              .dy;
      final lineHeight = renderOf(tester).preferredLineHeight;
      // Soft wrap on: the end of the long line is on a later visual row and
      // the editor has exactly one (vertical) scrollbar.
      expect(caretDy(160), greaterThan(lineHeight));
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('editor-text-region')),
          matching: find.byType(Scrollbar),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('editor-status-wrap')));
      await tester.pumpAndSettle();
      expect(prefs.wrap, isFalse);
      expect(find.text('不自动换行'), findsOneWidget);
      final horizontal = find.byKey(
        const ValueKey('editor-horizontal-scrollbar'),
      );
      expect(horizontal, findsOneWidget);
      expect(tester.widget<Scrollbar>(horizontal).controller, isNotNull);
      expect(caretDy(160), lessThan(lineHeight));
      await tester.tap(find.byKey(const ValueKey('editor-status-indent')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('制表符 Tab · 2'));
      await tester.pumpAndSettle();
      expect(prefs.indent.useTabs, isTrue);
      expect(prefs.indent.width, 2);
      expect(find.text('制表符: 2'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('editor-status-encoding')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('UTF-8 BOM'));
      await tester.pumpAndSettle();
      expect(editor.encoding, 'utf8_bom');
      expect(find.text('UTF-8 BOM'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('editor-status-eol')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('CRLF'));
      await tester.pumpAndSettle();
      expect(editor.lineEnding, 'crlf');
      expect(find.text('CRLF'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('editor-status-whitespace')));
      await tester.pumpAndSettle();
      expect(prefs.showWhitespace, isTrue);
      expect(tester.takeException(), isNull);
      await closeEditor(tester, editor);
    },
  );

  testWidgets('whitespace marks and bracket matching paint without errors', (
    tester,
  ) async {
    final prefs = EditorPreferences(showWhitespace: true);
    final fake = Fake('fn call(a, b) {\n    return (a + b) * 2;\n}\n');
    final editor = await openEditor(tester, fake, preferences: prefs);
    editor.content.selection = const TextSelection.collapsed(offset: 8);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('editor-marks')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await closeEditor(tester, editor);
  });

  testWidgets(
    'Android: touch strip above the keyboard with Tab/undo/redo/save/find, no keyboard on open',
    (tester) async {
      touchShellOverride = true;
      addTearDown(() => touchShellOverride = null);
      final fake = Fake('hello\n');
      final editor = await openEditor(tester, fake, size: const Size(411, 731));
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.resetViewInsets);
      await tester.pump();
      expect(find.byKey(const ValueKey('editor-touch-bar')), findsNothing);
      int shows() => tester.testTextInput.log
          .where((call) => call.method == 'TextInput.show')
          .length;
      expect(shows(), 0);
      await tester.tap(find.byKey(const ValueKey('editor-content')));
      await tester.pumpAndSettle();
      expect(shows(), 1);
      expect(find.byKey(const ValueKey('editor-touch-bar')), findsOneWidget);
      // The history commits its initial entry after its 500 ms throttle.
      await commitUndo(tester);
      for (final key in ['tab', 'outdent', 'undo', 'redo', 'save', 'find']) {
        expect(find.byKey(ValueKey('editor-touch-$key')), findsOneWidget);
      }
      expect(
        tester.getBottomLeft(find.byKey(const ValueKey('editor-content'))).dy,
        lessThanOrEqualTo(731 - 300),
      );
      expect(
        tester
            .getBottomLeft(find.byKey(const ValueKey('editor-status-bar')))
            .dy,
        lessThanOrEqualTo(731 - 300),
      );
      expect(
        tester.getBottomLeft(find.byKey(const ValueKey('editor-touch-bar'))).dy,
        lessThanOrEqualTo(731 - 300),
      );
      editor.content.selection = const TextSelection.collapsed(offset: 0);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('editor-touch-tab')));
      await tester.pumpAndSettle();
      expect(editor.content.text, '    hello\n');
      expect(editor.content.selection.baseOffset, 4);
      await commitUndo(tester);
      expect(
        tester
            .widget<IconButton>(find.byKey(const ValueKey('editor-touch-undo')))
            .onPressed,
        isNotNull,
      );
      await tester.tap(find.byKey(const ValueKey('editor-touch-undo')));
      await tester.pumpAndSettle();
      expect(editor.content.text, 'hello\n');
      await tester.tap(find.byKey(const ValueKey('editor-touch-outdent')));
      await tester.pump();
      expect(editor.content.text, 'hello\n');
      await tester.tap(find.byKey(const ValueKey('editor-touch-find')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('editor-find-bar')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await closeEditor(tester, editor);
    },
  );
}
