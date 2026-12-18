import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/backend.dart';
import 'package:hspterm/workbench/trusted_unlock.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Windows real DPAPI cache is Vault-bound and contains no synthetic master plaintext',
    (tester) async {
      await initializeRust();
      final dir = await Directory.systemTemp.createTemp('hspterm-real-dpapi-');
      final path = '${dir.path}/fixture.vault';
      const master = 'synthetic-real-Windows-DPAPI-master';
      const gateway = NativeWindowsUnlockGateway();
      String? token0;
      try {
        await tester.pumpWidget(const MaterialApp(home: SizedBox()));
        await rust.createConfigurationVault(path: path, password: master);
        final source = await gateway.source();
        token0 = source.token;
        expect(
          await gateway.available(source.token),
          false,
          reason: 'Fixture must not replace an existing cache',
        );
        await gateway.verify(source, master);
        final password = Uint8List.fromList(utf8.encode(master));
        try {
          // Windows DPAPI has one mode; the argument is the Android switch.
          await gateway.protect(
            source.token,
            password,
            mode: UnlockMode.system,
          );
        } finally {
          password.fillRange(0, password.length, 0);
        }
        expect(await gateway.available(source.token), true);
        final cache = File(
          '${Platform.environment['LOCALAPPDATA']}/HSPTerm/SecureUnlock/${source.token}.dpapi',
        );
        final encrypted = await cache.readAsBytes();
        expect(
          utf8.decode(encrypted, allowMalformed: true),
          isNot(contains(master)),
        );
        final token = source.token;
        Future<void> open() async => openVaultWithCachedPassword(
          path,
          token: token,
          bytes: await gateway.unprotect(token),
        );
        await open();
        expect((await gateway.source()).token, token);
        await gateway.remove(token);
        expect(await gateway.available(token), false);
        await expectLater(open(), throwsA(anything));
        expect(await File(path).exists(), true);
      } finally {
        if (token0 != null) await gateway.remove(token0);
        await tester.pumpWidget(const SizedBox());
        // Rust still owns the last opened database on Windows; process exit
        // releases its handle. Do not force-delete an in-use fixture database.
        if (!Platform.isWindows) await dir.delete(recursive: true);
      }
    },
    skip: !Platform.isWindows,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
