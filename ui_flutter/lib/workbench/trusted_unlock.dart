import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../platform/touch_shell.dart';
import '../prototype/design.dart';
import '../src/rust/api.dart' as rust;

/// Windows runner: the DPAPI-protected cache (`windows/runner/secure_unlock.cpp`).
const windowsUnlockChannel = MethodChannel('hspterm/windows_unlock');

/// Android: the Keystore-sealed cache (`MainActivity.kt`, `TrustedUnlock.kt`).
const androidUnlockChannel = MethodChannel('hspterm/android_unlock');

/// The sentence every "信任本机" surface shows verbatim before the switch.
const trustedUnlockWarning = '任何能登录此系统账户/解锁此设备的人都可打开 HSPTerm';

/// UTF-8 bytes of a master password a cache accepts (the platform bound).
const trustedUnlockMaxSecret = 4096;

/// Public, non-secret identity of the configuration vault an unlock cache
/// belongs to: the Vault's runtime scope plus the token Rust derives from the
/// stored format version and random salt. Neither unlocks a Vault.
class UnlockSource {
  UnlockSource({required this.scope, required this.token}) {
    if (scope.isEmpty || !RegExp(r'^[a-f0-9]{64}$').hasMatch(token)) {
      throw const FormatException('配置库解锁标识无效');
    }
  }
  final String scope, token;
  factory UnlockSource.decode(String json) {
    final value = jsonDecode(json) as Map<String, dynamic>;
    return UnlockSource(
      scope: value['vault_scope'] as String,
      token: value['token'] as String,
    );
  }
}

/// The device-local unlock cache behind "信任本机". The master password is
/// stored sealed by a device credential — DPAPI of the current Windows
/// account, or an AES-GCM key of the Android Keystore — under the vault's
/// salt token. Nothing here is ever written to the Vault, synced or backed
/// up; the cache's presence *is* the switch.
abstract interface class UnlockCacheGateway {
  /// Whether this build has a device credential store at all.
  bool get supported;

  /// Short name of the protection, for the settings page.
  String get protection;

  /// Whose credential it is: `当前 Windows 账户` or `此设备`.
  String get principal;
  Future<UnlockSource> source();
  Future<bool> available(String token);

  /// Confirms [password] is the master password of the vault [original] was
  /// read from; nothing is stored unless it is.
  Future<void> verify(UnlockSource original, String password);
  Future<void> protect(String token, Uint8List password);
  Future<Uint8List> unprotect(String token);
  Future<void> remove(String token);

  /// Whether the device itself is locked by a credential (Android requires
  /// it); null where the question does not apply.
  Future<bool?> deviceSecure();
}

/// DPAPI cache of the Windows runner; current account only, never a second
/// factor (anyone able to run programs under this account may unprotect it).
class NativeWindowsUnlockGateway implements UnlockCacheGateway {
  const NativeWindowsUnlockGateway();
  @override
  bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.windows;
  @override
  String get protection => 'Windows DPAPI';
  @override
  String get principal => '当前 Windows 账户';
  @override
  Future<UnlockSource> source() async =>
      UnlockSource.decode(await rust.secureUnlockSource());
  @override
  Future<bool> available(String token) async {
    final value = await windowsUnlockChannel.invokeMethod<bool>('available', {
      'token': token,
    });
    if (value == null) throw StateError('Windows 未确认缓存状态，没有使用默认值覆盖');
    return value;
  }

  @override
  Future<void> verify(UnlockSource original, String password) =>
      rust.verifySecureUnlock(
        vaultScope: original.scope,
        token: original.token,
        password: password,
      );
  @override
  Future<void> protect(String token, Uint8List password) => windowsUnlockChannel
      .invokeMethod<void>('protect', {'token': token, 'password': password});
  @override
  Future<Uint8List> unprotect(String token) async {
    final bytes = await windowsUnlockChannel.invokeMethod<Uint8List>(
      'unprotect',
      {'token': token},
    );
    if (bytes == null) throw StateError('Windows 没有返回本机解锁数据');
    return bytes;
  }

  @override
  Future<void> remove(String token) =>
      windowsUnlockChannel.invokeMethod<void>('remove', {'token': token});
  @override
  Future<bool?> deviceSecure() async => null;
}

/// Keystore-sealed cache of the Android shell. The sealing key never leaves
/// the Keystore; a changed lock screen invalidates the sentinel that guards
/// the record, and the platform then refuses to unprotect it.
class NativeAndroidUnlockGateway implements UnlockCacheGateway {
  const NativeAndroidUnlockGateway();
  @override
  bool get supported => touchShell;
  @override
  String get protection => 'Android Keystore';
  @override
  String get principal => '此设备';
  @override
  Future<UnlockSource> source() async =>
      UnlockSource.decode(await rust.secureUnlockSource());
  @override
  Future<bool> available(String token) async {
    final value = await androidUnlockChannel.invokeMethod<bool>('available', {
      'token': token,
    });
    if (value == null) throw StateError('Android 未确认缓存状态，没有使用默认值覆盖');
    return value;
  }

  @override
  Future<void> verify(UnlockSource original, String password) =>
      rust.verifySecureUnlock(
        vaultScope: original.scope,
        token: original.token,
        password: password,
      );
  @override
  Future<void> protect(String token, Uint8List password) => androidUnlockChannel
      .invokeMethod<void>('protect', {'token': token, 'password': password});
  @override
  Future<Uint8List> unprotect(String token) async {
    final bytes = await androidUnlockChannel.invokeMethod<Uint8List>(
      'unprotect',
      {'token': token},
    );
    if (bytes == null) throw StateError('Android 没有返回本机解锁数据');
    return bytes;
  }

  @override
  Future<void> remove(String token) =>
      androidUnlockChannel.invokeMethod<void>('remove', {'token': token});
  @override
  Future<bool?> deviceSecure() =>
      androidUnlockChannel.invokeMethod<bool>('secure');
}

/// Desktop runners other than Windows (the Linux development build): no
/// device credential store, the master password is the only way in.
class UnsupportedUnlockCacheGateway implements UnlockCacheGateway {
  const UnsupportedUnlockCacheGateway();
  @override
  bool get supported => false;
  @override
  String get protection => '不可用';
  @override
  String get principal => '此设备';
  @override
  Future<UnlockSource> source() async => throw UnsupportedError('当前平台不支持信任本机');
  @override
  Future<bool> available(String token) async =>
      throw UnsupportedError('当前平台不支持信任本机');
  @override
  Future<void> verify(UnlockSource original, String password) async =>
      throw UnsupportedError('当前平台不支持信任本机');
  @override
  Future<void> protect(String token, Uint8List password) async =>
      throw UnsupportedError('当前平台不支持信任本机');
  @override
  Future<Uint8List> unprotect(String token) async =>
      throw UnsupportedError('当前平台不支持信任本机');
  @override
  Future<void> remove(String token) async =>
      throw UnsupportedError('当前平台不支持信任本机');
  @override
  Future<bool?> deviceSecure() async => null;
}

/// The cache of the platform this process runs on.
UnlockCacheGateway platformUnlockCacheGateway() {
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.windows) {
    return const NativeWindowsUnlockGateway();
  }
  if (touchShell) return const NativeAndroidUnlockGateway();
  return const UnsupportedUnlockCacheGateway();
}

/// Opens the existing vault at [path] with a cached master password. Open-only
/// plus token check (see `unlock_existing_vault`): a deleted, replaced or
/// foreign vault is never created or redirected with the cached password.
/// Bytes owned by Dart are wiped; immutable String/platform-message copies
/// cannot all be guaranteed.
Future<void> openVaultWithCachedPassword(
  String path, {
  required String token,
  required Uint8List bytes,
}) async {
  if (bytes.isEmpty || bytes.length > trustedUnlockMaxSecret) {
    bytes.fillRange(0, bytes.length, 0);
    throw StateError('本机解锁缓存无效，请手动输入主密码');
  }
  String password;
  try {
    password = utf8.decode(bytes);
  } on FormatException {
    throw StateError('本机解锁数据格式无效，请手动输入主密码');
  } finally {
    bytes.fillRange(0, bytes.length, 0);
  }
  await rust.unlockExistingVault(path: path, password: password, token: token);
}

enum TrustedUnlock { unavailable, opened, failed }

class TrustedUnlockOutcome {
  const TrustedUnlockOutcome(this.result, {this.message});
  final TrustedUnlock result;

  /// For [TrustedUnlock.failed]: why the switch turned itself off.
  final String? message;
}

/// The notice shown on the lock screen after a failed automatic attempt.
/// Fixed sentences by platform code; no error text is carried over.
String trustedUnlockFailureMessage(Object error) {
  final code = error is PlatformException ? error.code : null;
  return switch (code) {
    'credential_changed' => '设备锁屏已更改，信任本机已自动关闭；请输入主密码解锁。',
    'invalidated' => '当前设备无法解开本机解锁缓存，信任本机已自动关闭；请输入主密码解锁。',
    'corrupt' => '本机解锁缓存已损坏，信任本机已自动关闭；请输入主密码解锁后重新开启。',
    'windows_unlock' => '当前系统账户无法解开本机解锁缓存，信任本机已自动关闭；请输入主密码解锁。',
    _ => '本机自动解锁失败，信任本机已自动关闭；请输入主密码解锁。',
  };
}

/// Start-up attempt of "信任本机": opens the existing vault at [path] with the
/// device-sealed master password. Attempted only when a cache exists (a
/// missing one is [TrustedUnlock.unavailable], nothing happens). Any failure
/// — another account or device, a changed device credential, a damaged or
/// undecryptable cache, a replaced vault — deletes the cache, which is what
/// turns the switch off, and reports back for the manual path.
Future<TrustedUnlockOutcome> tryTrustedUnlock(
  String path, {
  required UnlockCacheGateway gateway,
}) async {
  if (!gateway.supported) {
    return const TrustedUnlockOutcome(TrustedUnlock.unavailable);
  }
  try {
    final token = await rust.vaultUnlockHint(path: path);
    final avail = await gateway.available(token);
    // TEMP-DIAG
    debugPrint('TRUSTED-UNLOCK-DIAG: token=${token.length} available=$avail');
    if (!avail) {
      return const TrustedUnlockOutcome(TrustedUnlock.unavailable);
    }
    final bytes = await gateway.unprotect(token);
    debugPrint(
      'TRUSTED-UNLOCK-DIAG: bytes=${bytes.length} type=${bytes.runtimeType}',
    );
    await openVaultWithCachedPassword(path, token: token, bytes: bytes);
    debugPrint('TRUSTED-UNLOCK-DIAG: vault opened');
    return const TrustedUnlockOutcome(TrustedUnlock.opened);
  } catch (error) {
    // TEMP-DIAG
    debugPrint('TRUSTED-UNLOCK-DIAG: ${error.runtimeType}: $error');
    try {
      await gateway.remove(await rust.vaultUnlockHint(path: path));
    } catch (_) {
      // The vault itself is unreadable: there is no token to clean up under.
    }
    return TrustedUnlockOutcome(
      TrustedUnlock.failed,
      message: trustedUnlockFailureMessage(error),
    );
  }
  // TEMP-DIAG-END
}

/// 设置 → 加密与同步: the "信任本机" switch. On: the master password is
/// stored sealed by the device credential after one confirmation, and every
/// launch opens the vault without typing it. Off: the stored material is
/// deleted at once. Unknown states (a cache that cannot be inspected) never
/// display as off.
class TrustedUnlockSettingsPanel extends StatefulWidget {
  TrustedUnlockSettingsPanel({super.key, required this.run, this.gateway})
    : _gateway = gateway ?? platformUnlockCacheGateway();
  final Future<void> Function(Future<void> Function()) run;
  final UnlockCacheGateway? gateway;
  final UnlockCacheGateway _gateway;
  @override
  State<TrustedUnlockSettingsPanel> createState() =>
      _TrustedUnlockSettingsPanelState();
}

class _TrustedUnlockSettingsPanelState
    extends State<TrustedUnlockSettingsPanel> {
  UnlockCacheGateway get _gateway => widget._gateway;
  UnlockSource? _source;
  bool _busy = false, _io = false, _available = false, _known = false;
  bool? _secure;
  String? _error, _status;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _gateway.supported) unawaited(_load());
    });
  }

  bool get _lockedOut => _secure == false;

  Future<void> _load() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _io = true;
      _source = null;
      _known = false;
      _secure = null;
      _error = null;
    });
    try {
      final source = await _gateway.source();
      if (mounted) setState(() => _source = source);
      final secure = await _gateway.deviceSecure();
      if (mounted) setState(() => _secure = secure);
      final available = await _gateway.available(source.token);
      if (mounted) {
        setState(() {
          _known = true;
          _available = available;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() => _error = '无法读取本机解锁状态：$error。手动主密码入口保持可用。');
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _io = false;
        });
      }
    }
  }

  Future<void> _enable() async {
    final source = _source;
    if (_busy || source == null || !_known || _lockedOut) return;
    setState(() {
      _busy = true;
      _error = null;
      _status = null;
    });
    try {
      final password = await showAppDialog<String>(
        context: context,
        builder: (_) => _TrustedUnlockConsent(
          protection: _gateway.protection,
          principal: _gateway.principal,
        ),
      );
      if (!mounted || password == null) return;
      setState(() => _io = true);
      var saved = false;
      await widget.run(() async {
        await _gateway.verify(source, password);
        final bytes = Uint8List.fromList(utf8.encode(password));
        try {
          if (bytes.isEmpty || bytes.length > trustedUnlockMaxSecret) {
            throw StateError('信任本机支持1–$trustedUnlockMaxSecret个UTF-8字节的主密码');
          }
          await _gateway.protect(source.token, bytes);
          saved = true;
        } finally {
          bytes.fillRange(0, bytes.length, 0);
        }
      });
      if (!mounted) return;
      if (saved) {
        await _ack(source, true, '已开启信任本机：下次启动自动解锁，不再需要输入主密码。');
      }
    } catch (error) {
      if (mounted) setState(() => _error = '未确认开启成功：$error');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _io = false;
        });
      }
    }
  }

  Future<void> _disable() async {
    final source = _source;
    if (_busy || source == null) return;
    setState(() {
      _busy = true;
      _error = null;
      _status = null;
    });
    try {
      setState(() => _io = true);
      await widget.run(() async {
        final current = await _gateway.source();
        if (current.scope != source.scope || current.token != source.token) {
          throw StateError('原配置库已改变，请重新载入');
        }
        await _gateway.remove(source.token);
      });
      if (mounted) {
        await _ack(source, false, '已关闭信任本机并删除本机解锁材料；下次启动需输入主密码。');
      }
    } catch (error) {
      if (mounted) setState(() => _error = '没有确认关闭成功：$error');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _io = false;
        });
      }
    }
  }

  Future<void> _ack(
    UnlockSource original,
    bool available,
    String status,
  ) async {
    if (!mounted) return;
    try {
      final current = await _gateway.source();
      if (!mounted) return;
      if (current.token != original.token) {
        setState(() {
          _source = null;
          _known = false;
          _status = '原配置库的缓存操作已完成。';
          _error = '当前配置库已改变，请重新载入当前状态，不要重复原操作。';
        });
      } else {
        setState(() {
          _source = current;
          _known = true;
          _available = available;
          _status = status;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _source = null;
          _known = false;
          _status = '原配置库的缓存操作已完成。';
          _error = '重新读取状态失败：$error。请重新载入，不要重复提交。';
        });
      }
    }
  }

  void _changed(bool value) => value ? _enable() : _disable();

  @override
  Widget build(BuildContext context) {
    if (!_gateway.supported) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 8),
        child: Text('信任本机（自动解锁）仅在 Windows 与 Android 提供；当前仍使用主密码。'),
      );
    }
    final on = _known && _available;
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '信任本机 · 每次启动自动解锁',
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
            ),
            Switch(
              key: const ValueKey('trusted-unlock-switch'),
              value: on,
              onChanged: _busy || _source == null || !_known || _lockedOut
                  ? null
                  : _changed,
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          trustedUnlockWarning,
          key: const ValueKey('trusted-unlock-warning'),
        ),
        const SizedBox(height: 6),
        Text(
          '主密码不以明文保存：开启后由${_gateway.protection}保护并只存本机，'
          '打开程序即自动解锁。此开关为设备本地设置，不进入云同步与配置备份；'
          '关闭即删除已存解锁材料。能使用${_gateway.principal}的人也会拥有同样的能力。',
        ),
        if (_lockedOut)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              '此设备未设置锁屏，无法信任本机；请先在系统中设置 PIN、图案或密码。',
              key: const ValueKey('trusted-unlock-no-lock-screen'),
              style: TextStyle(color: scheme.error),
            ),
          ),
        if (_io) const LinearProgressIndicator(),
        if (_source != null && _known)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              _available ? '已开启：每次启动自动解锁，不再需要输入主密码。' : '未开启：每次启动需输入主密码。',
            ),
          ),
        if (_source != null && !_known) const Text('尚未确认本机解锁状态。手动主密码仍可使用。'),
        if (_error != null)
          Text(
            _error!,
            key: const ValueKey('trusted-unlock-error'),
            style: TextStyle(color: scheme.error),
          ),
        if (_status != null)
          Text(_status!, key: const ValueKey('trusted-unlock-status')),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton(
            key: const ValueKey('trusted-unlock-reload'),
            onPressed: _busy ? null : _load,
            child: const Text('重新载入'),
          ),
        ),
        const Divider(height: 24),
      ],
    );
  }
}

/// One explicit confirmation: the warning, and the master password typed
/// once more (nothing is stored unless it verifies against the open vault).
class _TrustedUnlockConsent extends StatefulWidget {
  const _TrustedUnlockConsent({
    required this.protection,
    required this.principal,
  });
  final String protection, principal;
  @override
  State<_TrustedUnlockConsent> createState() => _TrustedUnlockConsentState();
}

class _TrustedUnlockConsentState extends State<_TrustedUnlockConsent> {
  final _password = TextEditingController();
  @override
  void dispose() {
    _password.clear();
    _password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('开启信任本机？'),
    content: SizedBox(
      width: 410,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            trustedUnlockWarning,
            key: const ValueKey('trusted-unlock-consent-warning'),
          ),
          const SizedBox(height: 8),
          Text(
            '主密码由${widget.protection}保护后保存在本机，只对${widget.principal}有效。'
            '每次启动自动解锁，不再需要输入主密码。更换账户/设备或锁屏前，'
            '请先在设置中关闭信任本机。',
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey('trusted-unlock-master'),
            controller: _password,
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            decoration: const InputDecoration(labelText: '输入当前主密码确认'),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        autofocus: true,
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('trusted-unlock-consent'),
        onPressed: () {
          final value = _password.value;
          if (value.text.isEmpty ||
              (value.composing.isValid && !value.composing.isCollapsed)) {
            return;
          }
          final password = value.text;
          _password.clear();
          Navigator.pop(context, password);
        },
        child: const Text('验证并开启'),
      ),
    ],
  );
}
