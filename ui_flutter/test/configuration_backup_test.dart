import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/workbench/configuration_backup.dart';
import 'package:hspterm/workbench/configuration_backup_panel.dart';

Map<String, dynamic> fixture({
  String mode = 'merge',
  bool withQuickCommands = false,
}) => {
  'vault_scope': 'synthetic-vault-scope',
  'revision': 'synthetic-revision',
  'mode': mode,
  'local_hosts': 1,
  'incoming_hosts': 2,
  'items': [
    for (final (id, local, remote, state) in [
      ('host-existing', true, true, 'conflict'),
      ('host-new', false, true, 'added'),
      ('host-local', true, false, 'local_only'),
    ])
      {
        'id': id,
        'label': '合成 $id',
        'category': 'SSH 主机及关联配置',
        'state': state,
        'local_present': local,
        'incoming_present': remote,
        'default_incoming': mode == 'replace' || !local,
        'local_summary': local ? 'fixture@local:22 · 认证材料不显示' : null,
        'incoming_summary': remote ? 'fixture@remote:22 · 认证材料不显示' : null,
        'sensitive_change': true,
      },
    // What the native preview returns for a device that has quick commands
    // and a plaintext file (which never carries them): the ordinary
    // category rule labels the unit local-only, like any other local-only
    // unit. The default is the one exception: a backup that does not carry
    // quick commands never pre-selects the unit, in either mode, because
    // checking it would remove the device's own entries.
    if (withQuickCommands)
      {
        'id': 'quick-commands-v1',
        'label': '快捷命令',
        'category': '用户配置',
        'state': 'local_only',
        'local_present': true,
        'incoming_present': false,
        'default_incoming': false,
        'local_summary': '快捷命令 2 条；命令正文不显示在预览或诊断中',
        'incoming_summary': null,
        'sensitive_change': false,
      },
  ],
};
ConfigurationRestore restoreFixture({
  String mode = 'merge',
  bool withQuickCommands = false,
}) => ConfigurationRestore(
  jsonEncode({
    'ticket': 'synthetic-ticket',
    'preview': fixture(mode: mode, withQuickCommands: withQuickCommands),
  }),
);

/// Counts of a validated plaintext file, as the native `quick_commands`-aware
/// summary reports them: a plaintext file never carries quick commands.
Map<String, dynamic> plaintextCounts({bool quickCommands = false}) => {
  'hosts': 3,
  'groups': 2,
  'private_keys': 2,
  'passwords': 1,
  'trust': 4,
  'bookmarks': true,
  'history': false,
  'fonts': 0,
  'sync_settings': false,
  'quick_commands': quickCommands,
};

class _Gateway implements ConfigurationBackupGateway {
  int applies = 0, exports = 0, plaintextExports = 0, plaintextPrepares = 0;
  final cancelled = <String>[];
  List<String>? chosen;
  String? plaintextMode;
  Object? loadError, plaintextError;
  Completer<ConfigurationRestore>? preparing;
  @override
  Future<ConfigurationPreview> summary() async {
    if (loadError != null) throw loadError!;
    return ConfigurationPreview(fixture());
  }

  @override
  Future<void> export(
    ConfigurationPreview source,
    String path,
    String password,
    String backupPassword,
  ) async {
    exports++;
  }

  @override
  Future<ConfigurationRestore> prepare(
    String path,
    String password,
    String mode,
  ) => preparing?.future ?? Future.value(restoreFixture(mode: mode));
  @override
  Future<ConfigurationRestore> repreview(String ticket, String mode) async =>
      restoreFixture(mode: mode);
  @override
  Future<void> apply(
    String ticket,
    List<String> incoming,
    String password,
  ) async {
    applies++;
    chosen = incoming;
  }

  @override
  Future<void> cancel(String ticket) async {
    cancelled.add(ticket);
  }

  @override
  Future<void> exportPlaintext(ConfigurationPreview source, String path) async {
    if (plaintextError != null) throw plaintextError!;
    plaintextExports++;
  }

  @override
  Future<PlaintextBackupSummary> plaintextSummary(String path) async {
    if (plaintextError != null) throw plaintextError!;
    return PlaintextBackupSummary(plaintextCounts());
  }

  /// The native preview of a plaintext file against a device that has quick
  /// commands: the file never carries them, so the unit is local-only.
  @override
  Future<ConfigurationRestore> preparePlaintext(
    String path,
    String mode,
  ) async {
    plaintextPrepares++;
    plaintextMode = mode;
    return restoreFixture(mode: mode, withQuickCommands: true);
  }
}

class _Files implements ConfigurationBackupFiles {
  @override
  Future<String?> open() async => 'synthetic-selected-backup.hspbackup';
  @override
  Future<String?> openPlaintext() async => 'synthetic-selected-backup.hspplain';
  @override
  Future<bool> producePlaintext(
    Future<void> Function(String path) write,
  ) async {
    produced.add(path);
    await write(path);
    return true;
  }

  @override
  Future<String?> save() async => 'synthetic-output-backup.hspbackup';
  @override
  Future<void> finish(String location) async {
    finished.add(location);
  }

  final finished = <String>[];
  final produced = <String>[];
  String path = 'synthetic-output-backup.hspplain';
}

void main() {
  test(
    'plaintext summary reads quick_commands and states it after sync settings',
    () {
      final plain = PlaintextBackupSummary(plaintextCounts());
      expect(plain.quickCommands, isFalse);
      expect(plain.describe(), contains('不包含同步设置（需重新配置）、不包含快捷命令（仅加密备份包含）'));
      // Only a file that somehow carries the record would omit the note.
      expect(
        PlaintextBackupSummary(plaintextCounts(quickCommands: true)).describe(),
        isNot(contains('快捷命令')),
      );
      // The field is part of the native contract, like every other count.
      final incomplete = plaintextCounts()..remove('quick_commands');
      expect(
        () => PlaintextBackupSummary(incomplete),
        throwsA(isA<TypeError>()),
      );
    },
  );
  test(
    'merge defaults, per-item selection, mode preview and one explicit apply',
    () async {
      final gateway = _Gateway();
      var refreshed = 0;
      final c = ConfigurationBackupController(
        gateway: gateway,
        onRestored: () async {
          refreshed++;
        },
      );
      final owner = c.attach();
      await c.load();
      await c.prepare(owner, 'synthetic-backup', 'synthetic-password', 'merge');
      expect(c.selectedIncoming, {'host-new'});
      expect(gateway.applies, 0);
      await c.mode(owner, 'replace');
      expect(c.selectedIncoming.length, 3);
      c.select('host-local', false);
      final source = c.preview!;
      final chosen = Set<String>.of(c.selectedIncoming);
      await c.apply(owner, source, chosen, 'synthetic-master');
      expect(gateway.applies, 1);
      expect(gateway.chosen!.toSet(), {'host-existing', 'host-new'});
      expect(refreshed, 1);
      expect(c.preview, isNull);
      expect(c.committed, true);
      await c.shutdown();
      c.dispose();
    },
  );
  test('committed restore with refresh failure cannot invite a second restore submission', () async {
    final gateway = _Gateway();
    var fail = true;
    final c = ConfigurationBackupController(
      gateway: gateway,
      onRestored: () async {
        if (fail) throw StateError('synthetic refresh failure');
      },
    );
    final owner = c.attach();
    await c.prepare(owner, 'synthetic-backup', 'synthetic-password', 'merge');
    await c.apply(
      owner,
      c.preview!,
      Set.of(c.selectedIncoming),
      'synthetic-master',
    );
    expect(c.committed, true);
    expect(c.preview, isNull);
    expect(c.error, contains('恢复已经提交'));
    expect(gateway.applies, 1);
    fail = false;
    await c.refreshCommitted();
    expect(gateway.applies, 1);
    expect(c.error, isNull);
    await c.shutdown();
    c.dispose();
  });
  test('leaving during native decrypt retires the late ticket and shutdown waits for cleanup', () async {
    final gateway = _Gateway()..preparing = Completer<ConfigurationRestore>();
    final c = ConfigurationBackupController(
      gateway: gateway,
      onRestored: () async {},
    );
    final owner = c.attach();
    final loading = c.prepare(
      owner,
      'synthetic-backup',
      'synthetic-password',
      'merge',
    );
    c.detach(owner);
    var closed = false;
    final closing = c.shutdown().then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, false);
    gateway.preparing!.complete(restoreFixture());
    await loading;
    await closing;
    expect(c.preview, isNull);
    expect(gateway.cancelled, ['synthetic-ticket']);
    expect(gateway.applies, 0);
    c.dispose();
  });
  test(
    'changed selection or replaced preview invalidates a frozen confirmation',
    () async {
      final gateway = _Gateway();
      final c = ConfigurationBackupController(
        gateway: gateway,
        onRestored: () async {},
      );
      final owner = c.attach();
      await c.prepare(owner, 'synthetic-backup', 'synthetic-password', 'merge');
      final old = c.preview!;
      final selected = Set.of(c.selectedIncoming);
      c.selectAll(true);
      await c.apply(owner, old, selected, 'synthetic-master');
      expect(gateway.applies, 0);
      expect(c.error, contains('原恢复选择已改变'));
      await c.closePreview();
      expect(gateway.cancelled, ['synthetic-ticket']);
      await c.shutdown();
      c.dispose();
    },
  );
  testWidgets(
    'failed read disables export and preview choices remain navigable at narrow width',
    (tester) async {
      tester.view.physicalSize = const Size(640, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final gateway = _Gateway()
        ..loadError = StateError('synthetic unreadable config');
      final c = ConfigurationBackupController(
        gateway: gateway,
        onRestored: () async {},
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ConfigurationBackupPanel(controller: c, files: _Files()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<FilledButton>(find.byKey(const ValueKey('backup-export')))
            .onPressed,
        isNull,
      );
      expect(find.byKey(const ValueKey('backup-error')), findsOneWidget);
      gateway.loadError = null;
      await c.load();
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('backup-open')));
      await tester.tap(find.byKey(const ValueKey('backup-open')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('backup-file-password')),
        'synthetic-password',
      );
      await tester.tap(find.byKey(const ValueKey('backup-password-submit')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('backup-differences')), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const ValueKey('backup-cancel-preview')),
      );
      await tester.tap(find.byKey(const ValueKey('backup-cancel-preview')));
      await tester.pumpAndSettle();
      expect(gateway.applies, 0);
      expect(c.preview, isNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await c.shutdown();
      c.dispose();
    },
  );
  testWidgets(
    'unprotected export needs the explicit risk acknowledgement and reports the produced path',
    (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final gateway = _Gateway();
      final files = _Files();
      final c = ConfigurationBackupController(
        gateway: gateway,
        onRestored: () async {},
      );
      await c.load();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ConfigurationBackupPanel(controller: c, files: files),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('backup-export-plaintext')),
      );
      await tester.tap(find.byKey(const ValueKey('backup-export-plaintext')));
      await tester.pumpAndSettle();
      expect(find.text('导出无密码备份？'), findsOneWidget);
      expect(find.textContaining('任何拿到该文件的人'), findsOneWidget);
      // Next to the sync-settings note: the file never carries quick commands.
      expect(find.textContaining('不包含同步设置（需重新配置）'), findsOneWidget);
      expect(find.textContaining('不包含快捷命令（仅加密备份包含）'), findsOneWidget);
      final confirm = find.byKey(
        const ValueKey('backup-plaintext-export-confirm'),
      );
      expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
      await tester.tap(find.byKey(const ValueKey('backup-plaintext-ack')));
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(gateway.plaintextExports, 1);
      expect(files.produced, ['synthetic-output-backup.hspplain']);
      expect(gateway.exports, 0, reason: 'the encrypted export is untouched');
      expect(c.status, contains('请存放在安全位置'));
      expect(c.status, contains('恢复后建议删除'));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await c.shutdown();
      c.dispose();
    },
  );
  testWidgets(
    'unprotected restore: validate, counts, replace preview, master password, delete reminder',
    (tester) async {
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final gateway = _Gateway();
      final files = _Files();
      final c = ConfigurationBackupController(
        gateway: gateway,
        onRestored: () async {},
      );
      await c.load();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ConfigurationBackupPanel(controller: c, files: files),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const ValueKey('backup-open-plaintext')),
      );
      await tester.tap(find.byKey(const ValueKey('backup-open-plaintext')));
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('从无密码备份恢复'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('3 个主机（2 个分组）'), findsOneWidget);
      expect(find.textContaining('2 个私钥、1 个密码凭据'), findsOneWidget);
      expect(find.textContaining('不包含同步设置'), findsOneWidget);
      expect(
        find.textContaining('不包含同步设置（需重新配置）、不包含快捷命令（仅加密备份包含）'),
        findsOneWidget,
        reason: 'stated right after the sync-settings note',
      );
      expect(gateway.plaintextPrepares, 0, reason: 'counts before any preview');
      await tester.tap(find.byKey(const ValueKey('backup-plaintext-continue')));
      await tester.pumpAndSettle();
      expect(gateway.plaintextPrepares, 1);
      expect(gateway.plaintextMode, 'replace');
      expect(find.byKey(const ValueKey('backup-differences')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('backup-plaintext-source')),
        findsOneWidget,
      );
      // The device's own quick commands (absent from the plaintext file) are
      // listed as a local-only unit by the ordinary category rule, with the
      // count-only summary and no command text.
      expect(find.textContaining('快捷命令 · 仅本机存在'), findsOneWidget);
      expect(find.textContaining('快捷命令 2 条'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('backup-item-quick-commands-v1')),
          matching: find.textContaining('不存在（采用备份将移除本机项）'),
        ),
        findsOneWidget,
        reason: 'the per-item hint still explains what a check would do',
      );
      // Replace pre-selects the three host units only. A unit the file does
      // not carry is never pre-selected for removal, so the device's own
      // quick commands survive the default selection; checking the unit is
      // the explicit way to delete them, and the hint above the list stays
      // true for that case.
      expect(c.selectedIncoming, {
        'host-existing',
        'host-new',
        'host-local',
      }, reason: 'replace defaults without quick commands');
      c.select('quick-commands-v1', true);
      expect(c.selectedIncoming, contains('quick-commands-v1'));
      c.select('quick-commands-v1', false);
      expect(c.selectedIncoming, isNot(contains('quick-commands-v1')));
      await tester.ensureVisible(find.byKey(const ValueKey('backup-apply')));
      await tester.tap(find.byKey(const ValueKey('backup-apply')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('backup-confirm-restore')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('backup-current-password')),
        'synthetic-master',
      );
      await tester.tap(find.byKey(const ValueKey('backup-password-submit')));
      await tester.pumpAndSettle();
      expect(gateway.applies, 1);
      expect(c.committed, true);
      expect(c.status, contains('请现在删除该明文备份文件'));
      expect(c.plaintextPreview, false);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await c.shutdown();
      c.dispose();
    },
  );
  test(
    'unreadable unprotected file shows the controller error and no preview',
    () async {
      final gateway = _Gateway()
        ..plaintextError = StateError('synthetic corrupt file');
      final c = ConfigurationBackupController(
        gateway: gateway,
        onRestored: () async {},
      );
      final owner = c.attach();
      await c.inspectPlaintext('synthetic-backup.hspplain');
      expect(c.plaintext, isNull);
      expect(c.error, contains('synthetic corrupt file'));
      await c.preparePlaintext(owner, 'synthetic-backup.hspplain', 'replace');
      expect(c.plaintextPreview, true);
      expect(c.preview, isNotNull);
      await c.closePreview();
      expect(c.plaintextPreview, false);
      expect(c.status, contains('无密码备份文件仍保留'));
      await c.shutdown();
      c.dispose();
    },
  );
  test('a backup without quick commands never pre-selects the unit in either mode; an explicit check does', () async {
    final gateway = _Gateway();
    final c = ConfigurationBackupController(
      gateway: gateway,
      onRestored: () async {},
    );
    final owner = c.attach();
    for (final mode in ['merge', 'replace']) {
      await c.preparePlaintext(owner, 'synthetic-backup.hspplain', mode);
      // Every other unit follows the mode: replace takes the backup side
      // of all three host units, merge only the one this device lacks.
      expect(c.selectedIncoming, {
        'host-new',
        if (mode == 'replace') ...{'host-existing', 'host-local'},
      }, reason: mode);
      expect(c.selectedIncoming, isNot(contains('quick-commands-v1')));
      expect(c.hasChanges, isTrue, reason: 'other units still change');
      // Checking the unit is the explicit way to delete the local entries.
      c.select('quick-commands-v1', true);
      expect(c.selectedIncoming, contains('quick-commands-v1'));
      c.select('quick-commands-v1', false);
      expect(c.selectedIncoming, isNot(contains('quick-commands-v1')));
      await c.closePreview();
    }
    await c.shutdown();
    c.dispose();
  });
}
