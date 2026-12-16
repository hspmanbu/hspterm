import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/src/rust/transfers.dart' as jobs;
import 'package:hspterm/terminal/notifications.dart';
import 'package:hspterm/workbench/android_notices.dart';
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/notification_settings.dart';
import 'package:hspterm/workbench/terminal_preferences.dart';

import 'support/fake_backend.dart';
import 'support/terminal_cleanup.dart' show drainAsync;
import 'terminal_preferences_test.dart' show PreferencesTestGateway;

/// The Android notification side, recorded instead of shown.
class _Sink implements SystemNoticeSink {
  final shown = <({String title, String body, String payload})>[];
  int permissionRequests = 0;
  bool granted = true;
  @override
  bool supported = true;
  String? launch;
  @override
  Future<bool> requestPermission() async {
    permissionRequests++;
    return granted;
  }

  @override
  Future<void> show({
    required String title,
    required String body,
    required String payload,
  }) async {
    shown.add((title: title, body: body, payload: payload));
  }

  @override
  Future<String?> launchPayload() async => launch;
}

/// Sessions with tabs, as the workbench lists them; no vault or SSH.
class _Model extends LiveWorkbenchModel {
  _Model(this.items);
  final List<LiveTerminalSession> items;
  late final _tabs = [
    for (final s in items) TerminalTab('tab-${s.id}', s.id, s.host.name),
  ];
  @override
  List<TerminalSession> get sessions => List.unmodifiable(items);
  @override
  List<TerminalTab> get tabs => _tabs;
  @override
  TerminalSession session(TerminalTab tab) =>
      items.firstWhere((s) => s.id == tab.sessionId);
}

LiveTerminalSession _session(String id) => LiveTerminalSession(
  id,
  DemoHost('host-$id', '生产 $id', '10.0.0.$id', 'Default'),
  FakeBackend(),
)..controller.phase = 'Connected';

jobs.TransferTaskView _task(
  String state, {
  bool upload = false,
  int completed = 3,
  int failed = 0,
  int conflicts = 0,
  int skipped = 0,
}) => jobs.TransferTaskView(
  id: 'task-1',
  hostId: 'host-a',
  name: 'report',
  local: '/tmp/report',
  remote: '/srv/report',
  upload: upload,
  folder: true,
  state: state,
  busy: state == 'Running',
  discovered: 5,
  files: 5,
  directories: 1,
  completed: completed,
  failed: failed,
  conflicts: conflicts,
  skipped: skipped,
  createdFiles: 0,
  discarded: 0,
  origin: null,
  acknowledged: 5,
);

/// The app going to the background and back; one pump drains whatever the
/// observers and the async gate scheduled.
Future<void> _lifecycle(WidgetTester tester, AppLifecycleState state) async {
  tester.binding.handleAppLifecycleStateChanged(state);
  await tester.pump();
}

/// The model's own exit path: it shuts down and disposes the sessions it
/// lists (nothing here needs the native library).
Future<void> _teardown(WidgetTester tester, _Model model) async {
  await drainAsync(tester, model.shutdown());
  model.dispose();
}

Future<void> _mountEditor(
  WidgetTester tester, {
  required Future<bool> Function()? request,
  GlobalKey<TerminalNotificationEditorState>? key,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: TerminalNotificationEditor(
            key: key,
            source: const TerminalNotificationSettings(),
            revision: 'r1',
            requestSystemNotices: request,
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapSwitch(WidgetTester tester) async {
  final sw = find.byKey(const ValueKey('terminal-notify-desktop'));
  await tester.ensureVisible(sw);
  await tester.tap(sw);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'system notices stay silent in the foreground and only a live connection dropping in the background is announced',
    (tester) async {
      final source = _session('a'), other = _session('b');
      final model = _Model([source, other]);
      final sink = _Sink();
      final opened = <String>[];
      var allowed = true;
      final notices = WorkbenchSystemNotices(
        model: model,
        sink: sink,
        enabled: () async => allowed,
        activate: opened.add,
      );
      try {
        expect(notices.background, isFalse);
        // Foreground: the in-app notices own this; nothing reaches the system.
        source.controller
          ..phase = 'Disconnected'
          ..notifyListeners();
        await tester.pump();
        expect(sink.shown, isEmpty);
        await _lifecycle(tester, AppLifecycleState.paused);
        expect(notices.background, isTrue);
        // A connecting attempt that fails is not a lost session.
        source.controller
          ..phase = 'Connecting'
          ..notifyListeners();
        await tester.pump();
        source.controller
          ..phase = 'Disconnected'
          ..notifyListeners();
        await tester.pump();
        expect(sink.shown, isEmpty);
        // A live connection that drops: the tab, the host and the reason.
        source.controller.phase = 'Connected';
        source.controller.notifyListeners();
        source.controller
          ..phase = 'Disconnected'
          ..error = 'connection reset'
          ..notifyListeners();
        await tester.pump();
        expect(sink.shown, hasLength(1));
        expect(sink.shown.single.title, 'SSH 会话已断开：生产 a');
        expect(sink.shown.single.body, '10.0.0.a · connection reset');
        expect(sink.shown.single.payload, noticeTabPayload('tab-a'));
        // The same phase never repeats; 'Failed' from a live connection does.
        source.controller.notifyListeners();
        await tester.pump();
        expect(sink.shown, hasLength(1));
        source.controller.phase = 'Connected';
        model.notifyListeners();
        source.controller
          ..phase = 'Failed'
          ..error = ''
          ..notifyListeners();
        await tester.pump();
        expect(sink.shown, hasLength(2));
        expect(sink.shown.last.body, '10.0.0.a · 不会自动重连');
        // The other session is followed the same way.
        other.controller
          ..phase = 'Disconnected'
          ..notifyListeners();
        await tester.pump();
        expect(sink.shown.last.payload, noticeTabPayload('tab-b'));
        // The switch off: the event happens, nothing is shown.
        allowed = false;
        other.controller.phase = 'Connected';
        other.controller.notifyListeners();
        other.controller
          ..phase = 'Disconnected'
          ..notifyListeners();
        await tester.pump();
        expect(sink.shown, hasLength(3));
        // A vault that cannot be read counts as off.
        final closed = WorkbenchSystemNotices(
          model: model,
          sink: sink,
          enabled: () async => throw StateError('vault locked'),
          activate: opened.add,
        );
        other.controller.phase = 'Connected';
        other.controller.notifyListeners();
        other.controller
          ..phase = 'Disconnected'
          ..notifyListeners();
        await tester.pump();
        expect(sink.shown, hasLength(3));
        closed.dispose();
        // Back in the foreground: silent again.
        allowed = true;
        await _lifecycle(tester, AppLifecycleState.resumed);
        source.controller.phase = 'Connected';
        source.controller.notifyListeners();
        source.controller
          ..phase = 'Disconnected'
          ..notifyListeners();
        await tester.pump();
        expect(sink.shown, hasLength(3));
        expect(opened, isEmpty);
        expect(sink.permissionRequests, 0);
      } finally {
        notices.dispose();
        await _lifecycle(tester, AppLifecycleState.resumed);
        await _teardown(tester, model);
      }
    },
  );

  testWidgets(
    'a transfer that finished, failed or stopped part-way in the background is announced once; cancels, late arrivals and the foreground are not',
    (tester) async {
      final model = _Model([_session('a')]);
      final sink = _Sink();
      final notices = WorkbenchSystemNotices(
        model: model,
        sink: sink,
        enabled: () async => true,
        activate: (_) => fail('transfer notices open nothing here'),
      );
      try {
        // First seen already finished: nothing was waited on.
        model.transferTasks = [_task('Complete')];
        model.notifyListeners();
        await tester.pump();
        expect(sink.shown, isEmpty);
        // Running in the foreground, ended in the foreground: silent.
        model.transferTasks = [_task('Running')];
        model.notifyListeners();
        await tester.pump();
        model.transferTasks = [_task('Complete')];
        model.notifyListeners();
        await tester.pump();
        expect(sink.shown, isEmpty);
        await _lifecycle(tester, AppLifecycleState.paused);
        // Pausing the task is not an outcome.
        model.transferTasks = [_task('Paused')];
        model.notifyListeners();
        model.transferTasks = [_task('Running')];
        model.notifyListeners();
        await tester.pump();
        expect(sink.shown, isEmpty);
        // A finished download.
        model.transferTasks = [_task('Complete')];
        model.notifyListeners();
        await tester.pump();
        expect(sink.shown, hasLength(1));
        expect(sink.shown.single.title, '下载完成：report');
        expect(sink.shown.single.body, '3 项 · /srv/report');
        expect(sink.shown.single.payload, noticeTransfersPayload);
        // The same snapshot again is not a new event.
        model.notifyListeners();
        await tester.pump();
        expect(sink.shown, hasLength(1));
        // A folder that ended with skips says so.
        model.transferTasks = [_task('Running')];
        model.notifyListeners();
        model.transferTasks = [_task('CompleteWithSkips', skipped: 2)];
        model.notifyListeners();
        await tester.pump();
        expect(sink.shown.last.title, '下载完成：report');
        expect(sink.shown.last.body, '3 项，跳过 2 项 · /srv/report');
        // A failed upload names the failures and conflicts.
        model.transferTasks = [_task('Running', upload: true)];
        model.notifyListeners();
        model.transferTasks = [
          _task('Failed', upload: true, completed: 1, failed: 4, conflicts: 2),
        ];
        model.notifyListeners();
        await tester.pump();
        expect(sink.shown.last.title, '上传失败：report');
        expect(sink.shown.last.body, '4 项失败、2 项冲突 · 打开传输队列查看');
        // Part-way: still an outcome worth a word.
        model.transferTasks = [_task('Running')];
        model.notifyListeners();
        model.transferTasks = [_task('Partial', completed: 2, failed: 1)];
        model.notifyListeners();
        await tester.pump();
        expect(sink.shown.last.title, '下载部分完成：report');
        expect(sink.shown.last.body, '1 项失败、0 项冲突 · 打开传输队列查看');
        // The user's own cancel: silent.
        model.transferTasks = [_task('Running')];
        model.notifyListeners();
        model.transferTasks = [_task('Cancelled')];
        model.notifyListeners();
        await tester.pump();
        expect(sink.shown, hasLength(4));
        // Disposed: nothing follows the registry any more.
        notices.dispose();
        model.transferTasks = [_task('Running')];
        model.notifyListeners();
        model.transferTasks = [_task('Complete')];
        model.notifyListeners();
        await tester.pump();
        expect(sink.shown, hasLength(4));
      } finally {
        notices.dispose();
        await _lifecycle(tester, AppLifecycleState.resumed);
        await _teardown(tester, model);
      }
    },
  );

  testWidgets(
    'a tap opens what the notification was about; a cold start from one does the same, and nothing happens without a payload',
    (tester) async {
      final source = _session('a');
      final model = _Model([source]);
      final sink = _Sink();
      final opened = <String>[];
      final notices = WorkbenchSystemNotices(
        model: model,
        sink: sink,
        enabled: () async => true,
        activate: opened.add,
      );
      try {
        notices.tapped(noticeTabPayload('tab-a'));
        notices.tapped(noticeTransfersPayload);
        expect(opened, ['tab:tab-a', 'transfers']);
        // A cold start from a notification opens what it was about once the
        // workbench is up; without a payload nothing opens.
        sink.launch = noticeTransfersPayload;
        unawaited(notices.launchFromNotification());
        await tester.pump();
        expect(opened.last, 'transfers');
        sink.launch = null;
        unawaited(notices.launchFromNotification());
        await tester.pump();
        expect(opened, hasLength(3));
        // Disposed: a late launch payload is ignored.
        notices.dispose();
        sink.launch = 'tab:tab-a';
        unawaited(notices.launchFromNotification());
        await tester.pump();
        expect(opened, hasLength(3));
      } finally {
        notices.dispose();
        await _teardown(tester, model);
      }
    },
  );

  test('the terminal notice hub side shows the redacted notice text and keeps one activation per payload', () async {
    final sink = _Sink();
    final desktop = SystemTerminalDesktopNotices(sink);
    expect(desktop.supported, isTrue);
    const notice = RemoteTerminalNotice(
      policy: '1',
      kind: 'osc',
      title: '构建完成',
      body: 'exit 0',
      foreground: false,
      background: true,
      desktop: true,
    );
    final activations = <String>[];
    // Retired before delivery: nothing shown, nothing to tap.
    await desktop.show(notice, 'p1', activations.add, () => false);
    expect(sink.shown, isEmpty);
    expect(desktop.tapped('p1'), isFalse);
    await desktop.show(notice, 'p2', activations.add, () => true);
    expect(sink.shown.single, (
      title: '远端终端通知',
      body: '构建完成\nexit 0',
      payload: 'p2',
    ));
    // A newer notice retires the older activation, like the Windows slot.
    await desktop.show(
      const RemoteTerminalNotice(
        policy: '1',
        kind: 'bell',
        title: '',
        body: '',
        foreground: false,
        background: true,
        desktop: true,
      ),
      'p3',
      activations.add,
      () => true,
    );
    expect(sink.shown.last.title, '终端响铃');
    expect(sink.shown.last.body, '');
    expect(desktop.tapped('p2'), isFalse);
    expect(desktop.tapped('p3'), isTrue);
    expect(desktop.tapped('p3'), isFalse, reason: 'consumed once');
    expect(activations, ['p3']);
    desktop.dispose();
    expect(desktop.tapped('p3'), isFalse);
    await expectLater(
      desktop.show(notice, 'p4', activations.add, () => true),
      throwsStateError,
    );
    expect(sink.supported, isTrue);
    sink.supported = false;
    expect(desktop.supported, isFalse);
  });

  testWidgets(
    'touch shell: the switch is the Android system notification and asks the system; a refusal keeps the choice and names the settings',
    (tester) => _onAndroid(() async {
      final key = GlobalKey<TerminalNotificationEditorState>();
      var granted = true, requests = 0;
      await _mountEditor(
        tester,
        key: key,
        request: () async {
          requests++;
          return granted;
        },
      );
      expect(find.text('Android 系统通知'), findsOneWidget);
      expect(find.text('Windows 桌面通知'), findsNothing);
      expect(key.currentState!.read().desktop, isFalse);
      expect(requests, 0, reason: 'no dialog before the switch turns on');
      await _tapSwitch(tester);
      expect(requests, 1);
      expect(key.currentState!.read().desktop, isTrue);
      expect(find.textContaining('系统设置'), findsNothing);
      // Off again: no request, the preference back to off.
      await _tapSwitch(tester);
      expect(requests, 1);
      expect(key.currentState!.read().desktop, isFalse);
      // Refused: the switch stays as set, the hint says where to grant it.
      granted = false;
      await _tapSwitch(tester);
      expect(requests, 2);
      expect(key.currentState!.read().desktop, isTrue);
      expect(find.textContaining('请在系统设置中允许 HSPTerm 发送通知'), findsOneWidget);
      // A reload of the stored settings clears the refusal hint.
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: TerminalNotificationEditor(
                key: key,
                source: const TerminalNotificationSettings(desktop: true),
                revision: 'r2',
                requestSystemNotices: () async => false,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('系统设置'), findsNothing);
      expect(find.textContaining('Android 13 及以上'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }),
  );

  testWidgets('desktop: the switch stays the Windows one and asks nothing', (
    tester,
  ) async {
    expect(touchShell, isFalse);
    final key = GlobalKey<TerminalNotificationEditorState>();
    var requests = 0;
    await _mountEditor(
      tester,
      key: key,
      request: () async {
        requests++;
        return true;
      },
    );
    expect(find.text('Windows 桌面通知'), findsOneWidget);
    expect(find.text('Android 系统通知'), findsNothing);
    await _tapSwitch(tester);
    expect(key.currentState!.read().desktop, isTrue);
    expect(requests, 0);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'touch shell: the preferences panel wires the request through and the save confirmation describes the Android switch',
    (tester) => _onAndroid(() async {
      final gateway = PreferencesTestGateway();
      var requests = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: TerminalPreferencesPanel(
                gateway: gateway,
                requestSystemNotices: () async {
                  requests++;
                  return true;
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final sw = find.byKey(const ValueKey('terminal-notify-desktop'));
      await tester.ensureVisible(sw);
      await tester.tap(sw);
      await tester.pumpAndSettle();
      expect(requests, 1);
      expect(find.text('Android 系统通知'), findsOneWidget);
      final save = find.byKey(const ValueKey('terminal-preferences-save'));
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Android系统通知开启；远端正文预览关闭。系统通知仅在应用退后台时提示'),
        findsOneWidget,
      );
      expect(find.textContaining('Windows桌面通知'), findsNothing);
      await tester.tap(
        find.byKey(const ValueKey('terminal-preferences-confirm')),
      );
      await tester.pumpAndSettle();
      expect(gateway.saves, 1);
      expect(gateway.received!.notifications.desktop, isTrue);
      await tester.pumpWidget(const SizedBox());
    }),
  );

  testWidgets(
    'desktop: the save confirmation still describes the Windows switch and SFTP tasks',
    (tester) async {
      final gateway = PreferencesTestGateway();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: TerminalPreferencesPanel(gateway: gateway),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final sw = find.byKey(const ValueKey('terminal-notify-desktop'));
      await tester.ensureVisible(sw);
      await tester.tap(sw);
      await tester.pumpAndSettle();
      final save = find.byKey(const ValueKey('terminal-preferences-save'));
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Windows桌面通知开启；远端正文预览关闭。SFTP任务不发送桌面通知。'),
        findsOneWidget,
      );
      expect(find.textContaining('Android'), findsNothing);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(gateway.saves, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );
}

Future<void> _onAndroid(Future<void> Function() body) async {
  touchShellOverride = true;
  try {
    await body();
  } finally {
    touchShellOverride = null;
  }
}
