import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/workbench/app.dart';
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/vault_reset.dart';

/// The real model's preview-cache teardown calls the native library; the
/// lock-screen tests have none, so nothing is initialized and nothing is
/// awaited at shutdown.
class _LockModel extends LiveWorkbenchModel {
  @override
  Future<void> initializePreviewCache() async {}
  @override
  Future<void> shutdown() async {}
}

class _ResetGateway implements VaultResetGateway {
  final forgotten = <String>[], resets = <String>[];
  Object? failure;
  @override
  Future<void> forgetUnlockCache(String path) async {
    forgotten.add(path);
  }

  @override
  Future<void> reset(String path) async {
    resets.add(path);
    if (failure != null) throw failure!;
    final file = File(path);
    if (file.existsSync()) file.deleteSync();
  }
}

/// A vault-shaped file at [path] so the lock screen sees an existing vault.
File _existingVault(Directory dir) {
  final file = File('${dir.path}/hspterm.vault')..writeAsStringSync('vault');
  return file;
}

Widget _lock(File file, _ResetGateway gateway) => WorkbenchApp(
  vaultPath: file.path,
  resetGateway: gateway,
  modelFactory: _LockModel.new,
);

/// The lock screen inspects the vault file with real asynchronous IO, which
/// a `testWidgets` body (FakeAsync) never completes on its own: pump the
/// first frames under [WidgetTester.runAsync], then let the inspection's
/// `setState` land with one ordinary pump.
Future<void> _pumpLock(WidgetTester tester, Widget app) async {
  await tester.runAsync(() async {
    await tester.pumpWidget(app);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });
  await tester.pump();
}

void main() {
  late Directory dir;
  setUp(
    () async => dir = await Directory.systemTemp.createTemp('hspterm-reset-'),
  );
  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });
  testWidgets(
    'locked reset: warning, typed DELETE, file removed, back to "set master password"',
    (tester) async {
      final file = _existingVault(dir);
      final gateway = _ResetGateway();
      await _pumpLock(tester, _lock(file, gateway));
      await tester.pumpAndSettle();
      expect(find.text('输入已有主密码解锁配置库。'), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-confirm')), findsNothing);
      final forgotten = find.byKey(const ValueKey('vault-reset-forgotten'));
      await tester.ensureVisible(forgotten);
      await tester.tap(forgotten);
      await tester.pumpAndSettle();
      // Locked: consequences only, no "export first" way out.
      expect(find.text('忘记主密码？'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('vault-reset-export-first')),
        findsNothing,
      );
      expect(find.textContaining('无法恢复'), findsWidgets);
      await tester.tap(find.byKey(const ValueKey('vault-reset-proceed')));
      await tester.pumpAndSettle();
      final confirm = find.byKey(const ValueKey('vault-reset-confirm'));
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      await tester.enterText(
        find.byKey(const ValueKey('vault-reset-confirm-text')),
        'delete',
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<FilledButton>(confirm).onPressed,
        isNull,
        reason: 'only the exact word confirms',
      );
      await tester.enterText(
        find.byKey(const ValueKey('vault-reset-confirm-text')),
        'DELETE',
      );
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
      expect(gateway.resets, isEmpty);
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(gateway.resets, [file.path]);
      expect(gateway.forgotten, [file.path]);
      expect(file.existsSync(), false);
      expect(find.text('设置主密码'), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-confirm')), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-notice')), findsOneWidget);
      expect(find.textContaining('创建后可从无密码备份恢复'), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-reset-forgotten')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('locked reset: cancel at either step deletes nothing', (
    tester,
  ) async {
    final file = _existingVault(dir);
    final gateway = _ResetGateway();
    await _pumpLock(tester, _lock(file, gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-reset-forgotten')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('忘记主密码？'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('vault-reset-forgotten')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-reset-proceed')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('确认删除配置库'), findsNothing);
    expect(gateway.resets, isEmpty);
    expect(file.existsSync(), true);
    expect(find.text('输入已有主密码解锁配置库。'), findsOneWidget);
  });

  testWidgets('locked reset failure keeps the vault and shows the error', (
    tester,
  ) async {
    final file = _existingVault(dir);
    final gateway = _ResetGateway()..failure = StateError('synthetic busy');
    await _pumpLock(tester, _lock(file, gateway));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-reset-forgotten')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-reset-proceed')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('vault-reset-confirm-text')),
      'DELETE',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-reset-confirm')));
    await tester.pumpAndSettle();
    expect(gateway.resets, [file.path]);
    expect(file.existsSync(), true);
    expect(find.textContaining('无法删除配置库'), findsOneWidget);
    expect(find.textContaining('synthetic busy'), findsOneWidget);
    expect(find.byKey(const ValueKey('vault-reset-forgotten')), findsOneWidget);
  });

  testWidgets('settings reset: export-first, cancel and confirm paths', (
    tester,
  ) async {
    var resets = 0, exports = 0;
    Object? failure;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: VaultResetPanel(
              onReset: () async {
                resets++;
                if (failure case final problem?) throw problem;
              },
              onExportPlaintext: () async => exports++,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-reset')));
    await tester.pumpAndSettle();
    expect(find.text('重置主密码？'), findsOneWidget);
    expect(find.textContaining('已连接的会话会全部关闭'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('vault-reset-export-first')));
    await tester.pumpAndSettle();
    expect(exports, 1);
    expect(resets, 0);
    expect(find.text('重置主密码？'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('vault-reset')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-reset-proceed')));
    await tester.pumpAndSettle();
    expect(find.text('确认删除配置库'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const ValueKey('vault-reset-confirm')),
          )
          .onPressed,
      isNull,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(resets, 0);

    await tester.tap(find.byKey(const ValueKey('vault-reset')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-reset-proceed')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('vault-reset-confirm-text')),
      'DELETE',
    );
    await tester.pumpAndSettle();
    failure = StateError('synthetic close failure');
    await tester.tap(find.byKey(const ValueKey('vault-reset-confirm')));
    await tester.pumpAndSettle();
    expect(resets, 1);
    expect(find.textContaining('synthetic close failure'), findsOneWidget);
    expect(find.byKey(const ValueKey('vault-reset-error')), findsOneWidget);

    failure = null;
    await tester.tap(find.byKey(const ValueKey('vault-reset')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-reset-proceed')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('vault-reset-confirm-text')),
      'DELETE',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('vault-reset-confirm')));
    await tester.pumpAndSettle();
    expect(resets, 2);
    expect(find.byKey(const ValueKey('vault-reset-error')), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
