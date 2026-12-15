import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/workbench/host_key_dialog.dart';

void main() {
  const old = 'SHA256:old-fingerprint-fixture';
  const presented = 'SHA256:new-fingerprint-fixture';
  final host = DemoHost(
    'host-1',
    'VPS via jump',
    '10.0.0.9',
    '未分组',
    user: 'root',
    auth: '私钥',
  );

  Future<bool?> show(WidgetTester tester, rust.BridgeEvent event) async {
    bool? answer;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                answer = await showDialog<bool>(
                  context: context,
                  barrierDismissible: false,
                  builder: (context) => hostKeyDialog(context, host, event),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return answer;
  }

  testWidgets('a changed key shows both fingerprints and declines by default', (
    tester,
  ) async {
    await show(
      tester,
      const rust.BridgeEvent(
        kind: 'hostKeyChanged',
        generation: 3,
        requestId: 7,
        text: presented,
        detail: '10.0.0.9:22 · ssh-ed25519',
        previousFingerprint: old,
      ),
    );
    expect(find.text('主机密钥已变化：确认主机新指纹'), findsOneWidget);
    final content = find.byType(SelectableText);
    expect(
      tester.widget<SelectableText>(content).data,
      allOf(contains(old), contains(presented), contains('中间人攻击')),
    );
    // The order is old first, then the presented key.
    final text = tester.widget<SelectableText>(content).data!;
    expect(text.indexOf(old), lessThan(text.indexOf(presented)));
    expect(find.text('阻止连接'), findsOneWidget);
    expect(find.text('已核对，信任新密钥'), findsOneWidget);
    expect(find.text('信任并保存'), findsNothing);
    // Enter alone declines: the safe action has the focus.
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('a changed jump key names the jump role', (tester) async {
    await show(
      tester,
      const rust.BridgeEvent(
        kind: 'jumpHostKeyChanged',
        generation: 1,
        requestId: 1,
        text: presented,
        detail: '10.0.0.1:22 · ssh-ed25519',
        previousFingerprint: old,
      ),
    );
    expect(find.text('主机密钥已变化：确认跳板机新指纹'), findsOneWidget);
    expect(
      tester.widget<SelectableText>(find.byType(SelectableText)).data,
      contains('当前验证跳板机'),
    );
    await tester.tap(find.text('已核对，信任新密钥'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets(
    'a first trust keeps the original wording and never shows a stale fingerprint',
    (tester) async {
      await show(
        tester,
        const rust.BridgeEvent(
          kind: 'hostKey',
          generation: 1,
          requestId: 1,
          text: presented,
          detail: '10.0.0.9:22 · ssh-ed25519',
        ),
      );
      expect(find.text('首次连接：确认 SSH 主机指纹'), findsOneWidget);
      final text = tester
          .widget<SelectableText>(find.byType(SelectableText))
          .data!;
      expect(text, isNot(contains(old)));
      expect(text, contains('请通过可信途径核对。信任后加密保存'));
      expect(find.text('拒绝'), findsOneWidget);
      expect(find.text('信任并保存'), findsOneWidget);
      expect(find.text('阻止连接'), findsNothing);
    },
  );
}
