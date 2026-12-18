import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../run_log.dart';
import '../platform/touch_shell.dart';
import '../prototype/design.dart';
import '../src/rust/api.dart' as rust;

/// Windows runner: the DPAPI-protected cache (`windows/runner/secure_unlock.cpp`).
const windowsUnlockChannel = MethodChannel('hspterm/windows_unlock');

/// Android: the Keystore-sealed cache (`MainActivity.kt`, `TrustedUnlock.kt`).
const androidUnlockChannel = MethodChannel('hspterm/android_unlock');

/// The sentence every "信任本机" surface shows verbatim before the switch.
const trustedUnlockWarning = '任何能登录此系统账户/解锁此设备的人都可打开 HSPTerm';

/// The stronger sentence of a device without any lock screen.
const trustedUnlockNoLockScreenWarning =
    '此设备未设置锁屏：只能使用「无锁屏直接解锁」，不经过任何系统验证，'
    '任何拿到此设备的人都能直接打开 HSPTerm。';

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

/// How the Android cache guards its sealing key. Windows DPAPI has no modes.
enum UnlockMode {
  /// The system prompt (fingerprint, face or lock-screen credential) authorizes
  /// every use of the per-use key; the default on devices with a lock screen.
  system('system', '系统验证'),

  /// "无锁屏设备直接解锁": no prompt at all; only for devices without a lock
  /// screen (car head units), with the warning that says so.
  plain('plain', '无锁屏直接解锁');

  const UnlockMode(this.wire, this.label);
  final String wire, label;
  static UnlockMode? fromWire(String? wire) => switch (wire) {
    'system' => system,
    'plain' => plain,
    _ => null,
  };
}

/// What the device lets "信任本机" offer.
class UnlockCapabilities {
  const UnlockCapabilities({
    required this.systemAuth,
    required this.plainAllowed,
    this.blocker,
  });
  const UnlockCapabilities.unsupported()
    : systemAuth = false,
      plainAllowed = false,
      blocker = 'unsupported';

  /// The device credential store protects the cache (Android system
  /// verification, Windows DPAPI).
  final bool systemAuth;

  /// The device has no lock screen: the direct, unprompted mode may be chosen.
  final bool plainAllowed;

  /// Why neither mode is available (`api_level`, `unsupported`); null else.
  final String? blocker;

  bool get any => systemAuth || plainAllowed;

  /// Strict: an unexpected answer is an unknown state, never a default.
  factory UnlockCapabilities.fromMap(Object? raw) {
    final map = raw;
    if (map is! Map ||
        map['systemAuth'] is! bool ||
        map['plainAllowed'] is! bool) {
      throw StateError('平台未返回可信的本机解锁能力');
    }
    final blocker = map['blocker'];
    if (blocker != null && blocker is! String) {
      throw StateError('平台未返回可信的本机解锁能力');
    }
    return UnlockCapabilities(
      systemAuth: map['systemAuth'] as bool,
      plainAllowed: map['plainAllowed'] as bool,
      blocker: blocker as String?,
    );
  }
}

/// The device-local unlock cache behind "信任本机". The master password is
/// stored sealed by a device credential — DPAPI of the current Windows
/// account, or an AES-GCM key of the Android Keystore that the system prompt
/// authorizes per use — under the vault's salt token. Nothing here is ever
/// written to the Vault, synced or backed up; the cache's presence *is* the
/// switch.
abstract interface class UnlockCacheGateway {
  /// Whether this build has a device credential store at all.
  bool get supported;

  /// Short name of the protection, for the settings page.
  String get protection;

  /// Whose credential it is: `当前 Windows 账户` or `此设备`.
  String get principal;
  Future<UnlockSource> source();

  /// Which protection modes this device offers.
  Future<UnlockCapabilities> capabilities();
  Future<bool> available(String token);

  /// The mode the record of [token] is protected by; null without a record
  /// (or where the platform has no modes).
  Future<UnlockMode?> mode(String token);

  /// Confirms [password] is the master password of the vault [original] was
  /// read from; nothing is stored unless it is.
  Future<void> verify(UnlockSource original, String password);

  /// Seals [password]; on Android [mode] selects the protection. The platform
  /// may ask the user (the system prompt) and refuse: `cancelled`,
  /// `auth_failed`, `prompt_unavailable` keep the switch off, nothing stored.
  Future<void> protect(
    String token,
    Uint8List password, {
    required UnlockMode mode,
  });

  /// Opens the record; on Android the system prompt may ask the user. The
  /// codes of [unlockKeepsRecord] leave the record as it is, the codes of
  /// [unlockRetiresRecord] mean the platform already deleted it.
  Future<Uint8List> unprotect(String token);
  Future<void> remove(String token);
}

/// The platform codes after which the record stays: the user backed out of
/// the system prompt, did not pass it, or the store is momentarily unusable.
/// The switch stays on; the next launch asks again.
bool unlockKeepsRecord(String code) => switch (code) {
  'cancelled' ||
  'auth_failed' ||
  'prompt_unavailable' ||
  'activity_gone' ||
  'keystore' ||
  'io' ||
  'bad_args' => true,
  _ => false,
};

/// The platform codes that mean the record can never open again: the lock
/// screen credential changed (or a lock screen appeared / vanished), the key
/// or the record is unusable, or it is a previous build's. The switch is off.
bool unlockRetiresRecord(String code) => switch (code) {
  'credential_changed' ||
  'lock_screen_added' ||
  'invalidated' ||
  'corrupt' ||
  'legacy_record' => true,
  _ => false,
};

/// The run log only takes fixed words: the platform code, reduced to letters,
/// digits and underscore.
String unlockReasonWord(Object? code) {
  final word = (code is String ? code : 'unexpected').replaceAll(
    RegExp(r'[^a-z0-9_]'),
    '',
  );
  if (word.isEmpty) return 'unknown';
  return word.length > 40 ? word.substring(0, 40) : word;
}

/// One `kind=trusted_unlock` line of the run log: [stage] or a platform
/// [reason], plus the Android [mode]; never a message, token or payload.
void _logUnlock(
  String stage, {
  String? reason,
  String? mode,
  bool failed = false,
}) => AppRunLog.instance.event(
  failed ? AppLogEvent.trustedUnlockFailed : AppLogEvent.trustedUnlock,
  fields: {
    'kind': 'trusted_unlock',
    'reason': unlockReasonWord(reason ?? stage),
    'mode': ?mode,
  },
);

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
  Future<UnlockCapabilities> capabilities() async =>
      const UnlockCapabilities(systemAuth: true, plainAllowed: false);
  @override
  Future<bool> available(String token) async {
    final value = await windowsUnlockChannel.invokeMethod<bool>('available', {
      'token': token,
    });
    if (value == null) throw StateError('Windows 未确认缓存状态，没有使用默认值覆盖');
    return value;
  }

  @override
  Future<UnlockMode?> mode(String token) async => null;
  @override
  Future<void> verify(UnlockSource original, String password) =>
      rust.verifySecureUnlock(
        vaultScope: original.scope,
        token: original.token,
        password: password,
      );
  @override
  Future<void> protect(
    String token,
    Uint8List password, {
    required UnlockMode mode,
  }) => windowsUnlockChannel.invokeMethod<void>('protect', {
    'token': token,
    'password': password,
  });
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
}

/// Keystore-sealed cache of the Android shell. The sealing key never leaves
/// the Keystore; with a lock screen it is bound to the system verification,
/// which authorizes every use through a `CryptoObject` prompt.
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
  Future<UnlockCapabilities> capabilities() async => UnlockCapabilities.fromMap(
    await androidUnlockChannel.invokeMethod<Object?>('capabilities'),
  );
  @override
  Future<bool> available(String token) async {
    final value = await androidUnlockChannel.invokeMethod<bool>('available', {
      'token': token,
    });
    if (value == null) throw StateError('Android 未确认缓存状态，没有使用默认值覆盖');
    return value;
  }

  @override
  Future<UnlockMode?> mode(String token) async => UnlockMode.fromWire(
    await androidUnlockChannel.invokeMethod<String?>('mode', {'token': token}),
  );
  @override
  Future<void> verify(UnlockSource original, String password) =>
      rust.verifySecureUnlock(
        vaultScope: original.scope,
        token: original.token,
        password: password,
      );
  @override
  Future<void> protect(
    String token,
    Uint8List password, {
    required UnlockMode mode,
  }) => androidUnlockChannel.invokeMethod<void>('protect', {
    'token': token,
    'password': password,
    'mode': mode.wire,
  });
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
  Future<UnlockCapabilities> capabilities() async =>
      const UnlockCapabilities.unsupported();
  @override
  Future<bool> available(String token) async =>
      throw UnsupportedError('当前平台不支持信任本机');
  @override
  Future<UnlockMode?> mode(String token) async =>
      throw UnsupportedError('当前平台不支持信任本机');
  @override
  Future<void> verify(UnlockSource original, String password) async =>
      throw UnsupportedError('当前平台不支持信任本机');
  @override
  Future<void> protect(
    String token,
    Uint8List password, {
    required UnlockMode mode,
  }) async => throw UnsupportedError('当前平台不支持信任本机');
  @override
  Future<Uint8List> unprotect(String token) async =>
      throw UnsupportedError('当前平台不支持信任本机');
  @override
  Future<void> remove(String token) async =>
      throw UnsupportedError('当前平台不支持信任本机');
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
/// The platform answer is copied first — the codec hands out a read-only
/// view, and wiping it used to turn every success into a failure — then only
/// the owned copy is wiped. Immutable String/platform-message copies cannot
/// all be guaranteed.
Future<void> openVaultWithCachedPassword(
  String path, {
  required String token,
  required Uint8List bytes,
}) async {
  if (bytes.isEmpty || bytes.length > trustedUnlockMaxSecret) {
    throw StateError('本机解锁缓存无效，请手动输入主密码');
  }
  final owned = Uint8List.fromList(bytes);
  String password;
  try {
    password = utf8.decode(owned);
  } on FormatException {
    throw StateError('本机解锁数据格式无效，请手动输入主密码');
  } finally {
    owned.fillRange(0, owned.length, 0);
  }
  await rust.unlockExistingVault(path: path, password: password, token: token);
}

enum TrustedUnlock { unavailable, opened, fallback, failed }

class TrustedUnlockOutcome {
  const TrustedUnlockOutcome(this.result, {this.message, this.reason});
  final TrustedUnlock result;

  /// For [TrustedUnlock.failed] and [TrustedUnlock.fallback]: the fixed
  /// sentence; why the switch turned itself off, or why the manual path.
  final String? message;

  /// The fixed reason word that was written to the run log.
  final String? reason;
}

String? _platformCode(Object error) =>
    error is PlatformException ? error.code : null;

/// The notice shown on the lock screen after a failed automatic attempt.
/// Fixed sentences by platform code; no error text is carried over.
String trustedUnlockFailureMessage(Object error) {
  final code = _platformCode(error);
  return switch (code) {
    'credential_changed' => '锁屏凭据已变更，信任本机已自动关闭；请输入主密码解锁后重新开启。',
    'lock_screen_added' => '设备已设置锁屏，信任本机已自动关闭；请输入主密码解锁后重新开启。',
    'invalidated' => '当前设备无法解开本机解锁缓存，信任本机已自动关闭；请输入主密码解锁后重新开启。',
    'corrupt' => '本机解锁缓存已损坏，信任本机已自动关闭；请输入主密码解锁后重新开启。',
    'legacy_record' => '本机解锁缓存来自旧版本，信任本机已自动关闭；请输入主密码解锁后重新开启。',
    'windows_unlock' => '当前系统账户无法解开本机解锁缓存，信任本机已自动关闭；请输入主密码解锁。',
    _ => '本机自动解锁失败，信任本机已自动关闭；请输入主密码解锁。',
  };
}

/// The notice of a kept record: the system verification did not happen or
/// did not pass, the master password opens the vault, the switch stays on.
String trustedUnlockFallbackMessage(Object error) {
  final code = _platformCode(error);
  return switch (code) {
    'cancelled' => '已取消系统验证；请输入主密码解锁。信任本机保持开启。',
    'auth_failed' => '系统验证未通过；请输入主密码解锁。信任本机保持开启。',
    'prompt_unavailable' || 'activity_gone' => '系统验证未能进行；请输入主密码解锁。信任本机保持开启。',
    _ => '本机解锁存储暂不可用；请输入主密码解锁。信任本机保持开启。',
  };
}

/// The settings status after a system prompt the user did not pass while
/// enabling: nothing was stored, the switch stays off.
String trustedUnlockEnableRefusedMessage(String code) => switch (code) {
  'cancelled' => '已取消系统验证，未开启信任本机。',
  'auth_failed' => '系统验证未通过，未开启信任本机。',
  _ => '系统验证未能进行，未开启信任本机。',
};

/// Start-up attempt of "信任本机": opens the existing vault at [path] with the
/// device-sealed master password. Attempted only when a cache exists (a
/// missing one is [TrustedUnlock.unavailable], nothing happens). On Android
/// the system verification prompt comes up here; a user who cancels it gets
/// the manual path with the switch untouched ([TrustedUnlock.fallback]). A
/// failure — another account or device, a changed device credential, a
/// damaged or undecryptable cache, a replaced vault — deletes the cache,
/// which is what turns the switch off, and reports back for the manual path.
/// Every stage is written to the run log as `kind=trusted_unlock` with a
/// fixed reason word.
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
    if (!avail) {
      _logUnlock('no_cache');
      return const TrustedUnlockOutcome(TrustedUnlock.unavailable);
    }
    final mode = await gateway.mode(token);
    _logUnlock('available', mode: mode?.wire);
    final Uint8List bytes;
    try {
      bytes = await gateway.unprotect(token);
    } on PlatformException catch (error) {
      final reason = unlockReasonWord(error.code);
      if (unlockKeepsRecord(error.code)) {
        _logUnlock(reason, mode: mode?.wire, failed: reason != 'cancelled');
        return TrustedUnlockOutcome(
          TrustedUnlock.fallback,
          message: trustedUnlockFallbackMessage(error),
          reason: reason,
        );
      }
      _logUnlock(reason, mode: mode?.wire, failed: true);
      if (unlockRetiresRecord(error.code)) {
        // The platform already deleted it; this keeps the fake and the
        // Windows path honest and is a no-op otherwise.
        await _removeQuietly(gateway, path);
      }
      return TrustedUnlockOutcome(
        TrustedUnlock.failed,
        message: trustedUnlockFailureMessage(error),
        reason: reason,
      );
    }
    _logUnlock('unprotected', mode: mode?.wire);
    await openVaultWithCachedPassword(path, token: token, bytes: bytes);
    _logUnlock('opened', mode: mode?.wire);
    return const TrustedUnlockOutcome(TrustedUnlock.opened, reason: 'opened');
  } catch (error) {
    // Not a platform refusal: the cached password no longer opens this vault,
    // the vault is unreadable, or the cache bytes were unusable. Retire it.
    _logUnlock('vault_open_failed', failed: true);
    try {
      await gateway.remove(await rust.vaultUnlockHint(path: path));
    } catch (_) {
      // The vault itself is unreadable: there is no token to clean up under.
    }
    return TrustedUnlockOutcome(
      TrustedUnlock.failed,
      message: trustedUnlockFailureMessage(error),
      reason: 'vault_open_failed',
    );
  }
}

Future<void> _removeQuietly(UnlockCacheGateway gateway, String path) async {
  try {
    await gateway.remove(await rust.vaultUnlockHint(path: path));
  } catch (_) {
    // Already gone on the platform side; the next launch sees no record.
  }
}

/// 设置 → 加密与同步: the "信任本机" switch. On: the master password is
/// stored sealed by the device credential after one confirmation (on Android
/// with a lock screen, after the system verification prompt), and every
/// launch opens the vault without typing it. Off: the stored material is
/// deleted at once. Unknown states (a cache that cannot be inspected) never
/// display as off. A device without a lock screen offers the unprompted
/// "无锁屏直接解锁" mode with the warning that anyone holding the device
/// opens the vault.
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
  UnlockCapabilities? _capabilities;

  /// The protection of the stored record; null without one, or on Windows.
  UnlockMode? _mode;
  bool _busy = false, _io = false, _available = false, _known = false;
  String? _error, _status;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _gateway.supported) unawaited(_load());
    });
  }

  bool get _lockedOut => _capabilities != null && !_capabilities!.any;

  /// The device has no lock screen: the only mode it can offer.
  bool get _plainMode =>
      _capabilities != null &&
      _capabilities!.plainAllowed &&
      !_capabilities!.systemAuth;
  UnlockMode get _wanted => _plainMode ? UnlockMode.plain : UnlockMode.system;

  Future<void> _load() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _io = true;
      _source = null;
      _capabilities = null;
      _mode = null;
      _known = false;
      _error = null;
    });
    try {
      final source = await _gateway.source();
      if (mounted) setState(() => _source = source);
      final capabilities = await _gateway.capabilities();
      if (mounted) setState(() => _capabilities = capabilities);
      final available = await _gateway.available(source.token);
      final mode = available ? await _gateway.mode(source.token) : null;
      if (mounted) {
        setState(() {
          _known = true;
          _available = available;
          _mode = mode;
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
    final mode = _wanted;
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
          mode: mode,
        ),
      );
      if (!mounted || password == null) return;
      setState(() => _io = true);
      var saved = false;
      // The fixed code of a system prompt the user did not pass.
      String? refused;
      await widget.run(() async {
        await _gateway.verify(source, password);
        final bytes = Uint8List.fromList(utf8.encode(password));
        try {
          if (bytes.isEmpty || bytes.length > trustedUnlockMaxSecret) {
            throw StateError('信任本机支持1–$trustedUnlockMaxSecret个UTF-8字节的主密码');
          }
          try {
            await _gateway.protect(source.token, bytes, mode: mode);
            saved = true;
          } on PlatformException catch (error) {
            if (!unlockKeepsRecord(error.code)) rethrow;
            // Not an operation failure: the user was asked and did not pass.
            refused = error.code;
          }
        } finally {
          bytes.fillRange(0, bytes.length, 0);
        }
      });
      if (!mounted) return;
      _logUnlock(
        'enable',
        reason: refused ?? 'ok',
        mode: mode.wire,
        failed: refused != null && refused != 'cancelled',
      );
      if (saved) {
        await _ack(source, true, mode, switch (mode) {
          UnlockMode.system => '已开启信任本机：每次启动通过系统验证（指纹、面容或锁屏密码）后自动解锁。',
          UnlockMode.plain => '已开启无锁屏直接解锁：打开程序即自动解锁，不做任何验证。',
        });
      } else if (refused != null) {
        setState(() => _status = trustedUnlockEnableRefusedMessage(refused!));
      }
    } catch (error) {
      _logUnlock('enable_failed', failed: true);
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
      _logUnlock('disable', reason: 'ok');
      if (mounted) {
        await _ack(source, false, null, '已关闭信任本机并删除本机解锁材料；下次启动需输入主密码。');
      }
    } catch (error) {
      _logUnlock('disable_failed', failed: true);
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
    UnlockMode? mode,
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
          _mode = available ? mode : null;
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
    final caps = _capabilities;
    final plain = _plainMode;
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
          plain
              ? '主密码不以明文保存：由${_gateway.protection}硬件密钥密封并只存本机，'
                    '打开程序即自动解锁，不做任何系统验证。此开关为设备本地设置，不进入云同步与配置备份；'
                    '关闭即删除已存解锁材料。'
              : '主密码不以明文保存：开启后由${_gateway.protection}保护并只存本机，'
                    '每次启动通过系统验证（指纹、面容或锁屏密码）后自动解锁。'
                    '此开关为设备本地设置，不进入云同步与配置备份；关闭即删除已存解锁材料。'
                    '能通过${_gateway.principal}验证的人也会拥有同样的能力。',
        ),
        if (plain)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              trustedUnlockNoLockScreenWarning,
              key: const ValueKey('trusted-unlock-no-lock-screen'),
              style: TextStyle(color: scheme.error),
            ),
          ),
        if (_lockedOut)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              caps?.blocker == 'api_level'
                  ? '此设备的 Android 版本低于 11，无法进行系统验证，不能开启信任本机；请使用主密码。'
                  : '此设备无法提供信任本机所需的保护，不能开启；请使用主密码。',
              key: const ValueKey('trusted-unlock-unavailable'),
              style: TextStyle(color: scheme.error),
            ),
          ),
        if (_io) const LinearProgressIndicator(),
        if (_source != null && _known)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              _available
                  ? switch (_mode) {
                      UnlockMode.system => '已开启（系统验证）：每次启动通过指纹、面容或锁屏密码验证后自动解锁。',
                      UnlockMode.plain => '已开启（无锁屏直接解锁）：打开程序即自动解锁，不做任何验证。',
                      null => '已开启：每次启动自动解锁，不再需要输入主密码。',
                    }
                  : '未开启：每次启动需输入主密码。',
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
/// With a lock screen the system verification follows; without one the
/// dialog says plainly that nothing will ever be asked.
class _TrustedUnlockConsent extends StatefulWidget {
  const _TrustedUnlockConsent({
    required this.protection,
    required this.principal,
    required this.mode,
  });
  final String protection, principal;
  final UnlockMode mode;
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
  Widget build(BuildContext context) {
    final plain = widget.mode == UnlockMode.plain;
    return AlertDialog(
      scrollable: true,
      title: Text(plain ? '开启无锁屏直接解锁？' : '开启信任本机？'),
      content: SizedBox(
        width: 410,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              plain ? trustedUnlockNoLockScreenWarning : trustedUnlockWarning,
              key: const ValueKey('trusted-unlock-consent-warning'),
            ),
            const SizedBox(height: 8),
            Text(
              plain
                  ? '主密码由${widget.protection}硬件密钥密封后保存在本机。每次启动自动解锁，'
                        '不会出现任何验证；任何拿到此设备的人都能直接打开 HSPTerm。'
                        '更换设备或设置锁屏前，请先在设置中关闭信任本机。'
                  : '主密码由${widget.protection}保护后保存在本机，只对${widget.principal}有效。'
                        '验证主密码后，系统会再要求验证指纹、面容或锁屏密码；每次启动都需通过同样的'
                        '系统验证后自动解锁，不再需要输入主密码。更换账户/设备或更改锁屏前，'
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
          child: Text(plain ? '仍然开启' : '验证并开启'),
        ),
      ],
    );
  }
}
