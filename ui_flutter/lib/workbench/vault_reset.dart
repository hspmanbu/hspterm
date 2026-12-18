import 'dart:async';

import 'package:flutter/material.dart';

import '../prototype/design.dart';
import '../src/rust/api.dart' as rust;
import 'trusted_unlock.dart';

/// What "reset the master password" really does. The Vault key is derived
/// from the master password, so without it nothing can be re-keyed: the
/// configuration database is deleted and a new one is created from the
/// lock screen. Abstracted so widget tests drive the confirmation flow
/// without a native library.
abstract interface class VaultResetGateway {
  /// Removes the device-protected unlock cache ("信任本机": Windows DPAPI,
  /// Android Keystore) that belongs to the vault at [path]. Best effort: it
  /// only prevents an orphaned cache.
  Future<void> forgetUnlockCache(String path);

  /// Closes the open vault (if any) and deletes the vault file. Every host,
  /// credential, key, trust, bookmark, history and sync setting is gone.
  Future<void> reset(String path);
}

class NativeVaultResetGateway implements VaultResetGateway {
  const NativeVaultResetGateway({this.unlock});

  /// The unlock cache gateway; defaults to the platform's. Tests substitute
  /// a fake to prove the cache goes before the vault does.
  final UnlockCacheGateway? unlock;

  @override
  Future<void> forgetUnlockCache(String path) async {
    final gateway = unlock ?? platformUnlockCacheGateway();
    if (!gateway.supported) return;
    // The public hint identifies the vault by its salt; the platform cache
    // is keyed by the same token.
    final token = await rust.vaultUnlockHint(path: path);
    await gateway.remove(token);
  }

  @override
  Future<void> reset(String path) => rust.resetConfigurationVault(path: path);
}

/// Outcome of the first reset dialog.
enum VaultResetChoice { cancelled, exportPlaintext, confirm }

const vaultResetConsequences =
    '将删除且无法恢复：所有主机与分组、保存的密码与私钥、服务器信任、'
    'SFTP 书签、单行命令历史、界面与终端设置、导入字体，以及配置同步设置。'
    '已连接的会话会全部关闭。\n\n'
    '如有无密码备份，重设主密码后可以恢复主机、凭据与设置'
    '（加密备份需要记得备份密码；同步设置需重新配置）。';

/// First step: the consequences, plus (only while unlocked) the way out of
/// exporting an unprotected backup first.
Future<VaultResetChoice> showVaultResetWarning(
  BuildContext context, {
  required bool unlocked,
}) async {
  final choice = await showAppDialog<VaultResetChoice>(
    context: context,
    barrierDismissible: false,
    builder: (context) => AlertDialog(
      scrollable: true,
      title: Text(unlocked ? '重置主密码？' : '忘记主密码？'),
      content: Text(
        unlocked
            ? '主密码无法找回或更改，只能删除当前配置库并重新创建。$vaultResetConsequences'
            : '没有主密码就无法解密配置库。重置会删除本机配置库，然后回到创建配置库界面设置新的主密码。$vaultResetConsequences',
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context, VaultResetChoice.cancelled),
          child: const Text('取消'),
        ),
        if (unlocked)
          TextButton(
            key: const ValueKey('vault-reset-export-first'),
            onPressed: () =>
                Navigator.pop(context, VaultResetChoice.exportPlaintext),
            child: const Text('先导出无密码备份'),
          ),
        FilledButton(
          key: const ValueKey('vault-reset-proceed'),
          style: FilledButton.styleFrom(backgroundColor: Desk.danger),
          onPressed: () => Navigator.pop(context, VaultResetChoice.confirm),
          child: const Text('删除并重置…'),
        ),
      ],
    ),
  );
  return choice ?? VaultResetChoice.cancelled;
}

/// Second step: the word DELETE must be typed; the destructive button stays
/// disabled until then. Returns true only on the explicit confirmation.
Future<bool> showVaultResetTypedConfirmation(BuildContext context) async =>
    await showAppDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _TypedDeleteDialog(),
    ) ==
    true;

class _TypedDeleteDialog extends StatefulWidget {
  const _TypedDeleteDialog();
  @override
  State<_TypedDeleteDialog> createState() => _TypedDeleteDialogState();
}

class _TypedDeleteDialogState extends State<_TypedDeleteDialog> {
  final _text = TextEditingController();
  _TypedDeleteDialogState() {
    _text.addListener(_changed);
  }
  void _changed() {
    if (mounted) setState(() {});
  }

  bool get _confirmed {
    final value = _text.value;
    return !(value.composing.isValid && !value.composing.isCollapsed) &&
        value.text.trim() == 'DELETE';
  }

  @override
  void dispose() {
    _text.removeListener(_changed);
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('确认删除配置库'),
    content: SizedBox(
      width: 420,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '此操作不可恢复。配置库及其中的全部主机、凭据、私钥、历史和同步设置将被删除，无法撤销。',
            style: TextStyle(color: Desk.danger),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('vault-reset-confirm-text'),
            controller: _text,
            autofocus: true,
            enableSuggestions: false,
            autocorrect: false,
            decoration: const InputDecoration(labelText: '输入 DELETE 以确认'),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('vault-reset-confirm'),
        style: FilledButton.styleFrom(backgroundColor: Desk.danger),
        onPressed: _confirmed ? () => Navigator.pop(context, true) : null,
        child: const Text('删除配置库并重置'),
      ),
    ],
  );
}

/// Settings → 加密与同步: the unlocked entry to reset. The destructive part
/// is delegated because the workbench owns session shutdown and the rebuild
/// that returns to the create-vault screen.
class VaultResetPanel extends StatefulWidget {
  const VaultResetPanel({
    super.key,
    required this.onReset,
    required this.onExportPlaintext,
  });
  final Future<void> Function() onReset;
  final Future<void> Function() onExportPlaintext;
  @override
  State<VaultResetPanel> createState() => _VaultResetPanelState();
}

class _VaultResetPanelState extends State<VaultResetPanel> {
  /// A confirmation dialog (or the export way out) is open.
  bool _confirming = false;

  /// The destructive call itself is running: the workbench is shutting down.
  bool _running = false;
  String? _error;

  Future<void> _reset() async {
    if (_confirming || _running) return;
    setState(() {
      _confirming = true;
      _error = null;
    });
    try {
      final choice = await showVaultResetWarning(context, unlocked: true);
      if (!mounted) return;
      if (choice == VaultResetChoice.exportPlaintext) {
        await widget.onExportPlaintext();
        return;
      }
      if (choice != VaultResetChoice.confirm) return;
      if (!await showVaultResetTypedConfirmation(context) || !mounted) return;
      setState(() => _running = true);
      await widget.onReset();
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) {
        setState(() {
          _confirming = false;
          _running = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Text('重置主密码'),
      const SizedBox(height: 8),
      const Text(
        '忘记主密码时无法解密，只能在解锁状态下或锁屏界面删除配置库并重新创建；所有配置随之删除。建议先导出无密码备份，重设后恢复。',
      ),
      // Only the destructive call animates; a dialog alone must leave the
      // page settle so tests (and screen readers) see a stable surface.
      if (_running) const LinearProgressIndicator(),
      if (_error != null)
        Text(
          _error!,
          key: const ValueKey('vault-reset-error'),
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          key: const ValueKey('vault-reset'),
          onPressed: _confirming || _running ? null : _reset,
          icon: const Icon(Icons.restart_alt, size: 16),
          label: const Text('重置主密码…'),
        ),
      ),
      const SizedBox(height: 24),
    ],
  );
}
