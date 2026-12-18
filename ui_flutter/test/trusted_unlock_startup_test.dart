import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/frb_generated.dart' show RustLib, RustLibApi;
import 'package:hspterm/workbench/app.dart';
import 'package:hspterm/workbench/appearance.dart';
import 'package:hspterm/workbench/configuration_sync.dart';
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/sftp_view_settings.dart';
import 'package:hspterm/workbench/typography_store.dart';
import 'package:hspterm/workbench/vault_reset.dart';

import 'trusted_unlock_test.dart' show UnlockTestGateway;

/// The bridge without the native library: the salt token and the open-only
/// unlock the start-up attempt and the manual path make.
class _Bridge extends Fake implements RustLibApi {
  int hints = 0, resets = 0;
  final unlocked = <(String, String, String)>[];
  @override
  Future<String> crateApiVaultUnlockHint({required String path}) async {
    hints++;
    return 'a' * 64;
  }

  @override
  Future<void> crateApiUnlockExistingVault({
    required String path,
    required String password,
    required String token,
  }) async {
    unlocked.add((path, password, token));
  }

  @override
  Future<void> crateApiCreateConfigurationVault({
    required String path,
    required String password,
  }) async {
    unlocked.add((path, password, ''));
  }

  @override
  Future<void> crateApiResetConfigurationVault({required String path}) async {
    resets++;
    final file = File(path);
    if (file.existsSync()) file.deleteSync();
  }
}

class _NoAppearance extends Fake implements AppearanceGateway {}

class _NoSftpView extends Fake implements SftpViewSettingsGateway {}

class _NoTypography extends Fake implements TypographyGateway {}

class _NoSync extends Fake implements ConfigurationSyncGateway {}

/// A real model whose post-unlock reads go nowhere: the controllers get
/// gateways without IO, the catalog load is skipped, nothing awaits a native
/// library (which these tests do not have).
class _AutoModel extends LiveWorkbenchModel {
  _AutoModel()
    : super(
        typographyController: TerminalTypographyController(
          gateway: _NoTypography(),
        ),
        appearanceController: AppearanceController(gateway: _NoAppearance()),
        sftpViewController: SftpViewSettingsController(gateway: _NoSftpView()),
      );
  final sync = ConfigurationSyncController(gateway: _NoSync());
  @override
  Future<void> initializePreviewCache() async {}
  @override
  Future<void> shutdown() async {}
  @override
  Future<void> load() async {}
  @override
  Future<void> refreshTransfers() async {}
  @override
  ConfigurationSyncController get configurationSync => sync;
}

Widget _app(File file, UnlockTestGateway gateway) => WorkbenchApp(
  vaultPath: file.path,
  resetGateway: NativeVaultResetGateway(unlock: gateway),
  modelFactory: _AutoModel.new,
  unlockGateway: gateway,
);

File _existingVault(Directory dir) =>
    File('${dir.path}/hspterm.vault')..writeAsStringSync('vault');

/// The lock screen inspects the vault file with real asynchronous IO, which
/// a `testWidgets` body (FakeAsync) never completes on its own: pump the
/// first frames under [WidgetTester.runAsync], then let the inspection's
/// `setState` land with ordinary pumps.
Future<void> _pumpStart(WidgetTester tester, Widget app) async {
  await tester.runAsync(() async {
    await tester.pumpWidget(app);
    await Future<void>.delayed(const Duration(milliseconds: 50));
  });
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
}

void main() {
  late Directory dir;
  late _Bridge bridge;
  setUp(() {
    dir = Directory.systemTemp.createTempSync('hspterm-trusted-start-');
    bridge = _Bridge();
    RustLib.initMock(api: bridge);
  });
  tearDown(() {
    RustLib.dispose();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  testWidgets(
    '信任本机 on: a cold start opens the workbench without the password field',
    (tester) async {
      // The fake answers with the codec's read-only view, as the real channel
      // does; wiping that view used to fail the attempt after a good decrypt.
      final gateway = UnlockTestGateway()..enabled = true;
      await _pumpStart(tester, _app(_existingVault(dir), gateway));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('vault-password')), findsNothing);
      expect(find.byKey(const ValueKey('nav-hosts')), findsOneWidget);
      expect(bridge.unlocked, [
        ('${dir.path}/hspterm.vault', '合成主密码', 'a' * 64),
      ]);
      expect(gateway.unprotects, 1);
      expect(gateway.removes, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    '信任本机 off: the cold start stays on the lock screen and creates nothing',
    (tester) async {
      final gateway = UnlockTestGateway();
      await _pumpStart(tester, _app(_existingVault(dir), gateway));
      await tester.pumpAndSettle();
      expect(find.text('输入已有主密码解锁配置库。'), findsOneWidget);
      expect(find.byKey(const ValueKey('vault-password')), findsOneWidget);
      expect(find.text('解锁配置库'), findsOneWidget);
      expect(find.byKey(const ValueKey('nav-hosts')), findsNothing);
      expect(bridge.unlocked, isEmpty);
      expect(gateway.unprotects, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a cache that no longer decrypts turns the switch off and returns to the manual unlock',
    (tester) async {
      final gateway = UnlockTestGateway()
        ..enabled = true
        ..unprotectError = PlatformException(code: 'credential_changed');
      await _pumpStart(tester, _app(_existingVault(dir), gateway));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('nav-hosts')), findsNothing);
      expect(find.byKey(const ValueKey('vault-password')), findsOneWidget);
      expect(find.textContaining('锁屏凭据已变更，信任本机已自动关闭'), findsOneWidget);
      expect(gateway.removed, ['a' * 64]);
      expect(gateway.enabled, false);
      // The manual path still works after the failed attempt.
      await tester.enterText(
        find.byKey(const ValueKey('vault-password')),
        '合成主密码',
      );
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('unlock-vault')));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('nav-hosts')), findsOneWidget);
      expect(bridge.unlocked, hasLength(1));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'cancelling the system verification falls back to the manual unlock and keeps the switch on',
    (tester) async {
      final gateway = UnlockTestGateway()
        ..enabled = true
        ..unprotectError = PlatformException(code: 'cancelled');
      await _pumpStart(tester, _app(_existingVault(dir), gateway));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('nav-hosts')), findsNothing);
      expect(find.byKey(const ValueKey('vault-password')), findsOneWidget);
      expect(find.textContaining('已取消系统验证；请输入主密码解锁。信任本机保持开启。'), findsOneWidget);
      expect(gateway.removes, 0);
      expect(gateway.enabled, true);
      // The manual path works, and the setting survives for the next launch.
      await tester.enterText(
        find.byKey(const ValueKey('vault-password')),
        '合成主密码',
      );
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('unlock-vault')));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      for (var i = 0; i < 5; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('nav-hosts')), findsOneWidget);
      expect(gateway.enabled, true);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a changed lock screen credential turns the switch off and says so',
    (tester) async {
      final gateway = UnlockTestGateway()
        ..enabled = true
        ..unprotectError = PlatformException(code: 'credential_changed');
      await _pumpStart(tester, _app(_existingVault(dir), gateway));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('nav-hosts')), findsNothing);
      expect(
        find.textContaining('锁屏凭据已变更，信任本机已自动关闭；请输入主密码解锁后重新开启。'),
        findsOneWidget,
      );
      expect(gateway.removed, ['a' * 64]);
      expect(gateway.enabled, false);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'no vault yet: nothing is attempted, the screen asks for a new master password',
    (tester) async {
      final gateway = UnlockTestGateway()..enabled = true;
      final missing = File('${dir.path}/hspterm.vault');
      await _pumpStart(tester, _app(missing, gateway));
      await tester.pumpAndSettle();
      expect(find.text('首次使用，请设置主密码。'), findsOneWidget);
      expect(bridge.hints, 0);
      expect(gateway.unprotects, 0);
      expect(missing.existsSync(), false);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'deleting the vault from the lock screen forgets the device cache first',
    (tester) async {
      final gateway = UnlockTestGateway()..enabled = true;
      // Skip the automatic attempt by starting disabled, then pretend the user
      // had trusted this device: the reset must clear it all the same.
      gateway.enabled = false;
      await _pumpStart(tester, _app(_existingVault(dir), gateway));
      await tester.pumpAndSettle();
      gateway.enabled = true;
      final forgotten = find.byKey(const ValueKey('vault-reset-forgotten'));
      await tester.ensureVisible(forgotten);
      await tester.tap(forgotten);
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
      expect(bridge.resets, 1);
      expect(gateway.removed, ['a' * 64]);
      expect(gateway.enabled, false);
      expect(find.text('设置主密码'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
