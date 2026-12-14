import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/ime_configuration.dart';
import 'package:hspterm/terminal/view.dart';

import 'support/fake_backend.dart';
import 'support/terminal_cleanup.dart';

// android.text.InputType, as the Android embedder composes it.
const _classText = 0x1;
const _flagMultiLine = 0x20000;
const _flagNoSuggestions = 0x80000;
const _variationPassword = 0x80;
const _variationVisiblePassword = 0x90;
const _maskVariation = 0xf0;

/// The Android embedder's mapping (`TextInputPlugin.inputTypeFromTextInputType`)
/// applied to a `TextInput.setClient` configuration payload. A password
/// variation in the result is what the MIUI/ColorOS 安全键盘 keys on when it
/// replaces the current IME with a secure keyboard that cannot type Chinese.
int androidInputType(Map<String, dynamic> config) {
  var textType = _classText;
  switch (config['inputType']['name'] as String) {
    case 'TextInputType.multiline':
      textType |= _flagMultiLine;
    case 'TextInputType.visiblePassword':
      textType |= _variationVisiblePassword;
  }
  if (config['obscureText'] == true) {
    textType |= _flagNoSuggestions | _variationPassword;
  } else if (config['enableSuggestions'] != true) {
    textType |= _flagNoSuggestions | _variationVisiblePassword;
  }
  return textType;
}

/// What the [EditableText] below [field] declares to the platform IME.
Map<String, dynamic> declaredBy(WidgetTester tester, Finder field) => tester
    .state<EditableTextState>(
      find.descendant(of: field, matching: find.byType(EditableText)),
    )
    .textInputConfiguration
    .toJson();

void main() {
  test('the terminal declares single-line text with no password variation', () {
    final json = terminalInputConfiguration(viewId: 7).toJson();
    expect(json['viewId'], 7);
    expect(json['inputType']['name'], 'TextInputType.text');
    expect(json['obscureText'], isFalse);
    expect(json['autocorrect'], isFalse);
    expect(json['enableSuggestions'], isTrue);
    expect(json['smartDashesType'], SmartDashesType.disabled.index.toString());
    expect(json['smartQuotesType'], SmartQuotesType.disabled.index.toString());
    expect(json['inputAction'], 'TextInputAction.done');
    expect(json['enableIMEPersonalizedLearning'], isFalse);
    expect(
      androidInputType(json),
      _classText,
      reason: 'plain text: no flag and no variation',
    );
    // The trap this guards against: `enableSuggestions: false` reads as "no
    // prediction" but declares a visible-password field to Android.
    expect(
      androidInputType({...json, 'enableSuggestions': false}) & _maskVariation,
      _variationVisiblePassword,
    );
    expect(
      androidInputType({...json, 'obscureText': true}) & _maskVariation,
      _variationPassword,
    );
  });

  testWidgets(
    'the attached terminal IME client sends that configuration and keeps its input path',
    (tester) async {
      final b = FakeBackend();
      final c = TerminalController(b);
      await c.start();
      c.phase = 'Connected';
      c.generation = 1;
      c.applyFrame(fixture(line: 'hello-world'));
      final view = GlobalKey<TerminalViewState>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TerminalView(key: view, controller: c),
          ),
        ),
      );
      await tester.pumpAndSettle();
      try {
        view.currentState!.focusTerminal();
        await tester.pump();
        final config = tester.testTextInput.setClientArgs!;
        expect(config, terminalInputConfiguration(viewId: 0).toJson());
        expect(androidInputType(config), _classText);

        // A Chinese IME composes first: the preedit reaches nothing but the
        // view, the committed text goes out exactly once.
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '\u200b中文',
            selection: TextSelection.collapsed(offset: 3),
            composing: TextRange(start: 1, end: 3),
          ),
        );
        await tester.pump();
        expect(b.texts, isEmpty);
        expect(c.composing, isTrue);
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: '\u200b中文',
            selection: TextSelection.collapsed(offset: 3),
          ),
        );
        await tester.pump();
        expect(b.texts, ['中文']);

        // The soft keyboard's Enter still arrives as the done action, which
        // the view turns into the Enter key, and resets the IME buffer.
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pump();
        expect(b.keys.last.key, 'Enter');
        expect(c.composing, isFalse);

        // Hardware navigation never depends on the declared type.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(
          b.keys.map((input) => input.key),
          containsAll(['ArrowUp', 'Tab']),
        );
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );

  testWidgets(
    'the paste editor is plain multiline text, not a password field',
    (tester) async {
      final b = FakeBackend();
      final c = TerminalController(b);
      await c.start();
      c.phase = 'Connected';
      c.generation = 1;
      final view = GlobalKey<TerminalViewState>();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': 'two\nlines'} : null,
      );
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TerminalView(key: view, controller: c),
            ),
          ),
        );
        await tester.pump();
        final pending = view.currentState!.paste();
        await tester.pumpAndSettle();
        final field = find.byKey(const ValueKey('terminal-paste-editor'));
        final config = declaredBy(tester, field);
        expect(config['inputType']['name'], 'TextInputType.multiline');
        expect(config['inputAction'], 'TextInputAction.newline');
        expect(config['obscureText'], isFalse);
        expect(config['autocorrect'], isFalse);
        expect(config['enableSuggestions'], isTrue);
        expect(
          androidInputType(config) & _maskVariation,
          0,
          reason: 'multiline text only',
        );
        await tester.tap(find.byKey(const ValueKey('terminal-paste-confirm')));
        await tester.pump();
        await pending;
        await tester.pumpAndSettle();
        expect(b.pastes.last.$1, 'two\nlines');
        expect(tester.takeException(), isNull);
      } finally {
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );
}
