import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/prototype/hosts.dart';
import 'package:hspterm/prototype/model.dart';

/// Fixture private text handed back once by generate/import, as the bridge
/// does. Never a real key.
const _private = '[REDACTED PRIVATE KEY]';
const _lineWithComment = 'ssh-ed25519 AAAAfixture bob@host';

/// Stands in for the encrypted repository: records what the form asked for
/// and answers the way the bridge does — the public line carries the comment,
/// the private text comes back once for the form to display.
class _KeyHosts extends WorkbenchModel {
  _KeyHosts() {
    hosts
      ..clear()
      ..add(
        DemoHost(
          'host-fixture',
          'Fixture',
          'example.invalid',
          '开发环境',
          user: 'alice',
        ),
      );
  }
  int preparations = 0;
  String? lastComment, lastPath, lastSavedSecret;
  @override
  bool get isMock => false;
  @override
  Future<void> persistDraft(
    DemoHost host, {
    String? secret,
    String? passphrase,
    String? proxyUsername,
    String? proxyPassword,
  }) async {}
  @override
  Future<DemoHost> persistHost(
    DemoHost host, {
    String? secret,
    String? passphrase,
    String? proxyUsername,
    String? proxyPassword,
  }) async {
    lastSavedSecret = secret;
    saveHost(host);
    return host;
  }

  @override
  Future<KeyDetails> prepareKey(
    DemoHost host, {
    String? path,
    String? passphrase,
    String? comment,
  }) async {
    preparations++;
    lastComment = comment;
    lastPath = path;
    final suffix = comment == null || comment.isEmpty ? '' : ' $comment';
    return KeyDetails(
      'ssh-ed25519 AAAAfixture$suffix',
      'SHA256:fixture',
      'ssh-ed25519',
      privateKey: _private,
    );
  }

  @override
  Future<KeyDetails> publicKey(String id) async =>
      const KeyDetails(_lineWithComment, 'SHA256:fixture', 'ssh-ed25519');
}

Future<void> _mount(
  WidgetTester tester,
  WorkbenchModel model,
  GlobalKey<HostManagerState> key,
) async {
  tester.view.physicalSize = const Size(1280, 1000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: HostManager(key: key, model: model),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

TextField _secretField(WidgetTester tester) =>
    tester.widget<TextField>(find.byKey(const ValueKey('host-secret')));

Future<void> _openAuth(WidgetTester tester) async {
  await tester.tap(find.text('认证').first);
  await tester.pumpAndSettle();
}

Future<void> _generate(WidgetTester tester) async {
  await tester.ensureVisible(find.byKey(const ValueKey('generate-host-key')));
  await tester.tap(find.byKey(const ValueKey('generate-host-key')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'generating a key asks for the comment, suggests the login name and shows the stored private text',
    (tester) async {
      final model = _KeyHosts(), key = GlobalKey<HostManagerState>();
      await _mount(tester, model, key);
      await _openAuth(tester);
      await _generate(tester);
      expect(find.text('生成 Ed25519 密钥：公钥注释'), findsOneWidget);
      // The host's login name is only a suggestion; the field stays editable.
      final prompt = tester.widget<TextField>(
        find.byKey(const ValueKey('key-comment')),
      );
      expect(prompt.controller!.text, 'alice');
      expect(prompt.controller!.text, isNot('root'));
      await tester.enterText(
        find.byKey(const ValueKey('key-comment')),
        'alice@laptop',
      );
      await tester.tap(find.byKey(const ValueKey('key-comment-accept')));
      await tester.pumpAndSettle();
      expect(model.preparations, 1);
      expect(model.lastComment, 'alice@laptop');
      expect(model.lastPath, isNull);
      // The comment ends the public line the dialog offers to copy.
      expect(find.text('ssh-ed25519 公钥'), findsOneWidget);
      expect(find.text('ssh-ed25519 AAAAfixture alice@laptop'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, '关闭'));
      await tester.pumpAndSettle();
      // The box is no longer blank: it shows the private text just stored,
      // visible by default, and the passphrase field is cleared.
      final field = _secretField(tester);
      expect(field.controller!.text, _private);
      expect(field.obscureText, false);
      expect(field.maxLines, 5);
      expect(find.text('隐藏'), findsOneWidget);
      expect(key.currentState!.passphrase.text, isEmpty);
      expect(key.currentState!.dirty, true);
      // Display only: saving does not re-send the shown text as a new secret.
      final save = key.currentState!.save();
      await tester.pumpAndSettle();
      expect(await save, true);
      expect(model.lastSavedSecret, isNull);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
    },
  );

  testWidgets('a blank comment generates a key without a trailing comment', (
    tester,
  ) async {
    final model = _KeyHosts(), key = GlobalKey<HostManagerState>();
    await _mount(tester, model, key);
    await _openAuth(tester);
    await _generate(tester);
    await tester.enterText(find.byKey(const ValueKey('key-comment')), '');
    await tester.tap(find.byKey(const ValueKey('key-comment-accept')));
    await tester.pumpAndSettle();
    expect(model.preparations, 1);
    expect(model.lastComment, '');
    expect(find.text('ssh-ed25519 AAAAfixture'), findsOneWidget);
    expect(_secretField(tester).controller!.text, _private);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets('cancelling the comment prompt generates nothing', (
    tester,
  ) async {
    final model = _KeyHosts(), key = GlobalKey<HostManagerState>();
    await _mount(tester, model, key);
    await _openAuth(tester);
    await _generate(tester);
    await tester.enterText(find.byKey(const ValueKey('key-comment')), 'x@y');
    await tester.tap(find.widgetWithText(TextButton, '取消'));
    await tester.pumpAndSettle();
    expect(find.text('生成 Ed25519 密钥：公钥注释'), findsNothing);
    expect(model.preparations, 0);
    expect(_secretField(tester).controller!.text, isEmpty);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets('the private-key box toggles between shown and hidden', (
    tester,
  ) async {
    final model = _KeyHosts(), key = GlobalKey<HostManagerState>();
    await _mount(tester, model, key);
    await _openAuth(tester);
    await _generate(tester);
    await tester.tap(find.byKey(const ValueKey('key-comment-accept')));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();
    expect(find.text('隐藏'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('host-secret-visibility')));
    await tester.pumpAndSettle();
    var field = _secretField(tester);
    expect(field.obscureText, true);
    expect(field.maxLines, 1);
    expect(field.controller!.text, _private);
    expect(find.text('显示'), findsOneWidget);
    expect(find.text('隐藏'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('host-secret-visibility')));
    await tester.pumpAndSettle();
    field = _secretField(tester);
    expect(field.obscureText, false);
    expect(field.maxLines, 5);
    expect(field.controller!.text, _private);
    expect(find.text('隐藏'), findsOneWidget);
    // Toggling the mask is not an edit: nothing is marked to be re-sent.
    expect(model.preparations, 1);
    final save = key.currentState!.save();
    await tester.pumpAndSettle();
    expect(await save, true);
    expect(model.lastSavedSecret, isNull);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets('importing a private key shows its text in the box', (
    tester,
  ) async {
    const picker = MethodChannel('plugins.flutter.io/file_selector');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      picker,
      (call) async =>
          call.method == 'openFile' ? <String>['/fixture-only/key'] : null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        picker,
        null,
      ),
    );
    final model = _KeyHosts(), key = GlobalKey<HostManagerState>();
    await _mount(tester, model, key);
    await _openAuth(tester);
    await tester.ensureVisible(find.byKey(const ValueKey('import-host-key')));
    await tester.tap(find.byKey(const ValueKey('import-host-key')));
    await tester.pumpAndSettle();
    expect(model.preparations, 1);
    expect(model.lastPath, '/fixture-only/key');
    // Import keeps whatever comment the file carries; no prompt is shown.
    expect(model.lastComment, isNull);
    expect(find.text('生成 Ed25519 密钥：公钥注释'), findsNothing);
    expect(find.text('ssh-ed25519 公钥'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();
    final field = _secretField(tester);
    expect(field.controller!.text, _private);
    expect(field.obscureText, false);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });

  testWidgets('copying the public key copies the whole line with its comment', (
    tester,
  ) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<Object?, Object?>)['text'] as String;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    final model = _KeyHosts(), key = GlobalKey<HostManagerState>();
    await _mount(tester, model, key);
    await _openAuth(tester);
    await tester.tap(find.text('显示 / 复制公钥'));
    await tester.pumpAndSettle();
    expect(find.text(_lineWithComment), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('copy-public-key')));
    await tester.pumpAndSettle();
    expect(copied, _lineWithComment);
    expect(copied, endsWith(' bob@host'));
    await tester.tap(find.widgetWithText(TextButton, '关闭'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });
}
