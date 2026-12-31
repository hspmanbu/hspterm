import 'clipboard_image.dart';
import 'clipboard_file.dart';
import '../app_notice.dart';
import '../run_log.dart';
import 'palette_settings.dart';
import 'typography_settings.dart';
import 'configuration_backup_panel.dart';
import 'configuration_sync_settings.dart';
import 'configuration_sync_panel.dart';
import 'google_drive_account_panel.dart';
import 'google_drive_objects_panel.dart';
import 'configuration_sync_archives.dart';
import 'appearance.dart';
import 'sftp_view_settings.dart';
import 'trusted_unlock.dart';
import 'terminal_preferences.dart';
import 'diagnostics.dart';
import 'connection_status.dart';
import 'host_key_dialog.dart';
import '../prototype/command_palette.dart';
import '../terminal/application_keys.dart' show PaletteBinding;
import '../terminal/touch_keybar.dart';
import 'touch_keybar_settings.dart';
import 'touch_quick_commands.dart';
import 'history_controls.dart';
import '../src/rust/tmux.dart' as tmx;
import 'tmux_choice.dart';
import 'tmux_restore_settings.dart';
import 'transfer_settings.dart';
import 'vault_reset.dart';
import 'quick_commands.dart';
import 'quick_commands_bar.dart';
import 'quick_commands_settings.dart';

import 'dart:async';
import 'dart:io' show File, Platform;
import 'dart:ui' show AppExitResponse;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../prototype/app.dart';
import '../prototype/model.dart' show DemoHost, WorkPage, WorkbenchPanel;
import '../prototype/design.dart';
import '../prototype/files.dart';
import '../prototype/local_files.dart';
import '../prototype/window_chrome.dart';
import '../src/rust/api.dart' as rust;
import 'model.dart';
import 'runtime_diagnostics.dart';
import 'surface.dart';
import 'queue.dart';
import 'file_open_settings.dart';
import 'file_editor.dart';
import 'file_preview.dart';
import 'file_search.dart';
import 'remote_destination.dart';
import 'terminal_links.dart';
import 'terminal_paths.dart';
import 'terminal_notifications.dart';
import 'android_notices.dart';
import 'forwarding_dialog.dart';
import 'forwarding_status.dart';
import '../src/rust/forwardings/runtime.dart' show RunStatus;
import 'ssh_network_defaults.dart';
import 'display_settings.dart';
import 'temporary_connection.dart';
import '../platform/touch_shell.dart';
import 'ui_layout_prefs.dart';
import 'ui_scale_settings.dart';

/// Real workbench entry. Mock mode remains a separate explicit entrypoint.
class WorkbenchApp extends StatefulWidget {
  const WorkbenchApp({
    super.key,
    this.model,
    this.frameInitialized = false,
    this.vaultPath,
    this.fileOpener,
    this.backupFiles = const NativeConfigurationBackupFiles(),
    this.resetGateway = const NativeVaultResetGateway(),
    this.onVaultReset,
    this.initialNotice,
    this.modelFactory,
    this.uiLayoutGateway,
    this.quickCommandsGateway,
    this.quickCommandsStore,
    this.unlockGateway,
  });
  final LiveWorkbenchModel? model;

  /// Builds the model when [model] is null (the real lock screen). Tests
  /// substitute a model whose preview-cache shutdown needs no native library.
  final LiveWorkbenchModel Function()? modelFactory;

  /// Touch shell: where the interface scale and the panel width are stored;
  /// defaults to the plain file beside the vault. Tests substitute an
  /// in-memory store to start at a chosen scale.
  final UiLayoutPreferenceGateway? uiLayoutGateway;

  /// Desktop: where the quick commands' display preferences are stored,
  /// and the pre-vault command file the one-time import reads; defaults
  /// to the plain file beside the vault. Tests substitute an in-memory
  /// one.
  final QuickCommandsGateway? quickCommandsGateway;

  /// Desktop: the quick commands themselves (the vault through the Rust
  /// bridge). Tests substitute an in-memory store.
  final QuickCommandsStore? quickCommandsStore;

  /// "信任本机": the device-local unlock cache the start-up attempt and the
  /// settings switch use; defaults to the platform's (DPAPI on Windows,
  /// Keystore on Android). Tests substitute a fake.
  final UnlockCacheGateway? unlockGateway;
  final bool frameInitialized;
  final String? vaultPath;
  final Future<void> Function(String)? fileOpener;
  final ConfigurationBackupFiles backupFiles;
  final VaultResetGateway resetGateway;

  /// Called after a reset from the unlocked workbench: the model is already
  /// shut down, so the owner rebuilds this widget (a fresh lock/create
  /// screen). [failure] is non-null when the vault file could not be deleted.
  final void Function(String? failure)? onVaultReset;

  /// Message shown on the lock screen of a freshly rebuilt app.
  final String? initialNotice;
  @override
  State<WorkbenchApp> createState() => _WorkbenchAppState();
}

class _WorkbenchAppState extends State<WorkbenchApp> {
  late final m =
      widget.model ?? (widget.modelFactory ?? LiveWorkbenchModel.new)();
  final _navigator = GlobalKey<NavigatorState>();
  final _workbench = GlobalKey<PrototypeAppState>();

  /// Navigator of the lock/create screen, whose dialogs (reset) need a
  /// context below the lock `MaterialApp`.
  final _lockNavigator = GlobalKey<NavigatorState>();
  final _password = TextEditingController(),
      _confirmation = TextEditingController();
  Future<void> _confirmTail = Future.value();
  late final Future<TemporaryConnectionInput?> Function(
    DemoHost,
    TemporaryTarget?,
  )
  _temporaryRequest;
  late final AppLifecycleListener _lockedExit;
  late final TerminalNoticeHub _noticeHub;
  late final Future<void> Function() _retireNotices;
  late final VoidCallback _resumeNotices;
  late PaletteBinding _lastPaletteBinding;
  bool _unlocked = false, _busy = false;
  bool? _vaultExists;
  String? _vaultInspectionError;
  String? _notice;
  bool _createdVault = false;
  bool _resetting = false;
  bool _lockedClosing = false;
  Future<void>? _openingVault;
  late final UnlockCacheGateway _unlockCache =
      widget.unlockGateway ?? platformUnlockCacheGateway();

  /// "信任本机" is attempted once per launch, before the user types anything.
  bool _trustedTried = false;

  /// The automatic attempt is running: the lock button says so.
  bool _trustedBusy = false;
  String? _error;
  late final Future<tmx.TmuxSelection?> Function(
    LiveTerminalSession,
    tmx.TmuxPrompt,
  )
  _tmuxRequest;
  Timer? _memorySampler;
  Timer? _memoryAfterUnlock;
  late final RuntimeDiagnostics _diagnostics = RuntimeDiagnostics(() => m);

  /// Android touch shell: whether the key strip hides with the soft keyboard.
  final _touchKeybarPreference = TouchKeybarPreferenceController();

  /// The device-local layout preferences: the touch shell's interface scale
  /// and the side panel width, plus — desktop — the side panel's content and
  /// whether it is in front. Both shells read the store (the plain file
  /// beside the vault); desktop applies neither the scale nor its settings
  /// entry, only the panel memory.
  UiLayoutPreferenceController? _uiLayout;

  /// The quick commands — the desktop's area under the terminal and, on the
  /// Android touch shell, the sheet behind the strip's 快 key and the
  /// landscape area: its list (the vault, read once the vault is open) and
  /// its display preferences (device-local).
  late final _quickCommands = QuickCommandsController(
    gateway: widget.quickCommandsGateway,
    store: widget.quickCommandsStore,
  );

  /// Whether the area belongs above the terminal (its position
  /// preference), for the terminal column that re-orders on it.
  final _quickCommandsAbove = ValueNotifier<bool>(false);

  /// Android touch shell: system notifications while the app is in the
  /// background (session lost, transfer ended, terminal notices) and the
  /// permission dialog behind their switch. Desktop keeps its Windows
  /// notice hub alone.
  AndroidSystemNoticeSink? _systemSink;
  SystemTerminalDesktopNotices? _systemDesktop;
  WorkbenchSystemNotices? _systemNotices;

  bool _syncDialogOpen = false;
  String? _shownSyncReview;
  void _syncChanged() {
    final state = m.configurationSync.state;
    final review = state?.review;
    if (!mounted ||
        !_unlocked ||
        _syncDialogOpen ||
        m.configurationSync.busy ||
        review?.needsConsent != true ||
        _shownSyncReview == review!.token) {
      return;
    }
    _shownSyncReview = review.token;
    _syncDialogOpen = true;
    _confirmTail = _confirmTail.catchError((Object _) {}).then((_) async {
      try {
        if (!mounted ||
            !_unlocked ||
            m.configurationSync.state?.review?.token != review.token) {
          return;
        }
        final context = _navigator.currentContext;
        if (context != null && context.mounted) {
          await showConfigurationSyncReview(context, m.configurationSync);
        }
      } finally {
        _syncDialogOpen = false;
        if (mounted) {
          WidgetsBinding.instance.addPostFrameCallback((_) => _syncChanged());
        }
      }
    });
  }

  void _sampleMemory([
    MemorySampleTrigger trigger = MemorySampleTrigger.periodic,
  ]) => unawaited(_diagnostics.sampleMemory(trigger: trigger));

  @override
  void initState() {
    super.initState();
    // Memory samples: 10s for the first five minutes (the observed growth
    // phase), then once per minute. Process/cache counters only, no payloads.
    var fastSamples = 30;
    _sampleMemory(MemorySampleTrigger.startup);
    _memorySampler = Timer.periodic(const Duration(seconds: 10), (_) {
      _sampleMemory();
      if (--fastSamples == 0) {
        _memorySampler?.cancel();
        _memorySampler = Timer.periodic(
          const Duration(minutes: 1),
          (_) => _sampleMemory(),
        );
      }
    });
    // Threshold-gated stall/jank/counts instrumentation (round-8 feedback).
    _diagnostics.start();
    _quickCommands.prefs.addListener(_syncQuickCommandsAbove);
    if (touchShell) {
      // One sink behind every Android system notification: the workbench's
      // own events and the terminal notice hub's "desktop" side.
      _systemSink = AndroidSystemNoticeSink(onTap: _activateSystemNotice);
      _systemDesktop = SystemTerminalDesktopNotices(_systemSink!);
      _systemNotices = WorkbenchSystemNotices(
        model: m,
        sink: _systemSink!,
        enabled: () => systemNoticesAllowed(m),
        activate: _activateSystemNotice,
      );
    }
    // Layout preferences: a plain file beside the vault, readable before it
    // opens, so the touch shell's lock screen is already scaled. Desktop
    // reads the same store for its side panel memory (width, content, open).
    _uiLayout = UiLayoutPreferenceController(gateway: widget.uiLayoutGateway);
    unawaited(_loadUiLayout());
    m.addListener(_rememberSidePanel);
    _noticeHub = TerminalNoticeHub(
      inline: (notice, activate) {
        final context = _navigator.currentContext;
        if (!mounted || context == null) return;
        showAppNotice(
          context,
          [
            notice.summary,
            notice.title,
            notice.body,
          ].where((s) => s.isNotEmpty).join(' · '),
          action: SnackBarAction(label: '查看终端', onPressed: activate),
        );
      },
      // Touch shell: a background terminal notice goes to the Android
      // notification shade instead of the Windows action center.
      desktop: _systemDesktop,
      failure: (message) {
        final context = _navigator.currentContext;
        if (!mounted || context == null) return;
        showAppNotice(context, message, level: AppNoticeLevel.error);
      },
    );
    _retireNotices = _noticeHub.shutdown;
    _resumeNotices = _noticeHub.resume;
    m.retireTerminalNotifications = _retireNotices;
    m.resumeTerminalNotifications = _resumeNotices;
    m.configurationSync.addListener(_syncChanged);
    m.addListener(_bindNotices);
    _lastPaletteBinding = m.paletteBinding;
    m.addListener(_paletteChanged);
    m.addListener(_bindForwardingMonitors);
    _bindNotices();
    _bindForwardingMonitors();
    _tmuxRequest = (source, prompt) {
      final result = Completer<tmx.TmuxSelection?>();
      _confirmTail = _confirmTail
          .then((_) async {
            final context = _navigator.currentContext;
            if (!mounted || context == null || !context.mounted) {
              result.complete(null);
              return;
            }
            result.complete(
              await showTmuxChoice(context, source.controller, prompt),
            );
          })
          .catchError((Object _) {
            if (!result.isCompleted) result.complete(null);
          });
      return result.future;
    };
    m.requestTmuxChoice ??= _tmuxRequest;
    _unlocked = widget.model != null;
    _notice = widget.initialNotice;
    if (!_unlocked) unawaited(_inspectVault());
    if (_unlocked) {
      _loadTouchKeybarPreference();
      _loadQuickCommands();
      // Launched from a notification: once the first frame is up, open what
      // it was about.
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(
          _systemNotices?.launchFromNotification() ?? Future.value(),
        ),
      );
    }
    _lockedExit = AppLifecycleListener(
      onExitRequested: () async {
        // The unlocked workbench owns the activity confirmation. Before unlock,
        // still await preview-cache initialization and teardown on normal exit.
        if (!_unlocked || _navigator.currentState == null) {
          if (mounted) setState(() => _lockedClosing = true);
          try {
            final opening = _openingVault;
            if (opening != null) await opening;
            await m.shutdown();
          } catch (error) {
            if (mounted) {
              setState(() {
                _lockedClosing = false;
                _error = '退出前保存或释放失败：$error';
              });
            }
            return AppExitResponse.cancel;
          }
        }
        return AppExitResponse.exit;
      },
    );
    unawaited(m.initializePreviewCache().catchError(m.reportOperation));
    _temporaryRequest = (host, previous) async {
      final context = _navigator.currentContext;
      if (!mounted || context == null || !context.mounted) return null;
      return showTemporaryConnection(context, host, previous: previous);
    };
    m.requestTemporaryParameters ??= _temporaryRequest;
    m.confirmHostKey = (host, event) {
      final result = Completer<bool>();
      _confirmTail = _confirmTail
          .then((_) async {
            final context = _navigator.currentContext;
            if (!mounted || context == null || !context.mounted) {
              result.complete(false);
              return;
            }
            final answer = await showAppDialog<bool>(
              context: context,
              barrierDismissible: false,
              builder: (context) => hostKeyDialog(context, host, event),
            );
            result.complete(answer == true);
          })
          .catchError((Object _) {
            if (!result.isCompleted) result.complete(false);
          });
      return result.future;
    };
  }

  void _paletteChanged() {
    final binding = m.paletteBinding;
    if (identical(binding, _lastPaletteBinding)) return;
    _lastPaletteBinding = binding;
    // PrototypeApp owns the persistent navigator/key router, but its binding
    // is a constructor snapshot. Rebuild only when the acknowledged shortcut
    // changes; ordinary session/queue notifications do not rebuild this root.
    if (mounted && _unlocked) setState(() {});
  }

  void _bindNotices() {
    if (!mounted) return;
    _noticeHub.reconcile(
      m.sessions.cast<LiveTerminalSession>().map(
        (s) => TerminalNoticeSubject(
          s,
          s.controller,
          () => m.page == WorkPage.workspace && identical(m.focus, s),
          () {
            final tab = m.tabs
                .where((t) => identical(m.session(t), s))
                .firstOrNull;
            if (tab != null) {
              unawaited(_activateNoticeTab(tab.id));
            }
          },
        ),
      ),
    );
  }

  /// Attaches the app-level restoration-failure sink to every live session's
  /// forwarding monitor. Monitors themselves follow session lifecycles; this
  /// only routes their already event-driven reports to the notice UI.
  void _bindForwardingMonitors() {
    if (!mounted) return;
    for (final s in m.sessions.cast<LiveTerminalSession>()) {
      s.forwardings.bind((run) => unawaited(_forwardingRestoreFailed(s, run)));
    }
  }

  /// An automatic rule start after a connection failed (manual-reconnect
  /// restoration or connect-time auto-start). Previously this was visible
  /// only inside the forwarding dialog; it now surfaces as a terminal-scoped
  /// non-modal warning with the rule, its endpoint, a readable reason, and
  /// retry/view actions.
  Future<void> _forwardingRestoreFailed(
    LiveTerminalSession s,
    RunStatus run,
  ) async {
    if (!mounted || !m.sessions.contains(s) || !s.controller.connected) return;
    final autoStart = run.token.startsWith('connect-error-');
    final name = run.name
        .replaceFirst(' · 恢复失败', '')
        .replaceFirst(' · 自动启动失败', '');
    var endpoint = '';
    if (run.ruleId.isNotEmpty) {
      try {
        final rules = await rust.forwardingRules(hostId: s.host.id);
        final rule = rules.where((r) => r.id == run.ruleId).firstOrNull;
        if (rule != null) {
          endpoint =
              '（${forwardingKindLabel(rule.kind)} ${rule.bindAddress}:'
              '${rule.bindPort == 0 ? '自动分配' : rule.bindPort}）';
        }
      } catch (_) {
        // Best-effort endpoint context; the notice itself still fires.
      }
    }
    if (!mounted) return;
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) return;
    showAppNotice(
      context,
      '端口转发${autoStart ? '自动启动' : '恢复'}失败：$name$endpoint · ${run.lastError ?? '端口被占用或无权限监听'}',
      level: AppNoticeLevel.warning,
      action: SnackBarAction(
        label: '重试',
        onPressed: () => unawaited(_retryForwarding(s, run)),
      ),
      secondaryAction: SnackBarAction(
        label: '查看',
        onPressed: () => unawaited(_viewForwardings(s)),
      ),
    );
  }

  /// One explicit retry through the normal start_forwarding chain; the failed
  /// restoration entry is retired by the same call in the runtime.
  Future<void> _retryForwarding(LiveTerminalSession s, RunStatus run) async {
    if (!mounted) return;
    final context = _navigator.currentContext;
    if (context == null) return;
    final id = s.controller.id, generation = s.controller.generation;
    if (id == null || !s.controller.connected || run.generation != generation) {
      showAppNotice(
        context,
        '原连接已变化，端口转发未能重试；请重新连接后再试。',
        level: AppNoticeLevel.warning,
      );
      return;
    }
    try {
      await rust.startForwarding(
        id: id,
        generation: generation,
        ruleId: run.ruleId,
      );
      if (!mounted || !context.mounted) return;
      showAppNotice(context, '端口转发已重新启动并监听。', level: AppNoticeLevel.success);
    } catch (error) {
      if (!mounted || !context.mounted) return;
      showAppNotice(
        context,
        '端口转发重试失败：${appMessage(error)}',
        level: AppNoticeLevel.error,
        action: SnackBarAction(
          label: '查看',
          onPressed: () => unawaited(_viewForwardings(s)),
        ),
      );
    }
  }

  Future<void> _viewForwardings(LiveTerminalSession s) async {
    if (!mounted || !m.sessions.contains(s)) return;
    final tab = m.tabs.where((t) => identical(m.session(t), s)).firstOrNull;
    if (tab != null) await _activateNoticeTab(tab.id);
    if (!mounted) return;
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) return;
    await showSavedForwardings(context, m, s.host.snapshot(), terminal: s);
  }

  Future<void> _activateNoticeTab(String id) async {
    try {
      // Bring an existing window forward first so an unsaved-draft decision is
      // visible. Activation alone neither changes pages nor grants navigation.
      if (Platform.isWindows) await _activateNoticeWindow();
      if (!mounted || !_unlocked || m.isClosing) return;
      await _workbench.currentState?.activateTab(id);
    } catch (error) {
      if (mounted) m.reportOperation(error);
    }
  }

  Future<void> _activateNoticeWindow() async {
    try {
      await const MethodChannel('hspterm/prototype_window')
          .invokeMethod<void>('activate');
    } catch (_) {
      final context = _navigator.currentContext;
      if (context != null && context.mounted) {
        showAppNotice(
          context,
          '终端已定位，但窗口激活未获确认；请从任务栏打开HSPTerm。',
          level: AppNoticeLevel.warning,
        );
      }
    }
  }

  Future<File> _vaultFile() async {
    if (widget.vaultPath != null) return File(widget.vaultPath!);
    final directory = await getApplicationSupportDirectory();
    return File('${directory.path}${Platform.pathSeparator}hspterm.vault');
  }

  Future<void> _inspectVault() async {
    try {
      final exists = await (await _vaultFile()).exists();
      if (mounted) {
        setState(() {
          _vaultExists = exists;
          _vaultInspectionError = null;
        });
      }
      // "信任本机": an existing vault with a device-sealed password opens
      // itself before the user types anything. A missing vault never does.
      if (exists) unawaited(_tryTrustedUnlock());
    } catch (_) {
      if (mounted) {
        setState(() => _vaultInspectionError = '无法读取本机配置库位置，请检查目录权限后重试。');
      }
    }
  }

  /// Once per launch: the device-sealed master password of the open vault
  /// (if the user turned "信任本机" on) opens it. A missing cache leaves the
  /// lock screen as it is. On Android with a lock screen the system
  /// verification prompt comes up here: a user who cancels it gets the manual
  /// path with the switch untouched; a failure deletes the cache — the switch
  /// is off — and explains itself on the lock screen. Every stage is in the
  /// run log (`kind=trusted_unlock`).
  Future<void> _tryTrustedUnlock() async {
    if (_busy || _lockedClosing || _trustedTried || _unlocked) {
      return Future.value();
    }
    _trustedTried = true;
    final operation = _performTrustedUnlock();
    _openingVault = operation;
    return operation.whenComplete(() {
      if (identical(_openingVault, operation)) _openingVault = null;
    });
  }

  Future<void> _performTrustedUnlock() async {
    AppRunLog.instance.event(AppLogEvent.vaultOpen);
    setState(() {
      _busy = true;
      _trustedBusy = true;
      _error = null;
    });
    try {
      final path = (await _vaultFile()).path;
      final outcome = await tryTrustedUnlock(path, gateway: _unlockCache);
      if (!mounted || _lockedClosing) return;
      switch (outcome.result) {
        case TrustedUnlock.opened:
          _createdVault = false;
          AppRunLog.instance.event(AppLogEvent.vaultOpened);
          await _loadWorkbench();
          if (!mounted || _lockedClosing) return;
          setState(() => _unlocked = true);
          _afterUnlockFrame();
        case TrustedUnlock.failed:
          setState(() => _error = outcome.message);
        case TrustedUnlock.fallback:
          // The system verification was cancelled or not passed: the setting
          // stays on, the master password opens the vault this time.
          setState(() => _error = outcome.message);
        case TrustedUnlock.unavailable:
          break;
      }
    } catch (error) {
      if (mounted) setState(() => _error = '无法打开加密配置：$error');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _trustedBusy = false;
        });
      }
    }
  }

  Future<void> _unlock() {
    if (_busy || _lockedClosing || _password.text.isEmpty) {
      return Future.value();
    }
    if ([
      _password.value,
      _confirmation.value,
    ].any((value) => value.composing.isValid && !value.composing.isCollapsed)) {
      setState(() => _error = '请先确认输入法候选，再打开配置库');
      return Future.value();
    }
    final operation = _performUnlock();
    _openingVault = operation;
    return operation.whenComplete(() {
      if (identical(_openingVault, operation)) _openingVault = null;
    });
  }

  Future<void> _performUnlock() async {
    AppRunLog.instance.event(AppLogEvent.vaultOpen);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final file = await _vaultFile();
      final directory = file.parent, path = file.path;
      final exists = await File(path).exists();
      if (mounted) setState(() => _vaultExists = exists);
      if (!exists && _password.text != _confirmation.text) {
        throw StateError('首次创建配置库时，两次主密码必须一致');
      }
      final password = _password.text;
      _password.clear();
      _confirmation.clear();
      _createdVault = false;
      if (exists) {
        final token = await rust.vaultUnlockHint(path: path);
        await rust.unlockExistingVault(
          path: path,
          password: password,
          token: token,
        );
      } else {
        await directory.create(recursive: true);
        await rust.createConfigurationVault(path: path, password: password);
        _createdVault = true;
      }
      AppRunLog.instance.event(AppLogEvent.vaultOpened);
      await _loadWorkbench();
      if (mounted && !_lockedClosing) {
        setState(() => _unlocked = true);
        _afterUnlockFrame();
      }
    } catch (error) {
      if (mounted) setState(() => _error = '无法打开加密配置：$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Everything the workbench reads once the vault is open, whichever way it
  /// was opened (master password or the device-sealed cache).
  Future<void> _loadWorkbench() async {
    await m.load();
    await m.appearance.load();
    await m.sftpView.load();
    await m.configurationSync.start();
    try {
      await m.typography.load();
    } catch (error) {
      m.reportOperation(error);
    }
    await m.refreshTransfers();
    _loadTouchKeybarPreference();
    _loadQuickCommands();
  }

  /// First frame of the open workbench: memory samples, a launch from a
  /// notification, and the restore hint for a freshly created vault.
  void _afterUnlockFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _lockedClosing) return;
      _sampleMemory(MemorySampleTrigger.vaultReady);
      _memoryAfterUnlock?.cancel();
      _memoryAfterUnlock = Timer(
        const Duration(seconds: 2),
        () => _sampleMemory(MemorySampleTrigger.vaultSettled),
      );
      // Launched from a notification while the vault was locked: open
      // what it was about now that the workbench is up.
      unawaited(_systemNotices?.launchFromNotification() ?? Future.value());
      if (_createdVault) unawaited(_offerPlaintextRestore());
    });
  }

  /// A new vault is empty. If the user reset because the master password
  /// was lost, the unprotected backup taken earlier is the way back; point
  /// at it once, right where the restore button lives.
  Future<void> _offerPlaintextRestore() async {
    if (!mounted || !_unlocked) return;
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) return;
    final accepted = await showAppDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: const Text('配置库已创建'),
        content: const Text(
          '新配置库是空的。如果之前导出过无密码备份（HSPTerm-backup.hspplain），现在可以恢复主机、凭据与设置；重置前的配置无法找回。\n\n入口在 设置 → 加密与同步 → 从无密码备份恢复。',
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('以后再说'),
          ),
          FilledButton(
            key: const ValueKey('vault-created-restore'),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('打开设置中的恢复入口'),
          ),
        ],
      ),
    );
    if (!mounted || accepted != true) return;
    unawaited(_workbench.currentState?.openSettingsCategory('加密与同步'));
  }

  /// Unlocked reset: close every session first, then delete the vault. From
  /// the moment shutdown succeeds the workbench is closed, so the owner is
  /// told to rebuild regardless of how the deletion went.
  Future<void> _resetVault() async {
    if (_busy || _resetting || m.isClosing) {
      throw StateError('应用正在关闭，无法重置配置库');
    }
    if (widget.onVaultReset == null) {
      throw StateError('此入口没有创建配置库界面的重建钩子，未删除配置库');
    }
    _resetting = true;
    setState(() => _busy = true);
    final file = await _vaultFile();
    try {
      await widget.resetGateway.forgetUnlockCache(file.path);
    } catch (_) {
      // Only an orphaned OS unlock cache; the deletion below still matters.
    }
    try {
      await m.shutdown();
    } catch (error) {
      // The model resumed itself; nothing was deleted.
      _resetting = false;
      if (mounted) setState(() => _busy = false);
      throw StateError('关闭会话失败，未删除配置库：$error');
    }
    String? failure;
    try {
      await widget.resetGateway.reset(file.path);
    } catch (error) {
      failure = '删除配置库失败：$error。原配置库仍在，请重新启动应用后再试。';
    }
    widget.onVaultReset?.call(failure);
  }

  /// Locked reset: nothing is open, so the file is simply removed and the
  /// form turns into "set a master password".
  Future<void> _resetFromLock() async {
    if (_busy || _lockedClosing || _resetting || _vaultExists != true) return;
    _resetting = true;
    setState(() {
      _busy = true;
      _error = null;
      _notice = null;
    });
    try {
      // The lock screen has its own navigator below its MaterialApp; this
      // state's context sits above it and cannot push a route.
      final lockContext = _lockNavigator.currentContext;
      if (lockContext == null || !lockContext.mounted) return;
      final choice = await showVaultResetWarning(lockContext, unlocked: false);
      if (!mounted || !lockContext.mounted) return;
      if (choice != VaultResetChoice.confirm) return;
      if (!await showVaultResetTypedConfirmation(lockContext)) return;
      if (!mounted) return;
      final file = await _vaultFile();
      try {
        await widget.resetGateway.forgetUnlockCache(file.path);
      } catch (_) {
        // Only an orphaned OS unlock cache; the deletion below still matters.
      }
      await widget.resetGateway.reset(file.path);
      if (!mounted) return;
      setState(() {
        _vaultExists = false;
        _password.clear();
        _confirmation.clear();
        _notice = '配置库已删除。请设置新的主密码；创建后可从无密码备份恢复。';
      });
    } catch (error) {
      if (mounted) setState(() => _error = '无法删除配置库：$error');
    } finally {
      _resetting = false;
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _memorySampler?.cancel();
    _memoryAfterUnlock?.cancel();
    _diagnostics.stop();
    m.configurationSync.removeListener(_syncChanged);
    m.removeListener(_bindNotices);
    m.removeListener(_rememberSidePanel);
    m.removeListener(_paletteChanged);
    m.removeListener(_bindForwardingMonitors);
    // Keep the original shutdown hook until the actual OS worker has ended,
    // including an externally owned model closed immediately after unmount.
    unawaited(
      _noticeHub.dispose().whenComplete(() {
        if (identical(m.retireTerminalNotifications, _retireNotices)) {
          m.retireTerminalNotifications = null;
        }
        if (identical(m.resumeTerminalNotifications, _resumeNotices)) {
          m.resumeTerminalNotifications = null;
        }
      }),
    );
    _lockedExit.dispose();
    if (identical(m.requestTmuxChoice, _tmuxRequest)) {
      m.requestTmuxChoice = null;
    }
    if (identical(m.requestTemporaryParameters, _temporaryRequest)) {
      m.requestTemporaryParameters = null;
    }
    _password.clear();
    _confirmation.clear();
    _password.dispose();
    _confirmation.dispose();
    _touchKeybarPreference.dispose();
    _uiLayout?.dispose();
    _quickCommands.prefs.removeListener(_syncQuickCommandsAbove);
    _quickCommands.dispose();
    _quickCommandsAbove.dispose();
    _systemNotices?.dispose();
    if (widget.model == null) m.dispose();
    super.dispose();
  }

  /// A system notification was tapped (Android): the tab it was about is
  /// brought forward, the transfer queue for a task, or the terminal of a
  /// notice the hub still holds as current. The touch shell shows one pane
  /// at a time, so the SFTP or queue pane in front of the terminal goes
  /// first. The system already returned to the app; this only decides what
  /// it shows.
  void _activateSystemNotice(String payload) {
    if (!mounted || !_unlocked || m.isClosing) return;
    if (payload == noticeTransfersPayload) {
      unawaited(
        _workbench.currentState?.touchPane(true, queue: true) ?? Future.value(),
      );
      return;
    }
    unawaited(() async {
      await _workbench.currentState?.touchPane(false);
      if (!mounted) return;
      if (payload.startsWith('tab:')) {
        await _activateNoticeTab(payload.substring(4));
        return;
      }
      _systemDesktop?.tapped(payload);
    }());
  }

  /// The key strip preference is a device-local record, readable once the
  /// vault is open. Desktop never asks for it.
  void _loadTouchKeybarPreference() {
    if (touchShell) unawaited(_touchKeybarPreference.load());
  }

  /// The terminal column re-orders the quick-command area when its
  /// position preference flips between under and above the terminal.
  void _syncQuickCommandsAbove() {
    _quickCommandsAbove.value =
        _quickCommands.prefs.value.position == QuickCommandsPosition.above;
  }

  /// The quick commands live in the vault, so they are read once it is open
  /// (never from the lock screen) — on both shells: the desktop area and
  /// the touch shell's sheet share this controller. A pre-vault file's
  /// commands imported by this start are reported where the user sees them;
  /// a refused import shows through the controller's own error instead.
  void _loadQuickCommands() {
    unawaited(() async {
      await _quickCommands.load();
      final migrated = _quickCommands.migrated;
      final context = _navigator.currentContext;
      if (migrated == 0 || !mounted || context == null || !context.mounted) {
        return;
      }
      notice(
        context,
        _quickCommands.legacyRetired
            ? '已把 $migrated 条本地快捷命令导入加密配置；'
                  '原文件保留为 ${FileQuickCommandsGateway.migratedFileName}。'
            : '已把 $migrated 条本地快捷命令导入加密配置。',
      );
    }());
  }

  /// Placeholder values of the quick commands for the focused session:
  /// the host's address and saved name, the login user and port, and the
  /// directory the session's file browser is in (`~` until known).
  Map<String, String> _quickCommandVariables(LiveTerminalSession? source) {
    final host = source?.host;
    final path = source?.path;
    return {
      'host': host?.address ?? '',
      'name': host?.name ?? '',
      'user': host?.user ?? '',
      'port': '${host?.port ?? 22}',
      'address': host?.address ?? '',
      'path': path == null || path.isEmpty || path == '.' ? '~' : path,
    };
  }

  List<(String, String)> get _quickCommandHosts => [
    for (final host in m.hosts) (host.id, host.name),
  ];

  /// Desktop: the quick-command area under (or above) the terminal. The
  /// buttons show for the focused terminal's host; nothing is sent while
  /// no connected terminal is focused.
  Widget _quickCommandsArea(BuildContext context) {
    final source = m.focus as LiveTerminalSession?;
    return QuickCommandsBar(
      controller: _quickCommands,
      hostId: m.focus?.host.id,
      variables: _quickCommandVariables(source),
      canSend: _quickCommandLive(source),
      hosts: _quickCommandHosts,
      onSend: (command, text) =>
          unawaited(_sendQuickCommand(source, command, text)),
    );
  }

  /// Sends one quick command to the focused terminal's ordinary input
  /// path — the text as typed text, Enter as the Enter key — never to a
  /// local shell. Multi-line commands go line by line with Enter between
  /// the lines; the entry's own flag decides whether the last line gets
  /// Enter too, unless [sendEnter] overrides it (the touch sheet's 不带回车
  /// 发送). A disconnect mid-way stops the rest; the terminal takes the
  /// focus back so typing continues there (on the touch shell that gain
  /// raises no keyboard, as every gain does).
  Future<void> _sendQuickCommand(
    LiveTerminalSession? source,
    QuickCommand command,
    String text, {
    bool? sendEnter,
  }) async {
    if (source == null ||
        !m.sessions.contains(source) ||
        !source.controller.connected ||
        m.isClosing) {
      final context = _navigator.currentContext;
      if (context != null && context.mounted) {
        notice(
          context,
          noConnectedTerminalMessage,
          level: AppNoticeLevel.warning,
        );
      }
      return;
    }
    final controller = source.controller;
    final view = source.view.currentState;
    final generation = controller.generation;
    bool current() =>
        mounted &&
        !m.isClosing &&
        m.sessions.contains(source) &&
        identical(source.controller, controller) &&
        controller.generation == generation &&
        controller.connected;
    const enter = rust.KeyboardInput(key: 'Enter', modifiers: 0, kind: 0);
    final enterLast = sendEnter ?? command.sendEnter;
    final lines = text
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        .split('\n');
    for (var i = 0; i < lines.length && current(); i++) {
      if (lines[i].isNotEmpty) await controller.text(lines[i]);
      if ((i < lines.length - 1 || enterLast) && current()) {
        if (view != null && view.mounted && identical(view.c, controller)) {
          view.sendKey(enter);
        } else {
          await controller.key(enter);
        }
      }
    }
    if (view != null &&
        view.mounted &&
        identical(source.view.currentState, view)) {
      view.focusTerminal();
    }
  }

  /// Layout preferences. On the touch shell the scale drives the root as
  /// soon as it arrives (the lock screen included); the remembered panel
  /// width lands on the workbench model — on both shells. Desktop also
  /// restores the side panel's content and whether it was in front (the
  /// icon rail's state), and seeds the memory from what is then in effect:
  /// nothing is written back until the user changes it.
  Future<void> _loadUiLayout() async {
    final prefs = _uiLayout;
    if (prefs == null) return;
    await prefs.load();
    if (!mounted || !identical(prefs, _uiLayout)) return;
    final width = prefs.sidePanelWidth;
    if (width != null) m.sidebarWidth = width;
    var restored = false;
    if (!touchShell) {
      final open = prefs.sidePanelOpen, panel = prefs.sidePanel;
      if (open != null) {
        m.sidebar = open;
        restored = true;
      }
      if (panel != null) {
        m.queueMaximized = panel == WorkbenchPanel.queue;
        m.localFiles = panel == WorkbenchPanel.local;
        restored = true;
      }
    }
    _sidePanelOpen = m.sidebar;
    _sidePanelPanel = m.touchPanel;
    _sidePanelSeeded = true;
    if ((width != null || restored) && _unlocked) m.changed();
  }

  /// Desktop: the side panel's content and whether it is in front are this
  /// device's own memory, never synced. Every change of the pair through the
  /// model — the icon rail, a panel header's collapse button, the command
  /// palette, a located terminal path — lands here and is written at once.
  /// Seeded by [_loadUiLayout]; the touch shell keeps no such memory.
  WorkbenchPanel? _sidePanelPanel;
  bool? _sidePanelOpen;
  bool _sidePanelSeeded = false;

  void _rememberSidePanel() {
    final prefs = _uiLayout;
    if (!_sidePanelSeeded || touchShell || prefs == null) return;
    final open = m.sidebar, panel = m.touchPanel;
    if (open == _sidePanelOpen && panel == _sidePanelPanel) return;
    _sidePanelOpen = open;
    _sidePanelPanel = panel;
    prefs.setSidePanel(open: open, panel: panel);
  }

  /// Android soft-keyboard key strip for the focused terminal. Keys take the
  /// focused view's hardware-key path (controller.key); nothing is typed
  /// locally. While the IME is open the strip always shows; once it closes
  /// the user's preference decides (hidden, or kept under the terminal —
  /// and then only while the terminal is in front: the SFTP panel and the
  /// queue page replace it on a phone, and the SFTP panel maximized hides
  /// it on a tablet too). The shell builds it under the terminal area only.
  /// Landscape (width ≥ 600dp before the interface scale) gets one
  /// scrollable row; portrait keeps the two aligned rows. The strip's 快
  /// key opens the quick-command sheet in both orientations.
  Widget _touchKeybar(BuildContext context, bool keyboardOpen) {
    final source = m.focus as LiveTerminalSession?;
    if (source == null || m.page != WorkPage.workspace || m.startPage) {
      return const SizedBox.shrink();
    }
    final terminalInFront = touchKeybarTerminalInFront(m);
    return ListenableBuilder(
      listenable: _touchKeybarPreference,
      builder: (context, _) =>
          touchKeybarShows(
            keyboardOpen: keyboardOpen,
            hideWhenKeyboardClosed:
                _touchKeybarPreference.hideWhenKeyboardClosed,
            terminalInFront: terminalInFront,
          )
          ? TouchKeybar(
              key: ValueKey('touch-keybar-${source.id}'),
              controller: source.controller,
              singleLine: touchLandscapeLayout(context),
              onKey: (input) => _touchKey(source, input),
              onQuickCommands: () =>
                  unawaited(_showTouchQuickCommands(context, source)),
            )
          : const SizedBox.shrink(),
    );
  }

  /// One key of the strip (or of the sheet's 更多按键 row) into the
  /// focused terminal's key path — the view's when it is on screen (it
  /// applies the sticky modifiers and the scroll-to-bottom rule), the
  /// controller's otherwise.
  void _touchKey(LiveTerminalSession source, rust.KeyboardInput input) {
    final view = source.view.currentState;
    if (view != null && identical(view.c, source.controller)) {
      view.sendKey(input);
    } else {
      unawaited(
        source.controller.key(input).catchError(source.controller.report),
      );
    }
  }

  /// Whether [source] may receive a quick command: the session is live and
  /// its terminal connected (the same rule the desktop area's buttons go by).
  bool _quickCommandLive(LiveTerminalSession? source) =>
      source != null &&
      m.sessions.contains(source) &&
      source.controller.connected &&
      !m.isClosing;

  /// The touch shell's quick-command sheet, opened by the strip's 快 key:
  /// the focused host's commands for the terminal under the strip, sent
  /// through the same path as the desktop area's clicks. The sheet raises
  /// no keyboard and moves no focus to the terminal (see
  /// [showTouchQuickCommandsSheet]); it is the one way to the commands in
  /// portrait, and the manager in landscape, where the area shows them too.
  Future<void> _showTouchQuickCommands(
    BuildContext context,
    LiveTerminalSession source,
  ) => showTouchQuickCommandsSheet(
    context,
    controller: _quickCommands,
    hostId: source.host.id,
    variables: _quickCommandVariables(source),
    canSend: _quickCommandLive(source),
    hosts: _quickCommandHosts,
    onSend: (command, text, {sendEnter}) => unawaited(
      _sendQuickCommand(source, command, text, sendEnter: sendEnter),
    ),
    onKey: (key) => _touchKey(source, takeTouchKey(source.controller, key)),
  );

  /// Touch shell, landscape: the desktop's segmented quick-command area
  /// under the terminal (groups at the left, wrapping, folded groups
  /// remembered), with a body cap that leaves the phone some terminal.
  /// Portrait builds nothing here — the sheet behind the strip's 快 key is
  /// the way to the commands — and with the IME up the area steps aside so
  /// the terminal keeps the height that is left.
  Widget _touchQuickCommands(BuildContext context, bool keyboardOpen) {
    final source = m.focus as LiveTerminalSession?;
    if (source == null ||
        m.page != WorkPage.workspace ||
        m.startPage ||
        !touchLandscapeLayout(context) ||
        keyboardOpen ||
        !touchKeybarTerminalInFront(m)) {
      return const SizedBox.shrink();
    }
    return QuickCommandsBar(
      controller: _quickCommands,
      hostId: source.host.id,
      variables: _quickCommandVariables(source),
      canSend: _quickCommandLive(source),
      hosts: _quickCommandHosts,
      maxBodyHeight: touchQuickCommandsBarCap(
        MediaQuery.sizeOf(context).height,
      ),
      onSend: (command, text) =>
          unawaited(_sendQuickCommand(source, command, text)),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_unlocked) {
      return PrototypeApp(
        key: _workbench,
        model: m,
        frameInitialized: widget.frameInitialized,
        appearanceSettingsBuilder: (_) =>
            AppearanceStatusPanel(controller: m.appearance),
        sftpViewSettingsBuilder: (_) =>
            SftpViewSettingsPanel(controller: m.sftpView),
        touchKeybarBuilder: (context, keyboardOpen) =>
            _touchKeybar(context, keyboardOpen),
        touchQuickCommandsBuilder: (context, keyboardOpen) =>
            _touchQuickCommands(context, keyboardOpen),
        touchKeybarSettingsBuilder: (_) =>
            TouchKeybarSettingsPanel(controller: _touchKeybarPreference),
        // Touch shell: the interface scale (device-local; desktop never
        // applies it) and the queue as a panel of its own beside the rail;
        // the panel width is remembered once a drag settled, on both shells
        // (the desktop also remembers the open panel, see _rememberSidePanel).
        uiScale: touchShell ? _uiLayout?.scale : null,
        uiScaleSettingsBuilder: touchShell
            ? (_) => UiScaleSettingsPanel(controller: _uiLayout!)
            : null,
        panelQueueBuilder: (_) => LiveTransferQueue(model: m),
        onPanelWidthSettled: _uiLayout?.setSidePanelWidth,
        // Desktop: the quick-command area and its settings entry.
        quickCommandsBuilder: touchShell ? null : _quickCommandsArea,
        quickCommandsAbove: touchShell ? null : _quickCommandsAbove,
        quickCommandsSettingsBuilder: touchShell
            ? null
            : (_) => QuickCommandsSettingsPanel(
                controller: _quickCommands,
                hosts: _quickCommandHosts,
                currentHostId: m.focus?.host.id,
              ),
        backupSettingsBuilder: (_) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // "信任本机": DPAPI on Windows, Keystore on Android; the panel
            // itself says so where neither exists.
            TrustedUnlockSettingsPanel(
              run: (action) => m.runLocalSettings(action),
              gateway: _unlockCache,
            ),
            const SizedBox(height: 20),
            ConfigurationBackupPanel(
              controller: m.configurationBackups,
              files: widget.backupFiles,
            ),
            const SizedBox(height: 24),
            VaultResetPanel(
              onReset: _resetVault,
              onExportPlaintext: () => exportPlaintextBackup(
                _navigator.currentContext ?? context,
                m.configurationBackups,
                widget.backupFiles,
              ),
            ),
            ConfigurationSyncSettingsPanel(
              gateway: NativeConfigurationSyncSettingsGateway(m),
              schedule: m.configurationSync,
            ),
            const SizedBox(height: 24),
            ConfigurationSyncRuntimePanel(controller: m.configurationSync),
            const SizedBox(height: 20),
            GoogleDriveAccountPanel(controller: m.googleDriveAccount),
            const SizedBox(height: 20),
            GoogleDriveObjectsPanel(controller: m.googleDriveObjects),
            const SizedBox(height: 20),
            ConfigurationSyncArchivesPanel(
              gateway: NativeConfigurationSyncArchivesGateway(m),
            ),
          ],
        ),
        paletteBinding: m.paletteBinding,
        typographySettingsBuilder: (_) =>
            TypographySettingsPanel(controller: m.typography),
        terminalPreferencesBuilder: (_) => TerminalPreferencesPanel(
          gateway: NativeTerminalPreferencesGateway(m),
          // Android: the notifications switch asks the system for its
          // permission the first time it is turned on.
          requestSystemNotices: _systemSink?.requestPermission,
        ),
        diagnosticsBuilder: (_) =>
            DiagnosticsPanel(gateway: NativeDiagnosticsGateway(m)),
        statusBarBuilder: (_) => WorkbenchConnectionStatus(
          model: m,
          // Touch shell: the status stacks so a phone shows the resource
          // sample in full; desktop keeps its single row.
          stacked: touchShell,
        ),
        noticeBuilder: (_) =>
            ConfigurationSyncBanner(controller: m.configurationSync),
        paletteSettingsBuilder: (_) =>
            PaletteSettingsPanel(gateway: NativePaletteSettingsGateway(m)),
        navigatorKey: _navigator,
        transferSettingsBuilder: (_) => const TransferSettingsPanel(),
        fileOpenSettingsBuilder: (_) => const FileOpenSettingsPanel(),
        sshNetworkSettingsBuilder: (_) =>
            SshNetworkDefaultsPanel(onSaved: m.applyTmuxCompatibility),
        historySettingsBuilder: (_) =>
            HistoryControlsPanel(gateway: NativeHistoryControlsGateway(m)),
        displaySettingsBuilder: (_) => const DisplaySettingsPanel(),
        sidebarBuilder: (_) => SftpSidebar(
          model: m,
          queueBuilder: (_) => LiveTransferQueue(model: m),
          // The double-click open action: bounded files get the write-back
          // local-edit session; larger ones fall back to the original
          // download-to-temp-and-open semantics (no 16MiB rejection).
          onOpenFile: (context, source, file) => openRemoteFile(
            context,
            m,
            source as LiveTerminalSession,
            file,
            opener: widget.fileOpener,
          ),
          // "打开为": the preview download, then the system handlers of
          // the chosen MIME group instead of the association.
          onOpenFileAs: (context, source, file, mimes) => openRemoteFileAs(
            context,
            m,
            source as LiveTerminalSession,
            file,
            mimes,
          ),
          onSearchFiles: showRemoteFileSearch,
          onTransferTo: (context, source, files, move) =>
              showRemoteDestination(context, m, source, files, move),
          onEditFile: (context, source, file) =>
              showRemoteFileEditor(context, m, source, file),
          onEditFileWithEncoding: (context, source, file) =>
              showRemoteFileEditor(
                context,
                m,
                source,
                file,
                chooseEncoding: true,
              ),
          onEditorDrafts: (context) => showEditorDrafts(context, m),
        ),
        // Touch shell "本地文件" pane: the app's storage and the SAF
        // directory grants, with the live transfer queue behind its button.
        localFilesBuilder: (_) => LocalFilesSidebar(
          model: m,
          queueBuilder: (_) => LiveTransferQueue(model: m),
        ),
        terminalBuilder: (context, session) => LiveTerminalSurface(
          key: ValueKey('live-${session.id}'),
          session: session as LiveTerminalSession,
          focused: m.focus == session,
          onFirstConnectedPaint: _diagnostics.firstConnectedPaint,
          fontSize: m.typography.forHost(session.host.id).size,
          typography: m.typography.forHost(session.host.id),
          typographyNotice: m.typography.hostNotice(session.host.id),
          retryTypography: () =>
              unawaited(m.typography.ensureHost(session.host.id, retry: true)),
          onLocatePath: (text) => m.locateTerminalPath(session, text),
          onPasteImage: () => pasteClipboardImage(context, m, session),
          onPasteFiles: () => pasteClipboardFiles(context, m, session),
          onOpenLink: (link) => openTerminalLink(context, m, session, link),
          onDropPaths: (paths, generation) => sendSessionPaths(
            context,
            m,
            session,
            paths,
            expectedGeneration: generation,
          ),
        ),
        extraCommands: () {
          final source = m.focus as LiveTerminalSession?;
          final view = source?.view.currentState;
          final generation = source?.controller.generation;
          bool originalView() =>
              source != null &&
              view != null &&
              identical(m.focus, source) &&
              identical(source.view.currentState, view) &&
              source.controller.generation == generation;
          return [
            AppCommand(
              'retry-terminal-retirement',
              '重试未完成的会话关闭',
              m.retryRetiringSessions,
              available: () => m.hasRetiringSessions && !m.isClosing,
              availableChanges: m,
            ),
            AppCommand('editor-drafts', '恢复本机编辑草稿', () async {
              final context = _navigator.currentContext;
              if (context != null) await showEditorDrafts(context, m);
            }),
            if (source != null && view != null) ...[
              AppCommand(
                'terminal-tmux-restore',
                'tmux 手动重连恢复设置',
                () async {
                  final context = _navigator.currentContext;
                  if (context != null && originalView()) {
                    await showTmuxRestoreSettings(context, m, source);
                  }
                },
                available: originalView,
                availableChanges: source.controller,
              ),
              AppCommand(
                'terminal-search',
                '终端搜索',
                view.showSearch,
                available: originalView,
                availableChanges: source.controller,
              ),
              AppCommand(
                'terminal-copy',
                '复制终端选择',
                view.copy,
                available: () =>
                    originalView() &&
                    source.controller.selectedText().isNotEmpty,
                availableChanges: source.controller,
              ),
              AppCommand(
                'terminal-paste',
                '粘贴到当前终端',
                view.paste,
                available: () => originalView() && source.controller.connected,
                availableChanges: source.controller,
              ),
              AppCommand(
                'terminal-export',
                '导出当前终端历史',
                view.exportHistory,
                available: originalView,
                availableChanges: source.controller,
              ),
            ],
            AppCommand('font-larger', '放大终端字体', () {
              m.typography.zoom(1, hostId: m.focus?.host.id);
            }, available: () => m.fontSize < 36),
            AppCommand('font-smaller', '缩小终端字体', () {
              m.typography.zoom(-1, hostId: m.focus?.host.id);
            }, available: () => m.fontSize > 9),
          ];
        },
      );
    }
    // Edge-to-edge Android keeps the lock form off the status and
    // navigation bars; desktop keeps its plain centered form.
    final lockBody = Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Icon(Icons.terminal, color: Desk.accent, size: 34),
              const SizedBox(height: 18),
              const Text(
                'HSPTerm',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 22),
              ),
              const SizedBox(height: 8),
              Text(
                _vaultExists == null
                    ? '正在检查本机配置库…'
                    : _vaultExists!
                    ? '输入已有主密码解锁配置库。'
                    : '首次使用，请设置主密码。',
                style: TextStyle(fontSize: 12),
              ),
              const SizedBox(height: 20),
              TextField(
                key: const ValueKey('vault-password'),
                enabled: !_busy && !_lockedClosing && _vaultExists != null,
                controller: _password,
                obscureText: true,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: _vaultExists == false ? '设置主密码' : '主密码',
                ),
                onSubmitted: (_) {
                  if (_vaultExists == true) _unlock();
                },
              ),
              const SizedBox(height: 12),
              if (_vaultExists == false)
                TextField(
                  key: const ValueKey('vault-confirm'),
                  enabled: !_busy && !_lockedClosing,
                  controller: _confirmation,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: '确认主密码'),
                ),
              const SizedBox(height: 16),
              if (_vaultInspectionError != null)
                TextButton(
                  onPressed: _inspectVault,
                  child: Text(_vaultInspectionError!),
                ),
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    _notice!,
                    key: const ValueKey('vault-notice'),
                    style: const TextStyle(color: Desk.accent),
                  ),
                ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    _error!,
                    style: const TextStyle(color: Desk.warning),
                  ),
                ),
              FilledButton(
                key: const ValueKey('unlock-vault'),
                onPressed: _busy || _lockedClosing || _vaultExists == null
                    ? null
                    : _unlock,
                child: Text(
                  _lockedClosing
                      ? '正在退出…'
                      : _busy
                      ? (_trustedBusy ? '正在自动解锁…' : '正在打开…')
                      : _vaultExists == false
                      ? '创建配置库'
                      : '解锁配置库',
                ),
              ),
              if (_vaultExists == true)
                TextButton.icon(
                  key: const ValueKey('vault-reset-forgotten'),
                  onPressed: _busy || _lockedClosing ? null : _resetFromLock,
                  icon: const Icon(Icons.restart_alt, size: 16),
                  label: const Text('忘记主密码？重置'),
                ),
            ],
          ),
        ),
      ),
    );

    // Touch shell: the lock screen follows the interface scale too (the
    // preference file is readable before the vault opens), so the first
    // frame after unlock does not jump from one scale to another. Desktop
    // reads the same file for its panel memory only and stays unscaled.
    final scale = touchShell ? _uiLayout?.scale : null;
    return MaterialApp(
      navigatorKey: _lockNavigator,
      title: 'HSPTerm',
      debugShowCheckedModeBanner: false,
      theme: Desk.theme(false),
      builder: scale == null
          ? null
          : (_, child) => ValueListenableBuilder<double>(
              valueListenable: scale,
              builder: (_, value, _) => UiScale(scale: value, child: child!),
            ),
      home: Scaffold(
        appBar: widget.frameInitialized ? const _VaultCaption() : null,
        body: touchShell ? SafeArea(child: lockBody) : lockBody,
      ),
    );
  }
}

class _VaultCaption extends StatelessWidget implements PreferredSizeWidget {
  const _VaultCaption();

  @override
  Size get preferredSize => const Size.fromHeight(43);

  Future<void> _action(BuildContext context, String method) async {
    try {
      await prototypeWindow.invokeMethod<void>(method);
    } on PlatformException catch (error, stack) {
      AppRunLog.instance.event(
        AppLogEvent.windowFailed,
        error: error,
        stack: stack,
      );
      if (context.mounted) {
        showAppNotice(context, '原生窗口操作不可用。', level: AppNoticeLevel.error);
      }
    }
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Theme.of(context).colorScheme.surface,
    child: SizedBox(
      height: preferredSize.height,
      child: Row(
        children: [
          Expanded(
            child: WindowDragRegion(
              onAction: (method) => _action(context, method),
              child: const Padding(
                padding: EdgeInsets.only(left: 14),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text('HSPTerm'),
                ),
              ),
            ),
          ),
          WindowCaptionButtons(onAction: (method) => _action(context, method)),
        ],
      ),
    ),
  );
}

/// Root that can return to the create-vault screen after a reset. The
/// workbench's model is single-use once shut down, so a reset rebuilds the
/// whole [WorkbenchApp] under a new key instead of trying to revive it.
class WorkbenchHost extends StatefulWidget {
  const WorkbenchHost({
    super.key,
    this.frameInitialized = false,
    this.vaultPath,
    this.fileOpener,
    this.backupFiles = const NativeConfigurationBackupFiles(),
    this.resetGateway = const NativeVaultResetGateway(),
  });
  final bool frameInitialized;
  final String? vaultPath;
  final Future<void> Function(String)? fileOpener;
  final ConfigurationBackupFiles backupFiles;
  final VaultResetGateway resetGateway;
  @override
  State<WorkbenchHost> createState() => _WorkbenchHostState();
}

class _WorkbenchHostState extends State<WorkbenchHost> {
  int _generation = 0;
  String? _notice;
  @override
  Widget build(BuildContext context) => WorkbenchApp(
    key: ValueKey(_generation),
    frameInitialized: widget.frameInitialized,
    vaultPath: widget.vaultPath,
    fileOpener: widget.fileOpener,
    backupFiles: widget.backupFiles,
    resetGateway: widget.resetGateway,
    initialNotice: _notice,
    onVaultReset: (failure) => setState(() {
      _generation++;
      _notice = failure ?? '配置库已删除。请设置新的主密码；创建后可从无密码备份恢复。';
    }),
  );
}
