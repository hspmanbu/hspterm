import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show VoidCallback, kIsWeb;
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../src/rust/api.dart' as rust;
import '../src/rust/transfers.dart' as jobs;
import '../terminal/controller.dart';
import '../terminal/notifications.dart';
import 'model.dart';
import 'terminal_notifications.dart';
import 'terminal_preferences.dart';

/// What the Android system-notification side has to do. The app ships the
/// flutter_local_notifications plugin behind it; tests pass a fake.
abstract interface class SystemNoticeSink {
  /// Whether notices can be shown on this platform at all. Desktop and tests
  /// answer no; the touch shell answers yes.
  bool get supported;

  /// Asks for the notification permission (the Android 13+ runtime dialog;
  /// older systems answer without asking). True once notifications may be
  /// shown — a refusal here means the system dropped them silently.
  Future<bool> requestPermission();

  /// Shows one notification now; [payload] comes back on tap.
  Future<void> show({
    required String title,
    required String body,
    required String payload,
  });

  /// The payload of the notification that launched the app, if any.
  Future<String?> launchPayload();
}

/// One notification channel for every HSPTerm event; the id below is per
/// event, so a storm replaces rather than fills the notification shade.
const noticeChannelId = 'hspterm_events';
const noticeChannelName = 'HSPTerm 事件';
const noticeChannelDescription = 'SSH 会话断开、传输完成或失败、终端通知（仅应用在后台时）';

/// The channel every system notice goes through, created on first use.
const noticeChannel = AndroidNotificationChannel(
  noticeChannelId,
  noticeChannelName,
  description: noticeChannelDescription,
  importance: Importance.defaultImportance,
);

/// The plugin behind [SystemNoticeSink] on Android. Initialisation is lazy
/// and memoised; a tap on a notification is handed to [onTap] with the
/// payload the notification carried. Nothing happens on other platforms.
class AndroidSystemNoticeSink implements SystemNoticeSink {
  AndroidSystemNoticeSink({required this.onTap});
  final void Function(String payload) onTap;
  final _plugin = FlutterLocalNotificationsPlugin();
  Future<bool>? _ready;

  @override
  bool get supported => !kIsWeb && Platform.isAndroid;

  Future<bool> _initialize() => _ready ??= () async {
    final ok = await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
      ),
      onDidReceiveNotificationResponse: (response) {
        final payload = response.payload;
        if (payload != null) onTap(payload);
      },
    );
    if (ok != true) return false;
    await _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >()
        ?.createNotificationChannel(noticeChannel);
    return true;
  }();

  @override
  Future<bool> requestPermission() async {
    if (!supported) return false;
    try {
      if (!await _initialize()) return false;
      return await _plugin
              .resolvePlatformSpecificImplementation<
                AndroidFlutterLocalNotificationsPlugin
              >()
              ?.requestNotificationsPermission() ??
          false;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> show({
    required String title,
    required String body,
    required String payload,
  }) async {
    if (!supported) return;
    try {
      if (!await _initialize()) return;
      await _plugin.show(
        id: payload.hashCode & 0x7fffffff,
        title: title,
        body: body,
        payload: payload,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            noticeChannelId,
            noticeChannelName,
            channelDescription: noticeChannelDescription,
            importance: Importance.defaultImportance,
            priority: Priority.defaultPriority,
          ),
        ),
      );
    } catch (_) {
      // The system refused (permission revoked meanwhile, channel deleted):
      // the in-app notices are unaffected and nothing else is disturbed.
    }
  }

  @override
  Future<String?> launchPayload() async {
    if (!supported) return null;
    try {
      final details = await _plugin.getNotificationAppLaunchDetails();
      if (details == null || !details.didNotificationLaunchApp) return null;
      return details.notificationResponse?.payload;
    } catch (_) {
      return null;
    }
  }
}

/// The terminal notice hub's "desktop" side on the touch shell: a bell, OSC
/// or rule notice the hub would hand to the Windows action center goes to the
/// Android notification shade instead, through the same [sink] as the session
/// and transfer events. The hub keeps the dedupe, freshness and background
/// gates; a tap comes back through [tapped] to the hub's own currency check.
class SystemTerminalDesktopNotices implements TerminalDesktopNotices {
  SystemTerminalDesktopNotices(this.sink);
  final SystemNoticeSink sink;
  final _activations = <String, void Function(String)>{};
  bool _disposed = false;

  @override
  bool get supported => sink.supported;

  @override
  Future<void> show(
    RemoteTerminalNotice notice,
    String payload,
    void Function(String) activate,
    bool Function() stillAllowed,
  ) async {
    if (_disposed) throw StateError('系统通知已释放');
    if (!stillAllowed()) return;
    // One slot, like the Windows side: a newer notice retires the previous
    // one's activation. The text is the hub's already-redacted notice; no
    // launch URL, path or SSH command is added.
    _activations
      ..clear()
      ..[payload] = activate;
    await sink.show(
      title: notice.summary,
      body: [notice.title, notice.body].where((s) => s.isNotEmpty).join('\n'),
      payload: payload,
    );
  }

  /// A tap on one of these notifications: the hub decides whether the notice
  /// is still current and opens its terminal. True when [payload] was ours.
  bool tapped(String payload) {
    final activate = _activations.remove(payload);
    if (activate == null || _disposed) return false;
    activate(payload);
    return true;
  }

  @override
  void dispose() {
    _disposed = true;
    _activations.clear();
  }
}

/// Payloads: `tab:<tab id>` for a lost session, `transfers` for a task; the
/// terminal notice hub's own payloads pass through untouched.
String noticeTabPayload(String tabId) => 'tab:$tabId';
const noticeTransfersPayload = 'transfers';

/// Reads the stored switch — the terminal preferences' `notifications.desktop`
/// flag, shared with the Windows desktop notifications — through the
/// model's local-settings gate. Throws when the vault cannot be read.
Future<bool> systemNoticesAllowed(LiveWorkbenchModel model) async {
  final snapshot = TerminalPreferencesSnapshot.decode(
    await model.runLocalSettings(
      rust.loadTerminalPreferences,
      reportFailure: false,
    ),
  );
  return snapshot.value.notifications.desktop;
}

/// Android system notifications for what the user cannot see while the app
/// is in the background: an SSH session that dropped, a transfer that
/// finished, failed or stopped part-way (terminal notices arrive through
/// [SystemTerminalDesktopNotices]). Shown only while the app is in the
/// background (the foreground has the in-app notices), only when the user
/// turned the notifications switch on — the terminal preferences'
/// `notifications.desktop` flag, the same switch Windows calls "桌面通知" —
/// and never for an app that is closing. A tap brings the app back and
/// opens the tab or the queue the event belongs to ([activate]). Nothing
/// here reconnects, retries or touches a session.
class WorkbenchSystemNotices with WidgetsBindingObserver {
  WorkbenchSystemNotices({
    required this.model,
    required this.sink,
    required this.enabled,
    required this.activate,
  }) {
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground = state == null || state == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    model.addListener(reconcile);
    reconcile();
  }

  final LiveWorkbenchModel model;
  final SystemNoticeSink sink;

  /// Whether the user allowed system notifications (reads the stored
  /// preference; a locked or closing vault counts as no).
  final Future<bool> Function() enabled;

  /// Opens what the tapped notification was about, by its payload.
  final void Function(String payload) activate;

  final _phases = <TerminalController, String>{};
  final _listeners = <TerminalController, VoidCallback>{};
  var _tasks = <String, ({bool busy, String state})>{};
  bool _foreground = true, _disposed = false;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
  }

  /// True while the app is in the background — the only time a system
  /// notification is worth showing.
  bool get background => !_foreground;

  /// Follows the model's sessions and transfer registry; the workbench calls
  /// it on every model notification (the registry refreshes every 200 ms
  /// while tasks run).
  void reconcile() {
    if (_disposed) return;
    final sessions = model.sessions.cast<LiveTerminalSession>().toList();
    final current = {for (final s in sessions) s.controller};
    for (final controller in _listeners.keys.toList()) {
      if (!current.contains(controller)) {
        controller.removeListener(_listeners.remove(controller)!);
        _phases.remove(controller);
      }
    }
    for (final s in sessions) {
      final controller = s.controller;
      _phases.putIfAbsent(controller, () => controller.phase);
      _listeners.putIfAbsent(controller, () {
        void changed() => _phase(s, controller);
        controller.addListener(changed);
        return changed;
      });
      _phase(s, controller);
    }
    final next = <String, ({bool busy, String state})>{};
    for (final task in model.transferTasks) {
      final before = _tasks[task.id];
      next[task.id] = (busy: task.busy, state: task.state);
      if (before != null &&
          before.busy &&
          !task.busy &&
          const {
            'Complete',
            'CompleteWithSkips',
            'Failed',
            'Partial',
          }.contains(task.state)) {
        _transferEnded(task);
      }
    }
    _tasks = next;
  }

  void _phase(LiveTerminalSession session, TerminalController controller) {
    final previous = _phases[controller];
    final phase = controller.phase;
    if (previous == phase) return;
    _phases[controller] = phase;
    // Only a live connection that dropped counts; connecting attempts and
    // the user's own close never reach 'Disconnected' from 'Connected'.
    if (previous == 'Connected' &&
        (phase == 'Disconnected' || phase == 'Failed')) {
      _sessionLost(session);
    }
  }

  void _sessionLost(LiveTerminalSession session) {
    if (!_allowed) return;
    final tab = model.tabs
        .where((t) => identical(model.session(t), session))
        .firstOrNull;
    if (tab == null) return;
    final reason = session.controller.error;
    unawaited(
      _fire(
        title: 'SSH 会话已断开：${tab.name}',
        body:
            '${session.host.address}'
            '${reason == null || reason.isEmpty ? ' · 不会自动重连' : ' · $reason'}',
        payload: noticeTabPayload(tab.id),
      ),
    );
  }

  void _transferEnded(jobs.TransferTaskView task) {
    if (!_allowed) return;
    // Cancelled is the user's own doing; the rest are outcomes worth a word.
    final (verdict, failed) = switch (task.state) {
      'Complete' || 'CompleteWithSkips' => ('完成', false),
      'Failed' => ('失败', true),
      _ => ('部分完成', true),
    };
    final detail = switch (task.state) {
      'CompleteWithSkips' =>
        '${task.completed} 项，跳过 ${task.skipped} 项 · ${task.remote}',
      _ when failed => '${task.failed} 项失败、${task.conflicts} 项冲突 · 打开传输队列查看',
      _ => '${task.completed} 项 · ${task.remote}',
    };
    unawaited(
      _fire(
        title: '${task.upload ? '上传' : '下载'}$verdict：${task.name}',
        body: detail,
        payload: noticeTransfersPayload,
      ),
    );
  }

  bool get _allowed => !_disposed && background && !model.isClosing;

  Future<void> _fire({
    required String title,
    required String body,
    required String payload,
  }) async {
    try {
      var allowed = false;
      try {
        allowed = await enabled();
      } catch (_) {
        // Vault locked or closing: no system notification.
      }
      if (!allowed || !_allowed) return;
      await sink.show(title: title, body: body, payload: payload);
    } catch (_) {
      // Nothing else to disturb: the in-app notices never depended on this.
    }
  }

  /// A notification was tapped: whatever it was about is opened.
  void tapped(String payload) => activate(payload);

  /// The app was launched from a notification (cold start): open what it
  /// was about once the workbench is up.
  Future<void> launchFromNotification() async {
    final payload = await sink.launchPayload();
    if (!_disposed && payload != null) activate(payload);
  }

  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    model.removeListener(reconcile);
    for (final controller in _listeners.keys) {
      controller.removeListener(_listeners[controller]!);
    }
    _listeners.clear();
    _phases.clear();
  }
}
