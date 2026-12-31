import 'operation_notice.dart';
import '../app_notice.dart';
import '../run_log.dart';
import '../terminal/application_keys.dart';
import 'command_palette.dart';

import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'design.dart';
import 'files.dart';
import 'hosts.dart';
import 'local_files.dart';
import 'model.dart';
import 'back_policy.dart';
import '../platform/touch_shell.dart';
import 'settings.dart';
import 'queue.dart';
import 'workspace.dart';
import 'tabs.dart';
import 'window_chrome.dart';
import '../workbench/ui_layout_prefs.dart' show UiScale;
import '../workbench/panel_transfer.dart';

const prototypeWindow = MethodChannel('hspterm/prototype_window');

Future<bool> initializeWindowFrame() async {
  try {
    await prototypeWindow.invokeMethod<void>('initialize');
    AppRunLog.instance.event(AppLogEvent.windowReady);
    return true;
  } on MissingPluginException {
    return false;
  } on PlatformException catch (error, stack) {
    AppRunLog.instance.event(
      AppLogEvent.windowFailed,
      error: error,
      stack: stack,
    );
    return false;
  }
}

class PrototypeApp extends StatefulWidget {
  const PrototypeApp({
    super.key,
    this.model,
    this.frameInitialized = false,
    this.terminalBuilder,
    this.sidebarBuilder,
    this.transferSettingsBuilder,
    this.fileOpenSettingsBuilder,
    this.sshNetworkSettingsBuilder,
    this.displaySettingsBuilder,
    this.historySettingsBuilder,
    this.navigatorKey,
    this.extraCommands,
    this.paletteBinding = const PaletteBinding(),
    this.paletteSettingsBuilder,
    this.typographySettingsBuilder,
    this.terminalPreferencesBuilder,
    this.diagnosticsBuilder,
    this.statusBarBuilder,
    this.noticeBuilder,
    this.backupSettingsBuilder,
    this.appearanceSettingsBuilder,
    this.sftpViewSettingsBuilder,
    this.touchKeybarBuilder,
    this.touchKeybarSettingsBuilder,
    this.touchQuickCommandsBuilder,
    this.uiScaleSettingsBuilder,
    this.localFilesBuilder,
    this.panelQueueBuilder,
    this.uiScale,
    this.onPanelWidthSettled,
    this.quickCommandsBuilder,
    this.quickCommandsAbove,
    this.quickCommandsSettingsBuilder,
  });
  final WorkbenchModel? model;
  final bool frameInitialized;
  final TerminalSurfaceBuilder? terminalBuilder;
  final WidgetBuilder? sidebarBuilder;

  /// Touch shell: the "本地文件" pane's content; defaults to the shared
  /// local-files panel over the workbench's own store.
  final WidgetBuilder? localFilesBuilder;
  final WidgetBuilder? transferSettingsBuilder;
  final WidgetBuilder? fileOpenSettingsBuilder;
  final WidgetBuilder? sshNetworkSettingsBuilder;
  final WidgetBuilder? displaySettingsBuilder;
  final WidgetBuilder? historySettingsBuilder;
  final GlobalKey<NavigatorState>? navigatorKey;
  final List<AppCommand> Function()? extraCommands;
  final PaletteBinding paletteBinding;
  final WidgetBuilder? paletteSettingsBuilder;
  final WidgetBuilder? typographySettingsBuilder;
  final WidgetBuilder? terminalPreferencesBuilder;
  final WidgetBuilder? diagnosticsBuilder;
  final WidgetBuilder? statusBarBuilder;
  final WidgetBuilder? noticeBuilder;
  final WidgetBuilder? backupSettingsBuilder;
  final WidgetBuilder? appearanceSettingsBuilder;
  final WidgetBuilder? sftpViewSettingsBuilder;

  /// Android touch shell: soft-keyboard auxiliary key strip, built at the
  /// bottom of the shell only while the IME is open (second argument).
  final Widget Function(BuildContext context, bool keyboardOpen)?
  touchKeybarBuilder;

  /// Android touch shell: settings entry of the key strip (hides with the
  /// soft keyboard, or stays at the bottom of the terminal).
  final WidgetBuilder? touchKeybarSettingsBuilder;

  /// Android touch shell: the quick-command area under the terminal, built
  /// like the key strip (second argument: the soft keyboard is open). The
  /// workbench builds the desktop's segmented area there in landscape only —
  /// portrait has no room and reaches the commands through the strip's 快
  /// key instead — and leaves it out while the keyboard is up, so the
  /// terminal keeps the little height a phone has left.
  final Widget Function(BuildContext context, bool keyboardOpen)?
  touchQuickCommandsBuilder;

  /// Android touch shell: settings entry of the interface scale (外观).
  final WidgetBuilder? uiScaleSettingsBuilder;

  /// Android touch shell: the interface scale applied to the whole app (see
  /// [UiScale]); null or 1 leaves the shell exactly as it was.
  final ValueListenable<double>? uiScale;

  /// The transfer queue as a panel content of its own (the panel rail's
  /// 传输队列 entry, on the touch shell in landscape and on the desktop);
  /// defaults to the prototype queue.
  final WidgetBuilder? panelQueueBuilder;

  /// The side panel width once a drag of its boundary settled, for the
  /// device-local memory (both shells).
  final ValueChanged<double>? onPanelWidthSettled;

  /// Desktop: the quick-command area, built under the terminal column —
  /// or above the terminal while [quickCommandsAbove] says so. Null (the
  /// touch shell, the mock prototype) leaves the terminal as it was.
  final WidgetBuilder? quickCommandsBuilder;

  /// Desktop: true while the quick-command area belongs above the
  /// terminal; the column re-orders when this changes.
  final ValueListenable<bool>? quickCommandsAbove;

  /// Desktop: settings entry of the quick-command area (终端与输入).
  final WidgetBuilder? quickCommandsSettingsBuilder;
  @override
  State<PrototypeApp> createState() => PrototypeAppState();
}

class PrototypeAppState extends State<PrototypeApp> {
  late final WorkbenchModel m;
  final _hosts = GlobalKey<HostManagerState>();
  final _settings = GlobalKey<SettingsPageState>();
  final _navigator = GlobalKey<NavigatorState>();
  late final AppLifecycleListener _lifecycle;
  Future<AppExitResponse>? _exitDecision;
  bool _exitApproved = false, _commandPanelOpen = false;
  final _recentCommands = RecentAppCommands();
  final _back = BackPolicy();
  String _settingsCategory = '外观';
  @override
  void initState() {
    super.initState();
    m = widget.model ?? WorkbenchModel();
    _lifecycle = AppLifecycleListener(onExitRequested: _requestExit);
    if (!widget.frameInitialized) unawaited(initializeWindowFrame());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    if (widget.model == null) m.dispose();
    super.dispose();
  }

  Future<bool> leave() async {
    if (m.page == WorkPage.hosts) {
      return await (_hosts.currentState?.canLeave() ?? Future.value(true));
    }
    if (m.page == WorkPage.settings) {
      return await (_settings.currentState?.canLeave() ?? Future.value(true));
    }
    return true;
  }

  Future<void> navigate(WorkPage p) async {
    if (p == m.page || await leave()) m.show(p);
  }

  /// Opens the settings page at [category] (one of the `categories` keys),
  /// honoring the leave guards of the current page.
  Future<void> openSettingsCategory(String category) async {
    _settingsCategory = category;
    await navigate(WorkPage.settings);
  }

  /// Shared by local tabs and external notification activation. Capture an ID,
  /// never navigate directly around draft guards or resurrect a closed target.
  Future<bool> activateTab(String id) async {
    if (!mounted || m.isClosing || m.tabById(id) == null) return false;
    if (!await leave()) return false;
    if (!mounted || m.isClosing || m.tabById(id) == null) return false;
    m.selectTab(id);
    return true;
  }

  Future<void> tab(String id) async {
    await activateTab(id);
  }

  /// Narrow touch shell: show one pane at a time (terminal, or the SFTP
  /// panel with its queue maximized or not).
  Future<void> touchPane(
    bool sidebar, {
    bool queue = false,
    bool local = false,
  }) async {
    if (m.page != WorkPage.workspace && !await leave()) return;
    if (!mounted || m.isClosing) return;
    // A session exists but the quick-connect page is up (the + strip's new
    // tab): a pane tab means the workbench, not the start page. 本地文件
    // needs no host at all, so it leaves the page without a session too.
    if ((m.sessions.isNotEmpty && m.root != null) || local) {
      m.startPage = false;
    }
    m.sidebar = sidebar;
    // The terminal tab keeps whichever file pane was last in front; the
    // SFTP and 本地文件 tabs select it explicitly.
    if (sidebar) m.localFiles = local;
    m.queueMaximized = queue;
    m.filesMaximized = false;
    m.show(WorkPage.workspace);
  }

  /// The workspace page: the quick-connect page or the workbench. On a
  /// phone (one pane at a time) 本地文件 is the one pane that shows without
  /// a host: no start page in front of it. Landscape and the desktop keep
  /// the panel rail beside the quick-connect page, with a terminal area
  /// that no session fills yet — there the start page stays in it (see
  /// [_WorkbenchBody.startPage]), with 本地文件 in the panel.
  Widget _workspace({required bool narrow, required bool keyboardOpen}) {
    final start = StartPage(
      model: m,
      manage: () => navigate(WorkPage.hosts),
      create: () async {
        await navigate(WorkPage.hosts);
        await WidgetsBinding.instance.endOfFrame;
        if (m.page == WorkPage.hosts) {
          _hosts.currentState?.choose(null);
        }
      },
    );
    Widget body(WidgetBuilder? startPage) => _WorkbenchBody(
      model: m,
      exit: _exitApp,
      terminalBuilder: widget.terminalBuilder,
      sidebarBuilder: widget.sidebarBuilder,
      localFilesBuilder: widget.localFilesBuilder,
      panelQueueBuilder: widget.panelQueueBuilder,
      touchKeybarBuilder: widget.touchKeybarBuilder,
      touchQuickCommandsBuilder: widget.touchQuickCommandsBuilder,
      keyboardOpen: keyboardOpen,
      onPanelWidthSettled: widget.onPanelWidthSettled,
      narrow: narrow,
      startPage: startPage,
      quickCommandsBuilder: widget.quickCommandsBuilder,
      quickCommandsAbove: widget.quickCommandsAbove,
    );
    final hostless = m.root == null;
    if (touchShell && narrow) {
      return m.startPage || (hostless && !m.localFiles) ? start : body(null);
    }
    // Landscape and the desktop: the panel rail stands beside the
    // quick-connect page too — the + strip's new tab, or no session at all
    // — and the page fills the terminal area, whatever pane the panel
    // selected. On the desktop that keeps the icon rail at the window's
    // left edge in every workbench state.
    return body(m.startPage || hostless ? (_) => start : null);
  }

  void _backHint(BuildContext context, String text, {Duration? duration}) {
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(text),
          duration: duration ?? _back.window,
          behavior: SnackBarBehavior.floating,
        ),
      );
  }

  /// Touch shell status line: the workbench's stacked status (connection
  /// details under the resource sample, each at the whole bar width — see
  /// WorkbenchConnectionStatus.stacked) and nothing else. The app name, the
  /// quiet notice box and the theme tag of the desktop row cost the phone
  /// bar the room the sample needed; quiet notices still reach the user
  /// through the warning/error SnackBars. The mock prototype stacks its own
  /// two texts the same way.
  Widget _touchStatus(BuildContext context) {
    final status = widget.statusBarBuilder?.call(context);
    if (status != null) {
      // Tablets keep the desktop's quiet notice box beside the status; a
      // phone has no room for it (warnings and errors still pop up). The
      // phone/tablet split counts the width before the interface scale.
      if (!touchNarrowLayout(context)) {
        return Row(
          children: [
            SizedBox(
              width: (MediaQuery.sizeOf(context).width * .16).clamp(0.0, 220.0),
              child: const QuietNoticeView(),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Align(alignment: Alignment.centerRight, child: status),
            ),
          ],
        );
      }
      return Align(alignment: Alignment.centerRight, child: status);
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Text(
          m.isMock ? 'UI 原型 · 模拟数据' : 'HSPTerm',
          style: const TextStyle(fontSize: 11),
        ),
        if (m.focus != null)
          Text(
            m.isMock
                ? 'RTT —  ·  PTY 模拟  ·  ${m.transfers.length} 个任务'
                : '${m.focus!.statusLabel} · ${m.sessions.length} 个终端 · ${m.totalTransferCount} 个任务',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 10, color: Theme.of(context).hintColor),
          ),
      ],
    );
  }

  /// Android system back: an open panel closes first, a secondary page
  /// returns to the workspace, and on the terminal a second press within the
  /// window moves the task to the background. Never exits the process, never
  /// closes a session, never reconnects.
  Future<void> _systemBack(BuildContext context) async {
    if (m.isClosing) return;
    final hosts = _hosts.currentState;
    if (m.page == WorkPage.hosts && hosts != null && hosts.touchFormShowing) {
      await hosts.touchBackToList();
      return;
    }
    // Landscape: the 本地文件 panel beside the quick-connect page (which
    // stays in the terminal area) closes first too.
    final panelOpen =
        m.page == WorkPage.workspace &&
        m.sidebar &&
        (!m.startPage || (touchShell && !m.touchNarrow && m.localFiles));
    switch (_back.press(
      panelOpen: panelOpen,
      onWorkspace: m.page == WorkPage.workspace,
    )) {
      case BackAction.closePanel:
        m.sidebar = false;
        m.queueMaximized = false;
        m.filesMaximized = false;
        // With no host there is no terminal to close the pane onto: back
        // to the quick-connect page.
        if (m.root == null) m.startPage = true;
        m.changed();
      case BackAction.backToWorkspace:
        if (await leave() && mounted) m.show(WorkPage.workspace);
      case BackAction.armBackground:
        _backHint(context, '再按一次返回键退到后台；会话保持连接。');
      case BackAction.background:
        final moved = await moveAndroidTaskToBack();
        if (!moved && mounted && context.mounted) {
          _backHint(
            context,
            '当前安装包尚未接入“退到后台”的原生支持，请使用系统主页键或手势回到桌面；会话保持连接，不会自动重连。',
            duration: const Duration(seconds: 4),
          );
        }
    }
  }

  Future<AppExitResponse> _requestExit({bool alwaysConfirm = false}) {
    if (_exitApproved) return Future.value(AppExitResponse.exit);
    return _exitDecision ??= _decideExit(alwaysConfirm: alwaysConfirm)
        .whenComplete(() => _exitDecision = null);
  }

  Future<AppExitResponse> _decideExit({bool alwaysConfirm = false}) async {
    final context = (widget.navigatorKey ?? _navigator).currentContext;
    if (context == null || !mounted) return AppExitResponse.exit;
    final active =
        m.activeTransferCount > 0 ||
        m.hasPendingExternalDelivery ||
        m.hasActiveSessions ||
        m.hasActiveEditors;
    if (active || alwaysConfirm) {
      if (!await confirm(
        context,
        m.isMock ? '退出 HSPTerm 原型？' : '退出 HSPTerm？',
        m.isMock
            ? '还有模拟会话或传输任务。关闭后原型数据不会保留；正式版将在退出前保存未完成任务并有序释放连接。'
            : !active
            ? '没有活动的 SSH 会话、编辑文档或传输任务。退出将关闭应用。'
            : m.hasActiveEditors
            ? '还有活动编辑文档。退出将停止当前编辑操作、保留本机加密草稿，关闭连接并释放终端临时历史。'
            : '还有活动 SSH 会话。退出将关闭连接并释放终端临时历史。',
        accept: '退出',
      )) {
        return AppExitResponse.cancel;
      }
    }
    if (!await leave()) return AppExitResponse.cancel;
    try {
      await m.shutdown();
    } catch (error) {
      if (context.mounted) {
        notice(context, '退出前保存或资源释放失败，未退出：$error', level: AppNoticeLevel.error);
      }
      return AppExitResponse.cancel;
    }
    return AppExitResponse.exit;
  }

  /// Touch shell bottom bar: the explicit "退出应用". Always confirmed; then
  /// the same ordered shutdown as the desktop close button (sessions, editors,
  /// drafts) and finally the Android activity finishes with its engine. The
  /// system back key never comes here — it keeps the sessions alive.
  Future<void> _exitApp() async {
    if (m.isClosing) return;
    if (await _requestExit(alwaysConfirm: true) != AppExitResponse.exit ||
        !mounted) {
      return;
    }
    _exitApproved = true;
    final finished = await finishAndroidApp();
    if (!finished && mounted) {
      // No native hook: finishing the task is the embedding's own exit.
      await SystemNavigator.pop();
    }
  }

  Future<void> window(BuildContext context, String method) async {
    if (method == 'close') {
      if (await _requestExit() != AppExitResponse.exit) return;
      _exitApproved = true;
    }
    try {
      await prototypeWindow.invokeMethod<void>(method);
    } on MissingPluginException {
      _exitApproved = false;
      if (context.mounted) notice(context, '本平台原生窗口按钮尚未接入；请使用系统标题栏。');
    } on PlatformException {
      _exitApproved = false;
      if (context.mounted) notice(context, '原生窗口操作不可用；请使用系统标题栏。');
    }
  }

  Future<void> commandPanel(BuildContext context) async {
    if (_commandPanelOpen) return;
    _commandPanelOpen = true;
    try {
      final commands = <AppCommand>[
        ...(widget.extraCommands?.call() ?? const <AppCommand>[]),
        AppCommand('hosts', '主机管理', () => navigate(WorkPage.hosts)),
        AppCommand('settings', '设置与字体', () async {
          _settingsCategory = '外观';
          await navigate(WorkPage.settings);
        }),
        AppCommand('new-terminal', '新建终端标签', () async {
          if (await leave()) m.newTab();
        }),
        if (m.focus != null) ...[
          // The same as the icon rail's entries: a tap on the panel in
          // front collapses it, any other opens or switches to it.
          AppCommand(
            'sftp',
            '打开或收起 SFTP 面板',
            () => m.toggleTouchPanel(WorkbenchPanel.sftp),
            available: () => m.focus != null,
          ),
          AppCommand(
            'queue',
            '打开或切换到传输队列面板',
            () => m.openTouchPanel(WorkbenchPanel.queue),
            available: () => m.focus != null,
          ),
        ],
        for (final t in m.tabs)
          AppCommand(
            'session:${t.id}',
            '切换终端 · ${t.name}',
            () => tab(t.id),
            available: () => m.tabById(t.id) != null,
          ),
      ];
      final selected = await showAppCommandPalette(
        context,
        commands: commands,
        recent: _recentCommands,
        changes: Listenable.merge([
          m,
          ...commands
              .map((c) => c.availableChanges)
              .whereType<Listenable>()
              .toSet(),
        ]),
      );
      if (!mounted || selected == null || !selected.allowed) return;
      _recentCommands.record(selected.id);
      await selected.run();
    } catch (error) {
      if (mounted) m.reportOperation(error);
    } finally {
      _commandPanelOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: m,
    builder: (_, _) => MaterialApp(
      title: m.isMock ? 'HSPTerm · UI 原型' : 'HSPTerm',
      navigatorKey: widget.navigatorKey ?? _navigator,
      debugShowCheckedModeBanner: false,
      theme: Desk.theme(m.light),
      builder: (_, child) {
        final scoped = ApplicationKeyScope(
          binding: widget.paletteBinding,
          openPalette: () async {
            final context = (widget.navigatorKey ?? _navigator).currentContext;
            if (mounted && context != null) await commandPanel(context);
          },
          child: child!,
        );
        // Touch shell interface scale: the whole shell below the navigator
        // (routes, dialogs and menus included) lays out in a window `scale`
        // times smaller and paints `scale` times larger. The same widget
        // instance stays the child, so a scale change resizes without
        // rebuilding any state. Desktop passes no scale.
        final scale = widget.uiScale;
        return scale == null
            ? scoped
            : ValueListenableBuilder<double>(
                valueListenable: scale,
                builder: (_, value, _) => UiScale(scale: value, child: scoped),
              );
      },
      home: Builder(
        builder: (context) {
          // Android touch shell: one pane at a time below the breakpoint, the
          // soft-keyboard key strip and the system back policy. Desktop keeps
          // its exact widget tree. The breakpoint counts the window width
          // before the interface scale, so enlarging the interface never
          // turns a tablet into the phone layout.
          final touch = touchShell;
          final narrow = touch && touchNarrowLayout(context);
          final keyboardOpen =
              touch && MediaQuery.viewInsetsOf(context).bottom > 0;
          m.touchNarrow = narrow;
          final column = Column(
            children: [
              Container(
                height: 43,
                color: Theme.of(context).colorScheme.surface,
                child: Row(
                  children: [
                    // Touch shell: no app icon and no "HSPTerm" caption —
                    // the bar starts with the host manager, so the tabs get
                    // the width (the system has no window to drag here).
                    if (touch)
                      const SizedBox(width: 6)
                    else ...[
                      const SizedBox(width: 10),
                      GestureDetector(
                        onPanStart: touch
                            ? null
                            : (_) => window(context, 'drag'),
                        onDoubleTap: touch
                            ? null
                            : () => window(context, 'maximize'),
                        onSecondaryTapUp:
                            !touch && NativeMaximizeRegion.supported
                            ? (_) => window(context, 'systemMenu')
                            : null,
                        child: Container(
                          width: 27,
                          height: 27,
                          decoration: BoxDecoration(
                            color: Theme.of(context).colorScheme.primary
                                .withValues(alpha: .12),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Icon(
                            Icons.terminal,
                            color: Theme.of(context).colorScheme.primary,
                            size: 18,
                          ),
                        ),
                      ),
                      const SizedBox(width: 9),
                      // Window dragging/caption belong to desktop; the
                      // touch shell has no native window to drag.
                      WindowDragRegion(
                        onAction: (action) => window(context, action),
                        child: const Text(
                          'HSPTerm',
                          style: TextStyle(
                            fontFamily: Desk.mono,
                            fontWeight: FontWeight.w600,
                            fontSize: 13,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                    ],
                    Tool(
                      Icons.dns_outlined,
                      '主机管理',
                      () => navigate(WorkPage.hosts),
                      active: m.page == WorkPage.hosts,
                      key: const ValueKey('nav-hosts'),
                    ),
                    Expanded(
                      child: m.tabGroups.length == 1
                          ? TerminalTabStrip(
                              model: m,
                              group: m.layoutGroups.single,
                              canLeave: leave,
                              onWindowAction: touch
                                  ? null
                                  : (action) => window(context, action),
                              onNewTab: () async {
                                m.newTab();
                              },
                            )
                          : Row(
                              children: [
                                const SizedBox(width: 12),
                                if (m.tabs.isNotEmpty)
                                  Flexible(
                                    flex: 2,
                                    child: Text(
                                      '${m.tabs.length} 个终端 · ${m.tabGroups.length} 个标签组',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: Theme.of(context).hintColor,
                                      ),
                                    ),
                                  ),
                                // With every tab closed no strip exists;
                                // keep the new-tab entry where the first
                                // card would start until one is opened.
                                if (m.tabGroups.isEmpty)
                                  Tool(Icons.add, '新建终端标签', () async {
                                    if (await leave()) m.newTab();
                                  }, key: const ValueKey('new-terminal')),
                                Expanded(
                                  child: WindowDragRegion(
                                    onAction: (action) =>
                                        window(context, action),
                                    child: const SizedBox.expand(),
                                  ),
                                ),
                                if (m.focusedGroup != null &&
                                    (m.page != WorkPage.workspace ||
                                        m.startPage))
                                  TextButton(
                                    onPressed: () =>
                                        tab(m.focusedGroup!.selectedId),
                                    child: const Text('返回终端'),
                                  ),
                                if (m.maximizedGroupId != null)
                                  TextButton.icon(
                                    onPressed: () =>
                                        m.maximize(m.maximizedGroupId!),
                                    icon: const Icon(
                                      Icons.fullscreen_exit,
                                      size: 15,
                                    ),
                                    label: const Text('恢复布局'),
                                  ),
                              ],
                            ),
                    ),
                    // Touch shell: no split layout on Android, so no group
                    // menu icon; its three terminal entries live in the
                    // application menu below.
                    if (m.tabGroups.length == 1 &&
                        m.page == WorkPage.workspace &&
                        !m.startPage &&
                        !touch)
                      GroupActions(model: m, group: m.layoutGroups.single),
                    PopupMenuButton<String>(
                      key: const ValueKey('app-menu'),
                      tooltip: '应用菜单',
                      icon: const Icon(Icons.more_horiz, size: 18),
                      onSelected: (s) {
                        final group = m.layoutGroups.length == 1
                            ? m.layoutGroups.single
                            : null;
                        if (group != null &&
                            terminalGroupAction(context, m, group, s)) {
                          return;
                        }
                        if (s == 'settings') {
                          _settingsCategory = '外观';
                          navigate(WorkPage.settings);
                        }
                        if (s == 'commands') commandPanel(context);
                        if (s == 'theme') {
                          m.chooseTheme(!m.light);
                        }
                        if (s == 'sync') {
                          if (widget.backupSettingsBuilder == null) {
                            notice(context, '配置同步为原型入口；未连接外部服务');
                          } else {
                            _settingsCategory = '加密与同步';
                            navigate(WorkPage.settings);
                          }
                        }
                      },
                      itemBuilder: (_) => [
                        const DeskMenuItem(
                          value: 'settings',
                          child: Text('设置'),
                        ),
                        const DeskMenuItem(
                          value: 'commands',
                          child: Text('应用命令面板'),
                        ),
                        DeskMenuItem(
                          value: 'theme',
                          enabled: m.themeAvailable,
                          child: Text('切换深色 / 浅色'),
                        ),
                        // The group menu's terminal entries, for the touch
                        // shell that has no group-layout icon (only where
                        // the icon would have shown: one group, a terminal
                        // in front).
                        if (touch &&
                            m.tabGroups.length == 1 &&
                            m.page == WorkPage.workspace &&
                            !m.startPage) ...[
                          const DeskMenuDivider(),
                          ...terminalGroupMenuItems(m),
                        ],
                        const DeskMenuDivider(),
                        DeskMenuItem(
                          value: 'sync',
                          child: Text(
                            widget.backupSettingsBuilder == null
                                ? '配置同步 / 导入导出 · 原型'
                                : '加密备份 / 恢复与同步',
                          ),
                        ),
                      ],
                    ),
                    if (!touch)
                      WindowCaptionButtons(
                        onAction: (action) => window(context, action),
                      ),
                  ],
                ),
              ),
              const Divider(height: 1),
              if (widget.noticeBuilder != null) widget.noticeBuilder!(context),
              OperationNotice(model: m),
              Expanded(
                child: switch (m.page) {
                  WorkPage.hosts => HostManager(key: _hosts, model: m),
                  WorkPage.settings => SettingsPage(
                    key: _settings,
                    appearanceSettingsBuilder: widget.appearanceSettingsBuilder,
                    sftpViewSettingsBuilder: widget.sftpViewSettingsBuilder,
                    initialCategory: _settingsCategory,
                    model: m,
                    transferSettingsBuilder: widget.transferSettingsBuilder,
                    backupSettingsBuilder: widget.backupSettingsBuilder,
                    displaySettingsBuilder: widget.displaySettingsBuilder,
                    historySettingsBuilder: widget.historySettingsBuilder,
                    paletteSettingsBuilder: widget.paletteSettingsBuilder,
                    typographySettingsBuilder: widget.typographySettingsBuilder,
                    terminalPreferencesBuilder:
                        widget.terminalPreferencesBuilder,
                    touchKeybarSettingsBuilder:
                        widget.touchKeybarSettingsBuilder,
                    uiScaleSettingsBuilder: widget.uiScaleSettingsBuilder,
                    quickCommandsSettingsBuilder:
                        widget.quickCommandsSettingsBuilder,
                    diagnosticsBuilder: widget.diagnosticsBuilder,
                    fileOpenSettingsBuilder: widget.fileOpenSettingsBuilder,
                    sshNetworkSettingsBuilder: widget.sshNetworkSettingsBuilder,
                  ),
                  WorkPage.workspace => _workspace(
                    narrow: narrow,
                    keyboardOpen: keyboardOpen,
                  ),
                },
              ),
              // The key strip lives under the terminal area (see
              // _WorkbenchBody): with the SFTP panel in front on a phone
              // there is no terminal to reach, so nothing shows here.
              if (narrow && !keyboardOpen)
                _TouchNavBar(
                  model: m,
                  pane: touchPane,
                  navigate: navigate,
                  exit: _exitApp,
                ),
              // While typing on a phone the status line and the
              // navigation give their height back to the terminal.
              if (!(narrow && keyboardOpen))
                Container(
                  key: const ValueKey('workbench-status-bar'),
                  // Touch shell: as tall as its stacked lines need (see
                  // _touchStatus); desktop keeps the fixed single row.
                  height: touch ? null : 34,
                  constraints: const BoxConstraints(minHeight: 34),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surface,
                    border: Border(
                      top: BorderSide(color: Theme.of(context).dividerColor),
                    ),
                  ),
                  child: touch
                      ? _touchStatus(context)
                      : Row(
                          children: [
                            Icon(
                              Icons.science_outlined,
                              size: 13,
                              color: Theme.of(context).colorScheme.primary,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              m.isMock ? 'UI 原型 · 模拟数据' : 'HSPTerm',
                              style: const TextStyle(fontSize: 11),
                            ),
                            const SizedBox(width: 8),
                            SizedBox(
                              width: (MediaQuery.sizeOf(context).width * .16)
                                  .clamp(0.0, 220.0),
                              child: const QuietNoticeView(),
                            ),
                            const SizedBox(width: 8),
                            if (widget.statusBarBuilder != null)
                              Expanded(
                                flex: 5,
                                child: Align(
                                  alignment: Alignment.centerRight,
                                  child: widget.statusBarBuilder!(context),
                                ),
                              )
                            else ...[
                              const Spacer(),
                              if (m.focus != null)
                                Text(
                                  m.isMock
                                      ? 'RTT —  ·  PTY 模拟  ·  ${m.transfers.length} 个任务'
                                      : '${m.focus!.statusLabel} · ${m.sessions.length} 个终端 · ${m.totalTransferCount} 个任务',
                                  style: TextStyle(
                                    fontSize: 10,
                                    color: Theme.of(context).hintColor,
                                  ),
                                ),
                            ],
                            const SizedBox(width: 12),
                            Text(
                              m.light ? '浅色' : '深色',
                              style: TextStyle(
                                fontSize: 10,
                                color: Theme.of(context).hintColor,
                              ),
                            ),
                          ],
                        ),
                ),
            ],
          );
          // Edge-to-edge Android: keep the shell off the status,
          // cutout and navigation bars. Scaffold already consumed
          // the keyboard inset above this point.
          final home = CallbackShortcuts(
            bindings: {
              const SingleActivator(
                LogicalKeyboardKey.keyT,
                control: true,
                shift: true,
              ): () async {
                if (await leave()) m.newTab();
              },
            },
            child: Scaffold(body: touch ? SafeArea(child: column) : column),
          );
          return touch
              ? PopScope(
                  canPop: false,
                  onPopInvokedWithResult: (didPop, _) {
                    if (!didPop) unawaited(_systemBack(context));
                  },
                  child: home,
                )
              : home;
        },
      ),
    ),
  );
}

/// Narrow touch shell navigation: terminal / SFTP / 本地文件 / hosts /
/// settings / exit, one pane at a time instead of side-by-side panels. The
/// transfer queue has no entry of its own: it lives behind the file panels'
/// 传输队列 button.
class _TouchNavBar extends StatelessWidget {
  const _TouchNavBar({
    required this.model,
    required this.pane,
    required this.navigate,
    required this.exit,
  });
  final WorkbenchModel model;
  final Future<void> Function(bool sidebar, {bool queue, bool local}) pane;
  final Future<void> Function(WorkPage) navigate;
  final Future<void> Function() exit;

  @override
  Widget build(BuildContext context) {
    final m = model, scheme = Theme.of(context).colorScheme;
    final workspace = m.page == WorkPage.workspace && !m.startPage;
    // Nothing connected yet: 终端 and SFTP have nothing to show. They stay
    // greyed until a host is connected (a tap says so); 本地文件 works
    // without any connection.
    final connected = m.sessions.isNotEmpty;
    final items = <(String, IconData, String, bool, Future<void> Function())>[
      (
        'terminal',
        Icons.terminal_outlined,
        '终端',
        workspace && !m.sidebar,
        connected ? () => pane(false) : () async => _needsHost(context),
      ),
      (
        'sftp',
        Icons.folder_open_outlined,
        'SFTP',
        workspace && m.sidebar && !m.localFiles,
        connected ? () => pane(true) : () async => _needsHost(context),
      ),
      (
        'local',
        Icons.phone_android_outlined,
        '本地文件',
        workspace && m.sidebar && m.localFiles,
        () => pane(true, local: true),
      ),
      (
        'hosts',
        Icons.dns_outlined,
        '主机',
        m.page == WorkPage.hosts,
        () => navigate(WorkPage.hosts),
      ),
      (
        'settings',
        Icons.settings_outlined,
        '设置',
        m.page == WorkPage.settings,
        () => navigate(WorkPage.settings),
      ),
      ('exit', Icons.logout, '退出', false, exit),
    ];
    final disabled = scheme.onSurfaceVariant.withValues(alpha: .35);
    return Container(
      key: const ValueKey('touch-nav'),
      height: 50,
      decoration: BoxDecoration(
        color: scheme.surface,
        border: Border(top: BorderSide(color: Theme.of(context).dividerColor)),
      ),
      child: Row(
        children: [
          for (final (id, icon, label, active, action) in items)
            Expanded(
              child: Semantics(
                button: true,
                selected: active,
                enabled: !_locked(id, connected),
                child: InkWell(
                  key: ValueKey('touch-nav-$id'),
                  onTap: () => unawaited(action()),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        icon,
                        size: 18,
                        color: active
                            ? scheme.primary
                            : (_locked(id, connected)
                                  ? disabled
                                  : scheme.onSurfaceVariant),
                      ),
                      // A label never wraps: at a large interface scale
                      // the six cells of a phone get narrow, and 本地文件
                      // scales down to its cell instead of breaking into
                      // two lines (softWrap off keeps it one run).
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          label,
                          maxLines: 1,
                          softWrap: false,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 10,
                            color: active
                                ? scheme.primary
                                : (_locked(id, connected)
                                      ? disabled
                                      : scheme.onSurfaceVariant),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 终端 and SFTP stay greyed until a host is connected; every other
  /// entry (本地文件 above all) works without one.
  static bool _locked(String id, bool connected) =>
      !connected && (id == 'terminal' || id == 'sftp');

  static void _needsHost(BuildContext context) {
    showTouchNotice(context, '请先连接主机', duration: const Duration(seconds: 3));
  }
}

/// Fixed left rail of the touch shell in landscape (width ≥ 600dp before the
/// interface scale): SFTP / 传输队列 / 本地文件, and under them 退出 — the
/// explicit exit the narrow shell has in its bottom bar, with the same
/// confirm → ordered shutdown → finished activity. A tap shows that content
/// in the side panel beside the terminal; tapping the entry already in
/// front collapses the panel, leaving the terminal the whole width. Only
/// the entry whose panel is open is highlighted; with the panel collapsed
/// none is. The queue is a panel content of its own here, exactly like the
/// two file lists — not a page inside the SFTP panel. The rail stands beside
/// the quick-connect page as well (see [_WorkbenchBody.startPage]): there
/// only 本地文件 opens a panel, SFTP and the queue leave the page for the
/// workbench, and nothing is lit while the page is up alone.
class _TouchPanelRail extends StatelessWidget {
  const _TouchPanelRail({
    required this.model,
    required this.exit,
    this.onStartPage = false,
  });
  final WorkbenchModel model;

  /// 退出: the app's own exit flow (confirm, close the sessions, finish the
  /// Android activity) — the narrow shell's bottom-bar entry.
  final Future<void> Function() exit;

  /// The quick-connect page is in front of the terminal area.
  final bool onStartPage;

  static const width = 46.0;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey('touch-rail'),
      width: width,
      color: scheme.surface,
      // Landscape at a large interface scale leaves a short window (2.0× on
      // a phone: about 120 layout units); the three entries share what is
      // there, down to 36 each, and scroll only below that.
      child: LayoutBuilder(
        builder: (context, box) {
          final height = box.hasBoundedHeight
              ? ((box.maxHeight - 6) / 3).clamp(36.0, 50.0)
              : entryHeight;
          final column = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const SizedBox(height: 6),
              entry(
                context,
                'sftp',
                WorkbenchPanel.sftp,
                Icons.folder_open_outlined,
                'SFTP',
                height,
              ),
              entry(
                context,
                'queue',
                WorkbenchPanel.queue,
                Icons.swap_vert,
                '传输队列',
                height,
              ),
              entry(
                context,
                'local',
                WorkbenchPanel.local,
                Icons.phone_android_outlined,
                '本地文件',
                height,
              ),
              // 退出 under 本地文件: the narrow shell's bottom-bar entry,
              // the same flow. Never highlighted; it is no panel.
              Divider(height: 9, color: Theme.of(context).dividerColor),
              _exitEntry(context, height),
            ],
          );
          return 6 + 4 * height + 9 > box.maxHeight
              ? SingleChildScrollView(child: column)
              : column;
        },
      ),
    );
  }

  static const entryHeight = 50.0;

  Widget _exitEntry(BuildContext context, double height) {
    final scheme = Theme.of(context).colorScheme;
    final color = scheme.onSurfaceVariant;
    return Semantics(
      button: true,
      child: InkWell(
        key: const ValueKey('touch-rail-exit'),
        onTap: () => unawaited(exit()),
        child: SizedBox(
          width: width,
          height: height,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.logout, size: 20, color: color),
              Text(
                '退出',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 9, color: color),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget entry(
    BuildContext context,
    String id,
    WorkbenchPanel kind,
    IconData icon,
    String label,
    double height,
  ) {
    final m = model, scheme = Theme.of(context).colorScheme;
    final connected = m.sessions.isNotEmpty;
    // Beside the start page the only panel that can be in front is 本地文件
    // (SFTP and the queue need the workbench's session).
    final panel = !m.sidebar
        ? null
        : onStartPage
        ? (m.localFiles ? WorkbenchPanel.local : null)
        : m.touchPanel;
    final active = panel == kind;
    final locked = !connected && kind != WorkbenchPanel.local;
    final color = active
        ? scheme.primary
        : (locked
              ? scheme.onSurfaceVariant.withValues(alpha: .35)
              : scheme.onSurfaceVariant);
    return Semantics(
      button: true,
      selected: active,
      enabled: !locked,
      child: InkWell(
        key: ValueKey('touch-rail-$id'),
        onTap: locked
            ? () => showTouchNotice(
                context,
                '请先连接主机',
                duration: const Duration(seconds: 3),
              )
            : onStartPage && kind != WorkbenchPanel.local
            ? () => m.leaveStartPageForTouchPanel(kind)
            : () => m.toggleTouchPanel(kind),
        child: Container(
          width: width,
          height: height,
          color: active ? scheme.primary.withValues(alpha: .14) : null,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Badge(
                isLabelVisible: id == 'queue' && m.hasTransferErrors,
                backgroundColor: Desk.warning,
                child: Icon(icon, size: 20, color: color),
              ),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 9, color: color),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Fixed icon rail at the far left of the desktop workbench: SFTP /
/// 传输队列 / 本地文件 — the touch shell's landscape rail ([_TouchPanelRail])
/// in its look: the entries stacked from the top, an icon over a small
/// caption, the open panel's entry alone lit, the queue's badge on failed
/// transfers. 48 wide, and every entry carries a tooltip. A tap shows that
/// panel beside the rail at the remembered width; tapping the entry already
/// in front collapses the panel, leaving the terminal the whole width; any
/// other tap switches the content. The queue is a panel of its own here,
/// like the two file lists — not a page inside the SFTP panel. The rail
/// stands beside the quick-connect page as well (see
/// [_WorkbenchBody.startPage]): there only 本地文件 opens a panel, SFTP and
/// the queue make the page give way to the workbench, and without any
/// session those two wait greyed (the tooltip says why) — nothing is lit
/// while the page is up alone.
class _SidePanelRail extends StatelessWidget {
  const _SidePanelRail({required this.model, this.onStartPage = false});
  final WorkbenchModel model;

  /// The quick-connect page is in front of the terminal area.
  final bool onStartPage;

  static const width = 48.0;
  static const entryHeight = 50.0;

  @override
  Widget build(BuildContext context) => Container(
    key: const ValueKey('side-rail'),
    width: width,
    color: Theme.of(context).colorScheme.surface,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 6),
        entry(
          context,
          'sftp',
          WorkbenchPanel.sftp,
          Icons.folder_open_outlined,
          'SFTP',
        ),
        entry(context, 'queue', WorkbenchPanel.queue, Icons.swap_vert, '传输队列'),
        entry(
          context,
          'local',
          WorkbenchPanel.local,
          Icons.computer_outlined,
          '本地文件',
        ),
      ],
    ),
  );

  Widget entry(
    BuildContext context,
    String id,
    WorkbenchPanel kind,
    IconData icon,
    String label,
  ) {
    final m = model, scheme = Theme.of(context).colorScheme;
    // Beside the start page the only panel that can be in front is 本地文件
    // (SFTP and the queue need the workbench's session).
    final panel = !m.sidebar
        ? null
        : onStartPage
        ? (m.localFiles ? WorkbenchPanel.local : null)
        : m.touchPanel;
    final active = panel == kind;
    // Without a session there is no SFTP to list and nothing to queue; the
    // desktop has no touch notice, so the tooltip carries the reason.
    final locked = m.sessions.isEmpty && kind != WorkbenchPanel.local;
    final color = active
        ? scheme.primary
        : (locked
              ? scheme.onSurfaceVariant.withValues(alpha: .35)
              : scheme.onSurfaceVariant);
    final child = Tooltip(
      message: locked ? '$label · 请先连接主机' : label,
      child: Semantics(
        button: true,
        selected: active,
        enabled: !locked,
        child: InkWell(
          key: ValueKey('side-rail-$id'),
          onTap: locked
              ? null
              : onStartPage && kind != WorkbenchPanel.local
              ? () => m.leaveStartPageForTouchPanel(kind)
              : () => m.toggleTouchPanel(kind),
          child: Container(
            width: width,
            height: entryHeight,
            color: active ? scheme.primary.withValues(alpha: .14) : null,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Badge(
                  isLabelVisible: id == 'queue' && m.hasTransferErrors,
                  backgroundColor: Desk.warning,
                  child: Icon(icon, size: 20, color: color),
                ),
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 9, color: color),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    // The two file lists never show at once (one panel slot): a file goes
    // between them by dragging it onto the other list's rail entry — a
    // drop downloads into the 本地文件 panel's directory or uploads into the
    // current SFTP directory. A drag that stays inside the window is a
    // Flutter drag; the SFTP list's OLE hand-off to Explorer starts only
    // when the pointer leaves the window, so the two never meet.
    return switch (kind) {
      WorkbenchPanel.local => _dropTarget<RemoteDrag>(
        context,
        id,
        child,
        hint: '松手：下载到本地文件当前目录',
        willAccept: (drag) => m.sessions.any((s) => s.id == drag.sessionId),
        onDrop: (drag) => _dropDownload(context, drag),
      ),
      WorkbenchPanel.sftp => _dropTarget<LocalDrag>(
        context,
        id,
        child,
        hint: '松手：上传到当前 SFTP 目录',
        willAccept: (_) => true,
        onDrop: (drag) => _dropUpload(context, drag),
      ),
      _ => child,
    };
  }

  /// A rail entry as a drop target: lit while a drag of its kind hovers it
  /// (the tooltip then says what a drop does), the entry's own tap and
  /// layout untouched.
  Widget _dropTarget<T extends Object>(
    BuildContext context,
    String id,
    Widget child, {
    required String hint,
    required bool Function(T) willAccept,
    required void Function(T) onDrop,
  }) => DragTarget<T>(
    key: ValueKey('side-rail-$id-drop'),
    onWillAcceptWithDetails: (details) => willAccept(details.data),
    onAcceptWithDetails: (details) => onDrop(details.data),
    builder: (context, candidates, _) {
      final over = candidates.isNotEmpty;
      return ColoredBox(
        key: ValueKey('side-rail-$id-drop-highlight'),
        color: over
            ? Theme.of(context).colorScheme.primary.withValues(alpha: .30)
            : const Color(0x00000000),
        child: over ? Tooltip(message: hint, child: child) : child,
      );
    },
  );

  /// A drop on 本地文件: the SFTP rows download into the directory the panel
  /// shows (its default when it never opened this run) through the queue.
  /// A session gone since the drag started is refused with a notice.
  Future<void> _dropDownload(BuildContext context, RemoteDrag drag) async {
    final m = model;
    final session = m.sessions.where((s) => s.id == drag.sessionId).firstOrNull;
    if (session == null || !sftpSessionReady(session)) {
      notice(
        context,
        '没有已连接且已打开 SFTP 的会话；不会自动连接',
        level: AppNoticeLevel.warning,
      );
      return;
    }
    await reportTransferSubmission(
      context,
      () => downloadToLocalPanel(
        context,
        m,
        session,
        drag.files,
        generation: drag.generation,
      ),
      reason: '下载未入队',
    );
  }

  /// A drop on SFTP: the 本地文件 rows upload into the current directory of
  /// the focused session through the queue; without a connection the
  /// submission refuses and says so.
  Future<void> _dropUpload(BuildContext context, LocalDrag drag) =>
      reportTransferSubmission(
        context,
        () =>
            uploadLocalEntries(context, model, model.localStore, drag.entries),
        reason: '上传未全部入队',
      );
}

class _WorkbenchBody extends StatelessWidget {
  const _WorkbenchBody({
    required this.model,
    required this.exit,
    this.terminalBuilder,
    this.sidebarBuilder,
    this.localFilesBuilder,
    this.panelQueueBuilder,
    this.touchKeybarBuilder,
    this.touchQuickCommandsBuilder,
    this.keyboardOpen = false,
    this.onPanelWidthSettled,
    this.narrow = false,
    this.startPage,
    this.quickCommandsBuilder,
    this.quickCommandsAbove,
  });
  final WorkbenchModel model;
  final TerminalSurfaceBuilder? terminalBuilder;
  final WidgetBuilder? sidebarBuilder;
  final WidgetBuilder? localFilesBuilder;

  /// Touch shell landscape: the rail's 退出 — the app's own exit flow (the
  /// narrow shell's bottom bar has the same entry).
  final Future<void> Function() exit;

  /// The transfer queue as a panel of its own (the touch shell in
  /// landscape and the desktop rail's 传输队列 entry).
  final WidgetBuilder? panelQueueBuilder;

  /// Touch shell: the soft-keyboard key strip, built under the terminal
  /// area only — never under the side panel, and not at all when no
  /// terminal is on screen (the SFTP pane in front on a phone).
  final Widget Function(BuildContext context, bool keyboardOpen)?
  touchKeybarBuilder;

  /// Touch shell: the quick-command area between the terminal and the key
  /// strip (the desktop's segmented area, landscape only — see
  /// [PrototypeApp.touchQuickCommandsBuilder]).
  final Widget Function(BuildContext context, bool keyboardOpen)?
  touchQuickCommandsBuilder;
  final bool keyboardOpen;

  /// The side panel width after a drag settled (both shells).
  final ValueChanged<double>? onPanelWidthSettled;

  /// Touch shell below the breakpoint: the SFTP panel (or 本地文件) and the
  /// terminal are never side by side; whichever is open takes the full width.
  final bool narrow;

  /// The quick-connect page in front of the terminal area (the touch shell
  /// in landscape and the desktop) — the + strip's new tab with a session
  /// behind it, or no session at all. The rail stays beside it; only
  /// 本地文件 opens a panel there (SFTP and the queue belong to the
  /// workbench, see [_SidePanelRail]), and no key strip shows: there is no
  /// terminal.
  final WidgetBuilder? startPage;

  /// Desktop: the quick-command area under the terminal (above it while
  /// [quickCommandsAbove] is true). Null leaves the terminal alone.
  final WidgetBuilder? quickCommandsBuilder;
  final ValueListenable<bool>? quickCommandsAbove;
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, b) {
      final m = model;
      Widget sftp() => sidebarBuilder?.call(context) ?? SftpSidebar(model: m);
      Widget local() =>
          localFilesBuilder?.call(context) ?? LocalFilesSidebar(model: m);
      Widget files() => m.localFiles ? local() : sftp();
      Widget queue() =>
          panelQueueBuilder?.call(context) ?? TransferQueue(model: m);
      // One element per panel for the workbench's whole life: a rail tap
      // only changes which slot is on stage, so a list keeps its scroll
      // offset, selection and filter across SFTP ↔ 本地文件 ↔ 传输队列 and
      // across a collapse/reopen of the panel. Offstage slots keep their
      // state without layout, paint or hit tests, and give up focus so a
      // hidden list never takes Delete / F2 meant for the one in front.
      // Nothing is persisted: a restart starts every list at the top.
      Widget slot(WorkbenchPanel kind, Widget panel, bool open, double width) {
        final offstage = !open || m.touchPanel != kind;
        return Offstage(
          key: ValueKey('panel-slot-${kind.name}'),
          offstage: offstage,
          child: ExcludeFocus(
            excluding: offstage,
            child: SizedBox(width: width, child: panel),
          ),
        );
      }

      // Desktop: the terminal column with the quick-command area on the
      // side its preference names. The area listens to its own controller;
      // this wrapper only re-orders the two when the side changes.
      Widget desktopTerminal() {
        final quick = quickCommandsBuilder;
        if (quick == null) {
          return TerminalWorkspace(model: m, terminalBuilder: terminalBuilder);
        }
        return ValueListenableBuilder<bool>(
          valueListenable: quickCommandsAbove!,
          builder: (context, above, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (above) quick(context),
              Expanded(
                child: TerminalWorkspace(
                  model: m,
                  terminalBuilder: terminalBuilder,
                ),
              ),
              if (!above) quick(context),
            ],
          ),
        );
      }

      // The terminal column: the terminal takes everything that is left,
      // the key strip sits directly under it (right above the IME while
      // typing, since the shell already yielded the keyboard inset); in
      // landscape the quick-command area stands between the two.
      Widget terminal() => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: TerminalWorkspace(
              model: m,
              terminalBuilder: terminalBuilder,
            ),
          ),
          if (touchShell)
            touchQuickCommandsBuilder?.call(context, keyboardOpen) ??
                const SizedBox.shrink(),
          if (touchShell)
            touchKeybarBuilder?.call(context, keyboardOpen) ??
                const SizedBox.shrink(),
        ],
      );
      if (narrow) {
        return m.sidebar ? files() : terminal();
      }
      if (touchShell) {
        // Landscape: the fixed rail, the open panel at its remembered width,
        // and the terminal (or the quick-connect page) in the remaining width.
        final available = b.maxWidth - _TouchPanelRail.width;
        final upper = (available - 245).clamp(276.0, 660.0);
        final width = m.sidebarWidth.clamp(276.0, upper).toDouble();
        // Beside the start page only 本地文件 has content of its own: the
        // panel that was open for the terminal does not open over the page.
        final open = m.sidebar && (startPage == null || m.localFiles);
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _TouchPanelRail(
              model: m,
              exit: exit,
              onStartPage: startPage != null,
            ),
            if (startPage != null)
              slot(WorkbenchPanel.local, local(), open, width)
            else ...[
              slot(WorkbenchPanel.sftp, sftp(), open, width),
              slot(WorkbenchPanel.local, local(), open, width),
              slot(WorkbenchPanel.queue, queue(), open, width),
            ],
            if (open) ...[
              ResizeGrip(
                key: const ValueKey('sidebar-grip'),
                horizontal: true,
                onDelta: (d) {
                  // Accumulate against the live value: a build-time base
                  // loses pan deltas that arrive between rebuilds.
                  final content = m.sftpContentBound;
                  final cap = content <= 0
                      ? upper
                      : content.clamp(276.0, upper);
                  m.sidebarWidth = (m.sidebarWidth + d).clamp(276.0, cap);
                  m.changed();
                },
                onEnd: () => onPanelWidthSettled?.call(m.sidebarWidth),
              ),
            ],
            Expanded(child: startPage?.call(context) ?? terminal()),
          ],
        );
      }
      // Desktop: the fixed icon rail, the open panel at its remembered
      // width (the queue as a panel of its own, exactly like the two file
      // lists), and the terminal — or the quick-connect page — in the
      // remaining width. The terminal keeps at least 245 of the room beside
      // the rail.
      final room = b.maxWidth - _SidePanelRail.width;
      final upper = (room - 245).clamp(276.0, 660.0);
      final width = m.filesMaximized
          ? room
          : m.sidebarWidth.clamp(276.0, upper).toDouble();
      // Beside the start page only 本地文件 has content of its own: the
      // panel that was open for the terminal does not open over the page.
      final open = m.sidebar && (startPage == null || m.localFiles);
      return Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SidePanelRail(model: m, onStartPage: startPage != null),
          if (startPage != null)
            slot(WorkbenchPanel.local, local(), open, width)
          else ...[
            slot(WorkbenchPanel.sftp, sftp(), open, width),
            slot(WorkbenchPanel.local, local(), open, width),
            slot(WorkbenchPanel.queue, queue(), open, width),
          ],
          if (open && !m.filesMaximized)
            ResizeGrip(
              key: const ValueKey('sidebar-grip'),
              horizontal: true,
              onDelta: (d) {
                // Accumulate against the live value: a build-time base
                // loses pan deltas that arrive between rebuilds (visible
                // as the grip lagging behind the pointer at high input
                // rates / display scaling).
                // Upper bound: never stretch far past the file panel's
                // real column content into dead space. The window bound
                // still applies, and the minimum wins when the content
                // is narrower than it.
                final bound = m.sftpContentBound;
                final cap = bound <= 0 ? upper : bound.clamp(276.0, upper);
                m.sidebarWidth = (m.sidebarWidth + d).clamp(276, cap);
                m.changed();
              },
              // The settled width is what the device-local memory keeps.
              onEnd: () => onPanelWidthSettled?.call(m.sidebarWidth),
            ),
          if (!m.filesMaximized || !open)
            Expanded(child: startPage?.call(context) ?? desktopTerminal()),
        ],
      );
    },
  );
}

class StartPage extends StatefulWidget {
  const StartPage({
    super.key,
    required this.model,
    required this.manage,
    required this.create,
  });
  final WorkbenchModel model;
  final VoidCallback manage, create;
  @override
  State<StartPage> createState() => _StartPageState();
}

class _StartPageState extends State<StartPage> {
  String? selected;
  final focus = FocusNode();
  @override
  void dispose() {
    focus.dispose();
    super.dispose();
  }

  /// Most recent connection, preselected until the user picks something else
  /// so one click on 连接 reopens it. The device-local recent list loads with
  /// the catalog; the dropdown follows it until then (initialValue updates
  /// across rebuilds when the user has not chosen a host yet).
  String? get _recentDefault {
    final hosts = widget.model.hosts;
    for (final id in widget.model.recent) {
      for (final h in hosts) {
        if (h.id == id) return h.id;
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: focus,
    onKeyEvent: (_, e) {
      final pick = selected ?? _recentDefault;
      if (e is KeyDownEvent &&
          e.logicalKey == LogicalKeyboardKey.enter &&
          pick != null) {
        widget.model.openHost(
          widget.model.hosts.firstWhere((h) => h.id == pick),
        );
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    },
    child: LayoutBuilder(
      builder: (context, b) => Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 30, vertical: 28),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(children: [DeskBadge('SSH / SFTP')]),
                const SizedBox(height: 18),
                // One line at any interface scale: a 2.0× phone is ~205
                // layout units wide and the six-character title would wrap
                // with a lone 接 on the second line — it scales down to the
                // column instead of breaking (like the nav labels).
                const FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '开始新的连接',
                    maxLines: 1,
                    style: TextStyle(
                      fontSize: 29,
                      fontWeight: FontWeight.w600,
                      letterSpacing: -.5,
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  '选择已保存的主机，打开独立 SSH 终端标签。',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).hintColor,
                  ),
                ),
                const SizedBox(height: 25),
                Builder(
                  builder: (context) {
                    final pick = selected ?? _recentDefault;
                    return Row(
                      children: [
                        Expanded(
                          child: DropdownButtonFormField<String>(
                            initialValue: pick,
                            isExpanded: true,
                            decoration: InputDecoration(
                              labelText: widget.model.isMock
                                  ? '选择模拟主机'
                                  : '选择已保存主机',
                              prefixIcon: Icon(Icons.dns_outlined, size: 17),
                            ),
                            items: [
                              for (final h in widget.model.hosts)
                                DropdownMenuItem(
                                  value: h.id,
                                  child: Text(
                                    h.name,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                            ],
                            onChanged: (v) => setState(() => selected = v),
                          ),
                        ),
                        const SizedBox(width: 10),
                        FilledButton.icon(
                          key: const ValueKey('quick-connect'),
                          onPressed: pick == null
                              ? null
                              : () => widget.model.openHost(
                                  widget.model.hosts.firstWhere(
                                    (h) => h.id == pick,
                                  ),
                                ),
                          icon: const Icon(Icons.arrow_forward, size: 16),
                          label: const Text('连接'),
                        ),
                      ],
                    );
                  },
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 5,
                  children: [
                    TextButton.icon(
                      onPressed: widget.create,
                      icon: const Icon(Icons.add, size: 15),
                      label: const Text('新建主机'),
                    ),
                    TextButton.icon(
                      onPressed: widget.manage,
                      icon: const Icon(Icons.dns_outlined, size: 15),
                      label: const Text('主机管理'),
                    ),
                    if (widget.model.isMock)
                      TextButton.icon(
                        key: const ValueKey('open-demo'),
                        onPressed: widget.model.demo,
                        icon: const Icon(
                          Icons.dashboard_customize_outlined,
                          size: 15,
                        ),
                        label: const Text('打开示例工作台'),
                      ),
                  ],
                ),
                const SizedBox(height: 26),
                LayoutBuilder(
                  builder: (context, inner) {
                    final pick = selected ?? _recentDefault;
                    Widget group(String title, List<DemoHost> hosts) => Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: Text(
                            title,
                            style: TextStyle(
                              fontSize: 11,
                              color: Theme.of(context).hintColor,
                            ),
                          ),
                        ),
                        ...hosts.map(
                          (h) => Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: SelectionTarget(
                              key: ValueKey('home-$title-${h.id}'),
                              onTapDown: (_) {
                                setState(() => selected = h.id);
                                focus.requestFocus();
                              },
                              onDoubleTap: () => widget.model.openHost(h),
                              borderRadius: BorderRadius.circular(6),
                              child: Container(
                                padding: const EdgeInsets.all(12),
                                decoration: BoxDecoration(
                                  color: Theme.of(context).colorScheme.surface,
                                  border: Border.all(
                                    color: pick == h.id
                                        ? Theme.of(context).colorScheme.primary
                                        : Theme.of(context).dividerColor,
                                  ),
                                  borderRadius: BorderRadius.circular(6),
                                ),
                                child: Row(
                                  children: [
                                    Container(
                                      width: 31,
                                      height: 31,
                                      decoration: BoxDecoration(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .primary
                                            .withValues(alpha: .08),
                                        borderRadius: BorderRadius.circular(5),
                                      ),
                                      child: Icon(
                                        Icons.terminal,
                                        size: 17,
                                        color: Theme.of(context)
                                            .colorScheme
                                            .primary,
                                      ),
                                    ),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            h.name,
                                            style: const TextStyle(
                                              fontSize: 12,
                                            ),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          const SizedBox(height: 3),
                                          Text(
                                            '${h.user}@${h.address}',
                                            style: TextStyle(
                                              fontFamily: Desk.mono,
                                              fontSize: 10,
                                              color: Theme.of(context)
                                                  .hintColor,
                                            ),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ],
                                      ),
                                    ),
                                    Icon(
                                      h.favorite
                                          ? Icons.star_outline
                                          : Icons.history,
                                      size: 14,
                                      color: Theme.of(context).hintColor,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                    final favorites = group(
                          '收藏主机',
                          widget.model.hosts
                              .where((h) => h.favorite)
                              .take(3)
                              .toList(),
                        ),
                        // Order follows the most-recent-first list, not the
                        // catalog ordering; unknown IDs stay hidden.
                        recent = group(
                          widget.model.isMock ? '最近使用 · 模拟' : '最近使用',
                          widget.model.recent
                              .map(
                                (id) => widget.model.hosts
                                    .where((h) => h.id == id)
                                    .firstOrNull,
                              )
                              .whereType<DemoHost>()
                              .take(3)
                              .toList(),
                        );
                    return inner.maxWidth >= 700
                        ? Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Expanded(child: favorites),
                              const SizedBox(width: 18),
                              Expanded(child: recent),
                            ],
                          )
                        : Column(
                            children: [
                              favorites,
                              const SizedBox(height: 10),
                              recent,
                            ],
                          );
                  },
                ),
                const SizedBox(height: 15),
                Text(
                  widget.model.isMock
                      ? '双击主机卡片或选择后按 Enter 连接 · 本原型不会进行网络请求'
                      : '选择已保存的主机后连接 · 每个标签拥有独立 SSH 会话',
                  style: TextStyle(
                    fontSize: 10,
                    color: Theme.of(context).hintColor,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}
