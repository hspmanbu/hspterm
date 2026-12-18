import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/frb_generated.dart' show RustLib, RustLibApi;
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/trusted_unlock.dart';

/// The device cache as the panel and the start-up attempt see it: counts
/// every platform operation, never touches a native library.
class UnlockTestGateway implements UnlockCacheGateway {
  UnlockTestGateway() {
    current = UnlockSource(scope: 'synthetic-scope', token: 'a' * 64);
  }
  late UnlockSource current;
  bool enabled = false, supports = true, secure = true;
  Object? verifyError, availableError, unprotectError;
  int reads = 0, protects = 0, removes = 0, unprotects = 0;
  Uint8List? received;
  Uint8List secret = Uint8List.fromList(utf8.encode('合成主密码'));
  final removed = <String>[];
  @override
  bool get supported => supports;
  @override
  String get protection => '合成设备凭据';
  @override
  String get principal => '此设备';
  @override
  Future<UnlockSource> source() async {
    reads++;
    return current;
  }

  @override
  Future<bool> available(String token) async {
    if (availableError != null) throw availableError!;
    return enabled;
  }

  @override
  Future<void> verify(UnlockSource original, String password) async {
    if (verifyError != null) throw verifyError!;
    if (original.scope != current.scope || original.token != current.token) {
      throw StateError('synthetic stale source');
    }
    if (password.isEmpty) throw StateError('synthetic empty password');
  }

  @override
  Future<void> protect(String token, Uint8List password) async {
    protects++;
    // The owned buffer itself: the test asserts the panel wiped it.
    received = password;
    secret = Uint8List.fromList(password);
    enabled = true;
  }

  @override
  Future<Uint8List> unprotect(String token) async {
    unprotects++;
    if (unprotectError != null) throw unprotectError!;
    return Uint8List.fromList(secret);
  }

  @override
  Future<void> remove(String token) async {
    removes++;
    removed.add(token);
    enabled = false;
  }

  @override
  Future<bool?> deviceSecure() async => secure ? true : false;
}

/// The four bridge calls the feature makes, without the native library.
class _Bridge extends Fake implements RustLibApi {
  _Bridge(this.token);
  final String token;
  int hints = 0;
  Object? hintError, unlockError;
  final unlocked = <(String, String, String)>[];
  @override
  Future<String> crateApiVaultUnlockHint({required String path}) async {
    hints++;
    if (hintError != null) throw hintError!;
    return token;
  }

  @override
  Future<void> crateApiUnlockExistingVault({
    required String path,
    required String password,
    required String token,
  }) async {
    if (unlockError != null) throw unlockError!;
    unlocked.add((path, password, token));
  }

  @override
  Future<String> crateApiSecureUnlockSource() async =>
      jsonEncode({'vault_scope': 'synthetic-scope', 'token': token});
}

Future<void> mount(WidgetTester tester, UnlockTestGateway gateway) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: TrustedUnlockSettingsPanel(
            gateway: gateway,
            run: (action) => action(),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Switch toggle(WidgetTester tester) =>
    tester.widget<Switch>(find.byKey(const ValueKey('trusted-unlock-switch')));

Future<void> confirmWithPassword(WidgetTester tester, String password) async {
  await tester.enterText(
    find.byKey(const ValueKey('trusted-unlock-master')),
    password,
  );
  await tester.tap(find.byKey(const ValueKey('trusted-unlock-consent')));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('settings switch', () {
    testWidgets(
      'off by default; the explicit warning is on the page and in the consent',
      (tester) async {
        final gateway = UnlockTestGateway();
        await mount(tester, gateway);
        expect(toggle(tester).value, false);
        expect(gateway.protects, 0);
        expect(find.text(trustedUnlockWarning), findsOneWidget);
        expect(
          find.byKey(const ValueKey('trusted-unlock-warning')),
          findsOneWidget,
        );
        expect(find.textContaining('不进入云同步与配置备份'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('trusted-unlock-switch')));
        await tester.pumpAndSettle();
        expect(find.text('开启信任本机？'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('trusted-unlock-consent-warning')),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets(
      'turning on verifies the master password and wipes the owned UTF-8 buffer; cancel saves nothing',
      (tester) async {
        final gateway = UnlockTestGateway();
        await mount(tester, gateway);
        await tester.tap(find.byKey(const ValueKey('trusted-unlock-switch')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(gateway.protects, 0);
        expect(toggle(tester).value, false);
        await tester.tap(find.byKey(const ValueKey('trusted-unlock-switch')));
        await tester.pumpAndSettle();
        await confirmWithPassword(tester, '合成主密码');
        expect(gateway.protects, 1);
        expect(gateway.received, isNotEmpty);
        expect(gateway.received!.every((b) => b == 0), isTrue);
        expect(toggle(tester).value, true);
        expect(
          find.byKey(const ValueKey('trusted-unlock-status')),
          findsOneWidget,
        );
        expect(find.textContaining('已开启信任本机'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets(
      'turning off deletes the stored material at once, without a dialog',
      (tester) async {
        final gateway = UnlockTestGateway()..enabled = true;
        await mount(tester, gateway);
        expect(toggle(tester).value, true);
        expect(find.textContaining('已开启：每次启动自动解锁'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('trusted-unlock-switch')));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(gateway.removes, 1);
        expect(gateway.removed, ['a' * 64]);
        expect(gateway.enabled, false);
        expect(toggle(tester).value, false);
        expect(find.textContaining('已关闭信任本机'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets(
      'failed authentication and a foreign source cannot store anything',
      (tester) async {
        final gateway = UnlockTestGateway()
          ..verifyError = StateError('synthetic authentication failure');
        await mount(tester, gateway);
        await tester.tap(find.byKey(const ValueKey('trusted-unlock-switch')));
        await tester.pumpAndSettle();
        await confirmWithPassword(tester, '合成主密码');
        expect(gateway.protects, 0);
        expect(
          find.byKey(const ValueKey('trusted-unlock-error')),
          findsOneWidget,
        );
        expect(toggle(tester).value, false);
        gateway.verifyError = null;
        // The vault changed under the page: the source read at load time is
        // stale, so even the right password of the new vault stores nothing.
        gateway.current = UnlockSource(
          scope: 'synthetic-foreign',
          token: 'b' * 64,
        );
        await tester.tap(find.byKey(const ValueKey('trusted-unlock-switch')));
        await tester.pumpAndSettle();
        await confirmWithPassword(tester, '合成主密码');
        expect(gateway.protects, 0);
        expect(gateway.received, isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets(
      'an unknown cache state is never shown as off; reload recovers',
      (tester) async {
        final gateway = UnlockTestGateway()
          ..availableError = StateError('synthetic damaged cache');
        await mount(tester, gateway);
        expect(toggle(tester).onChanged, isNull);
        expect(toggle(tester).value, false);
        expect(find.textContaining('尚未确认本机解锁状态'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('trusted-unlock-error')),
          findsOneWidget,
        );
        gateway.availableError = null;
        await tester.tap(find.byKey(const ValueKey('trusted-unlock-reload')));
        await tester.pumpAndSettle();
        expect(toggle(tester).onChanged, isNotNull);
        expect(
          find.byKey(const ValueKey('trusted-unlock-error')),
          findsNothing,
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets('a device without a lock screen cannot be trusted', (
      tester,
    ) async {
      final gateway = UnlockTestGateway()..secure = false;
      await mount(tester, gateway);
      expect(toggle(tester).onChanged, isNull);
      expect(
        find.byKey(const ValueKey('trusted-unlock-no-lock-screen')),
        findsOneWidget,
      );
      expect(gateway.protects, 0);
      await tester.pumpWidget(const SizedBox());
    });
    testWidgets(
      'platforms without a device credential store show no switch and call nothing',
      (tester) async {
        final gateway = UnlockTestGateway()..supports = false;
        await mount(tester, gateway);
        expect(gateway.reads, 0);
        expect(gateway.protects, 0);
        expect(
          find.byKey(const ValueKey('trusted-unlock-switch')),
          findsNothing,
        );
        expect(find.textContaining('仅在 Windows 与 Android 提供'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );
    test('exit waits for an admitted platform settings write and rejects new writes', () async {
      final model = LiveWorkbenchModel();
      final saving = Completer<void>();
      final write = model.runLocalSettings(() => saving.future);
      var closed = false;
      final closing = model.shutdown().then((_) => closed = true);
      await Future<void>.delayed(Duration.zero);
      expect(closed, false);
      await expectLater(model.runLocalSettings(() async {}), throwsStateError);
      saving.complete();
      await write;
      await closing;
      expect(closed, true);
      model.dispose();
    });
  });
  group('native gateways', () {
    test('a null availability or unprotect response is an unknown state, never a default', () async {
      for (final channel in [windowsUnlockChannel, androidUnlockChannel]) {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(channel, (_) async => null);
        try {
          await expectLater(
            channel == windowsUnlockChannel
                ? const NativeWindowsUnlockGateway().available('a' * 64)
                : const NativeAndroidUnlockGateway().available('a' * 64),
            throwsStateError,
          );
          await expectLater(
            channel == windowsUnlockChannel
                ? const NativeWindowsUnlockGateway().unprotect('a' * 64)
                : const NativeAndroidUnlockGateway().unprotect('a' * 64),
            throwsStateError,
          );
        } finally {
          messenger.setMockMethodCallHandler(channel, null);
        }
      }
    });
    test('the Android gateway speaks the platform channel with the vault token only', () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(androidUnlockChannel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'secure':
            return true;
          case 'available':
            return false;
          case 'unprotect':
            return Uint8List.fromList(utf8.encode('合成'));
          default:
            return null;
        }
      });
      const gateway = NativeAndroidUnlockGateway();
      try {
        expect(await gateway.deviceSecure(), true);
        expect(await gateway.available('c' * 64), false);
        expect(utf8.decode(await gateway.unprotect('c' * 64)), '合成');
        await gateway.protect('c' * 64, Uint8List.fromList(utf8.encode('x')));
        await gateway.remove('c' * 64);
        expect(calls.map((c) => c.method), [
          'secure',
          'available',
          'unprotect',
          'protect',
          'remove',
        ]);
        for (final call in calls.where((c) => c.method != 'secure')) {
          expect((call.arguments as Map)['token'], 'c' * 64);
        }
        expect(calls[3].arguments['password'], isA<Uint8List>());
      } finally {
        messenger.setMockMethodCallHandler(androidUnlockChannel, null);
      }
    });
  });
  group('start-up attempt', () {
    late _Bridge bridge;
    setUp(() {
      bridge = _Bridge('d' * 64);
      RustLib.initMock(api: bridge);
    });
    tearDown(() => RustLib.dispose());
    test(
      'no cache: unavailable, nothing removed, the vault is untouched',
      () async {
        final gateway = UnlockTestGateway();
        final outcome = await tryTrustedUnlock(
          '/fixture.vault',
          gateway: gateway,
        );
        expect(outcome.result, TrustedUnlock.unavailable);
        expect(bridge.hints, 1);
        expect(bridge.unlocked, isEmpty);
        expect(gateway.unprotects, 0);
        expect(gateway.removes, 0);
      },
    );
    test('a supported cache opens the existing vault with the sealed password and the salt token', () async {
      final gateway = UnlockTestGateway()..enabled = true;
      final outcome = await tryTrustedUnlock(
        '/fixture.vault',
        gateway: gateway,
      );
      expect(outcome.result, TrustedUnlock.opened);
      expect(bridge.unlocked, [('/fixture.vault', '合成主密码', 'd' * 64)]);
      expect(gateway.removes, 0);
    });
    test(
      'a decryption failure deletes the cache and reports the manual path',
      () async {
        final gateway = UnlockTestGateway()
          ..enabled = true
          ..unprotectError = PlatformException(code: 'invalidated');
        final outcome = await tryTrustedUnlock(
          '/fixture.vault',
          gateway: gateway,
        );
        expect(outcome.result, TrustedUnlock.failed);
        expect(outcome.message, contains('信任本机已自动关闭'));
        expect(gateway.removed, ['d' * 64]);
      },
    );
    test('a changed device credential is named', () async {
      final gateway = UnlockTestGateway()
        ..enabled = true
        ..unprotectError = PlatformException(code: 'credential_changed');
      final outcome = await tryTrustedUnlock(
        '/fixture.vault',
        gateway: gateway,
      );
      expect(outcome.result, TrustedUnlock.failed);
      expect(outcome.message, contains('设备锁屏已更改'));
      expect(gateway.removes, 1);
    });
    test('a vault that no longer matches the token fails closed and clears the cache', () async {
      final gateway = UnlockTestGateway()..enabled = true;
      bridge.unlockError = StateError('原配置文件已改变');
      final outcome = await tryTrustedUnlock(
        '/fixture.vault',
        gateway: gateway,
      );
      expect(outcome.result, TrustedUnlock.failed);
      expect(outcome.message, contains('信任本机已自动关闭'));
      expect(gateway.removes, 1);
    });
    test('an unreadable vault leaves no trace behind either', () async {
      final gateway = UnlockTestGateway()..enabled = true;
      bridge.hintError = StateError('not a vault');
      final outcome = await tryTrustedUnlock(
        '/fixture.vault',
        gateway: gateway,
      );
      expect(outcome.result, TrustedUnlock.failed);
      expect(gateway.removes, 0);
    });
    test('an unsupported platform never asks for the token', () async {
      final gateway = UnlockTestGateway()..supports = false;
      final outcome = await tryTrustedUnlock(
        '/fixture.vault',
        gateway: gateway,
      );
      expect(outcome.result, TrustedUnlock.unavailable);
      expect(bridge.hints, 0);
    });
    test(
      'an empty or non-UTF-8 cache is refused before the vault is touched',
      () async {
        for (final secret in [
          <int>[],
          [0xff, 0xfe, 0xfd],
        ]) {
          final gateway = UnlockTestGateway()
            ..enabled = true
            ..secret = Uint8List.fromList(secret);
          final outcome = await tryTrustedUnlock(
            '/fixture.vault',
            gateway: gateway,
          );
          expect(outcome.result, TrustedUnlock.failed);
          expect(bridge.unlocked, isEmpty);
          expect(gateway.removes, 1);
        }
      },
    );
  });
}
