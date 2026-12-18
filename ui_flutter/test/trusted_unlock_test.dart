import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/frb_generated.dart' show RustLib, RustLibApi;
import 'package:hspterm/run_log.dart';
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

  /// Whether the platform prompt can guard a key (Android 11+ with a lock
  /// screen); false makes the device one without a lock screen.
  bool systemAuth = true;

  /// What `unprotect` hands back: the codec's read-only view by default, as
  /// the real channel does.
  bool unmodifiable = true;
  Object? verifyError, availableError, unprotectError, protectError;
  int reads = 0, protects = 0, removes = 0, unprotects = 0;
  UnlockMode? protectedWith, modeOf;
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
  Future<UnlockCapabilities> capabilities() async => UnlockCapabilities(
    systemAuth: systemAuth && secure,
    plainAllowed: !secure,
    blocker: secure && !systemAuth ? 'api_level' : null,
  );

  @override
  Future<bool> available(String token) async {
    if (availableError != null) throw availableError!;
    return enabled;
  }

  @override
  Future<UnlockMode?> mode(String token) async => enabled ? modeOf : null;

  @override
  Future<void> verify(UnlockSource original, String password) async {
    if (verifyError != null) throw verifyError!;
    if (original.scope != current.scope || original.token != current.token) {
      throw StateError('synthetic stale source');
    }
    if (password.isEmpty) throw StateError('synthetic empty password');
  }

  @override
  Future<void> protect(
    String token,
    Uint8List password, {
    required UnlockMode mode,
  }) async {
    protects++;
    // The owned buffer itself: the test asserts the panel wiped it.
    received = password;
    if (protectError != null) throw protectError!;
    secret = Uint8List.fromList(password);
    modeOf = mode;
    protectedWith = mode;
    enabled = true;
  }

  @override
  Future<Uint8List> unprotect(String token) async {
    unprotects++;
    if (unprotectError != null) throw unprotectError!;
    final copy = Uint8List.fromList(secret);
    return unmodifiable ? copy.asUnmodifiableView() : copy;
  }

  @override
  Future<void> remove(String token) async {
    removes++;
    removed.add(token);
    enabled = false;
    modeOf = null;
  }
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
        expect(gateway.protectedWith, UnlockMode.system);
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
    testWidgets(
      'a device without a lock screen offers only the direct mode, with its warning',
      (tester) async {
        final gateway = UnlockTestGateway()..secure = false;
        await mount(tester, gateway);
        expect(toggle(tester).onChanged, isNotNull);
        expect(find.text(trustedUnlockNoLockScreenWarning), findsOneWidget);
        expect(
          find.byKey(const ValueKey('trusted-unlock-no-lock-screen')),
          findsOneWidget,
        );
        expect(find.textContaining('不做任何系统验证'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('trusted-unlock-switch')));
        await tester.pumpAndSettle();
        expect(find.text('开启无锁屏直接解锁？'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('trusted-unlock-consent-warning')),
          findsOneWidget,
        );
        expect(find.text('仍然开启'), findsOneWidget);
        await confirmWithPassword(tester, '合成主密码');
        expect(gateway.protects, 1);
        expect(gateway.protectedWith, UnlockMode.plain);
        expect(toggle(tester).value, true);
        expect(find.textContaining('已开启无锁屏直接解锁'), findsOneWidget);
        expect(find.textContaining('已开启（无锁屏直接解锁）'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets(
      'a lock screen on an Android without the system prompt cannot be trusted',
      (tester) async {
        final gateway = UnlockTestGateway()..systemAuth = false;
        await mount(tester, gateway);
        expect(toggle(tester).onChanged, isNull);
        expect(
          find.byKey(const ValueKey('trusted-unlock-unavailable')),
          findsOneWidget,
        );
        expect(find.textContaining('Android 版本低于 11'), findsOneWidget);
        expect(gateway.protects, 0);
        await tester.pumpWidget(const SizedBox());
      },
    );
    testWidgets(
      'a cancelled system prompt while enabling stores nothing and leaves the switch off',
      (tester) async {
        final gateway = UnlockTestGateway()
          ..protectError = PlatformException(code: 'cancelled');
        await mount(tester, gateway);
        await tester.tap(find.byKey(const ValueKey('trusted-unlock-switch')));
        await tester.pumpAndSettle();
        await confirmWithPassword(tester, '合成主密码');
        expect(gateway.protects, 1);
        expect(gateway.enabled, false);
        expect(toggle(tester).value, false);
        expect(find.textContaining('已取消系统验证，未开启信任本机'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('trusted-unlock-error')),
          findsNothing,
        );
        await tester.pumpWidget(const SizedBox());
      },
    );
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
          case 'capabilities':
            return {
              'lockScreen': true,
              'systemAuth': true,
              'plainAllowed': false,
              'blocker': null,
            };
          case 'available':
            return true;
          case 'mode':
            return 'system';
          case 'unprotect':
            return Uint8List.fromList(utf8.encode('合成'));
          default:
            return null;
        }
      });
      const gateway = NativeAndroidUnlockGateway();
      try {
        final capabilities = await gateway.capabilities();
        expect(capabilities.systemAuth, true);
        expect(capabilities.plainAllowed, false);
        expect(capabilities.blocker, isNull);
        expect(await gateway.available('c' * 64), true);
        expect(await gateway.mode('c' * 64), UnlockMode.system);
        expect(utf8.decode(await gateway.unprotect('c' * 64)), '合成');
        await gateway.protect(
          'c' * 64,
          Uint8List.fromList(utf8.encode('x')),
          mode: UnlockMode.plain,
        );
        await gateway.remove('c' * 64);
        expect(calls.map((c) => c.method), [
          'capabilities',
          'available',
          'mode',
          'unprotect',
          'protect',
          'remove',
        ]);
        for (final call in calls.where((c) => c.method != 'capabilities')) {
          expect((call.arguments as Map)['token'], 'c' * 64);
        }
        expect(calls[4].arguments['password'], isA<Uint8List>());
        expect(calls[4].arguments['mode'], 'plain');
      } finally {
        messenger.setMockMethodCallHandler(androidUnlockChannel, null);
      }
    });
    test(
      'a malformed capabilities answer is an unknown state, never a default',
      () async {
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        for (final answer in [
          null,
          {'systemAuth': 'yes', 'plainAllowed': false},
          {'systemAuth': true},
        ]) {
          messenger.setMockMethodCallHandler(
            androidUnlockChannel,
            (_) async => answer,
          );
          try {
            await expectLater(
              const NativeAndroidUnlockGateway().capabilities(),
              throwsStateError,
            );
          } finally {
            messenger.setMockMethodCallHandler(androidUnlockChannel, null);
          }
        }
      },
    );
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
      expect(outcome.message, contains('锁屏凭据已变更'));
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
    test('a cancelled system verification keeps the cache and reports the manual path', () async {
      final gateway = UnlockTestGateway()..enabled = true;
      gateway.unprotectError = PlatformException(code: 'cancelled');
      final outcome = await tryTrustedUnlock(
        '/fixture.vault',
        gateway: gateway,
      );
      expect(outcome.result, TrustedUnlock.fallback);
      expect(outcome.reason, 'cancelled');
      expect(outcome.message, contains('已取消系统验证'));
      expect(outcome.message, contains('信任本机保持开启'));
      expect(gateway.removes, 0);
      expect(gateway.enabled, true);
      expect(bridge.unlocked, isEmpty);
    });
    test(
      'a prompt that did not pass or could not be shown keeps the cache too',
      () async {
        for (final code in [
          'auth_failed',
          'prompt_unavailable',
          'activity_gone',
          'keystore',
          'io',
        ]) {
          final gateway = UnlockTestGateway()
            ..enabled = true
            ..unprotectError = PlatformException(code: code);
          final outcome = await tryTrustedUnlock(
            '/fixture.vault',
            gateway: gateway,
          );
          expect(outcome.result, TrustedUnlock.fallback, reason: code);
          expect(outcome.reason, code);
          expect(gateway.removes, 0, reason: code);
          expect(gateway.enabled, true, reason: code);
        }
      },
    );
    test(
      'a record of the previous build is retired with its own sentence',
      () async {
        final gateway = UnlockTestGateway()
          ..enabled = true
          ..unprotectError = PlatformException(code: 'legacy_record');
        final outcome = await tryTrustedUnlock(
          '/fixture.vault',
          gateway: gateway,
        );
        expect(outcome.result, TrustedUnlock.failed);
        expect(outcome.message, contains('来自旧版本'));
        expect(outcome.reason, 'legacy_record');
        expect(gateway.removed, ['d' * 64]);
      },
    );
    test('a lock screen set later retires the direct-mode record', () async {
      final gateway = UnlockTestGateway()
        ..enabled = true
        ..unprotectError = PlatformException(code: 'lock_screen_added');
      final outcome = await tryTrustedUnlock(
        '/fixture.vault',
        gateway: gateway,
      );
      expect(outcome.result, TrustedUnlock.failed);
      expect(outcome.message, contains('设备已设置锁屏'));
      expect(gateway.removed, ['d' * 64]);
    });
    test('every stage reaches the run log with fixed words only', () async {
      AppRunLog.instance.clear();
      final gateway = UnlockTestGateway()..enabled = true;
      final opened = await tryTrustedUnlock('/fixture.vault', gateway: gateway);
      expect(opened.reason, 'opened');
      gateway.unprotectError = PlatformException(code: 'cancelled');
      final cancelled = await tryTrustedUnlock(
        '/fixture.vault',
        gateway: gateway,
      );
      expect(cancelled.reason, 'cancelled');
      final exported = AppRunLog.instance.export('');
      expect(
        exported,
        contains('ui.trustedUnlock kind=trusted_unlock reason=available'),
      );
      expect(
        exported,
        contains('ui.trustedUnlock kind=trusted_unlock reason=opened'),
      );
      expect(
        exported,
        contains('ui.trustedUnlock kind=trusted_unlock reason=cancelled'),
      );
      expect(exported, isNot(contains('合成主密码')));
      expect(exported, isNot(contains('/fixture.vault')));
      expect(exported, isNot(contains('d' * 64)));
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
