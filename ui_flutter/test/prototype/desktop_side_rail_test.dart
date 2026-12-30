import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/local_files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/queue.dart';
import 'package:hspterm/prototype/tabs.dart';
import 'package:hspterm/prototype/workspace.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/src/rust/shortcut_settings.dart';
import 'package:hspterm/workbench/app.dart';
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/queue.dart';
import 'package:hspterm/workbench/store.dart';
import 'package:hspterm/workbench/ui_layout_prefs.dart';

import '../support/fake_backend.dart';
import '../support/quick_commands_fakes.dart';
import '../support/terminal_cleanup.dart';

/// The demo workspace without its transfer tiles (they overflow their fixed
/// height in the test font — a pre-existing prototype issue unrelated to the
/// rail); the layout tests need the sessions and the files.
WorkbenchModel _demo() {
  final m = WorkbenchModel()..demo();
  m.transfers.clear();
  return m;
}

Finder _rail(String id) => find.byKey(ValueKey('side-rail-$id'));

bool _selected(WidgetTester tester, String id) => tester
    .widget<Semantics>(
      find.ancestor(of: _rail(id), matching: find.byType(Semantics)).first,
    )
    .properties
    .selected!;

double _terminalLeft(WidgetTester tester) =>
    tester.getRect(find.byKey(const ValueKey('fake-terminal'))).left;

Future<void> _mount(
  WidgetTester tester,
  WorkbenchModel model, {
  Size size = const Size(1200, 800),
  ValueChanged<double>? onPanelWidthSettled,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    PrototypeApp(
      model: model,
      terminalBuilder: (_, _) =>
          const SizedBox.expand(key: ValueKey('fake-terminal')),
      onPanelWidthSettled: onPanelWidthSettled,
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'desktop: fixed icon rail — SFTP, 传输队列, 本地文件 in that order at the '
    "window's left edge, top-aligned, 48 wide, each with a tooltip; the old "
    'collapsed strip is gone',
    (tester) async {
      final m = _demo();
      await _mount(tester, m);
      final rail = find.byKey(const ValueKey('side-rail'));
      expect(rail, findsOneWidget);
      final box = tester.getRect(rail);
      expect(box.left, 0);
      expect(box.width, 48);
      expect(find.byKey(const ValueKey('touch-rail')), findsNothing);
      final sftp = tester.getRect(_rail('sftp')),
          queue = tester.getRect(_rail('queue')),
          local = tester.getRect(_rail('local'));
      // Stacked from the top: SFTP, then 传输队列, then 本地文件; no 终端.
      expect(sftp.top, box.top + 6, reason: 'top-aligned');
      expect(sftp.bottom, lessThanOrEqualTo(queue.top));
      expect(queue.bottom, lessThanOrEqualTo(local.top));
      for (final rect in [sftp, queue, local]) {
        expect(rect.left, 0);
        expect(rect.width, 48);
      }
      expect(find.byKey(const ValueKey('side-rail-terminal')), findsNothing);
      expect(find.byTooltip('SFTP'), findsOneWidget);
      expect(find.byTooltip('传输队列'), findsOneWidget);
      expect(find.byTooltip('本地文件'), findsOneWidget);
      // The collapsed strip's two buttons and its error icon are gone.
      expect(find.byKey(const ValueKey('expand-sftp')), findsNothing);
      expect(find.byTooltip('展开 SFTP'), findsNothing);
      expect(find.byTooltip('打开传输队列'), findsNothing);
      // Default state: the SFTP panel open beside the rail at the remembered
      // width, the terminal in the remaining room, SFTP alone lit.
      final panel = tester.getRect(find.byType(SftpSidebar));
      expect(panel.left, 48);
      expect(panel.width, 380);
      final terminal = tester.getRect(
        find.byKey(const ValueKey('fake-terminal')),
      );
      expect(terminal.left, 48 + 380 + 7 + 4 + 1);
      expect(terminal.right, lessThanOrEqualTo(1200));
      expect(_selected(tester, 'sftp'), isTrue);
      expect(_selected(tester, 'queue'), isFalse);
      expect(_selected(tester, 'local'), isFalse);
      // The rest of the terminal layout is as it was.
      expect(
        find.byKey(const ValueKey('workbench-status-bar')),
        findsOneWidget,
      );
      expect(find.byType(TerminalTabStrip), findsOneWidget);
      expect(find.byKey(const ValueKey('sidebar-grip')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'desktop: a tap switches the panel (the queue as a panel of its own, '
    '本地文件 in the same place), the open entry alone is lit, a second tap '
    'collapses — and the old buttons and the command palette do the same',
    (tester) async {
      final m = _demo();
      await _mount(tester, m);
      final open = _terminalLeft(tester);
      expect(open, greaterThan(48 + 380));
      // 传输队列: the queue itself over the panel's whole height — never
      // the strip inside the SFTP panel.
      await tester.tap(_rail('queue'));
      await tester.pumpAndSettle();
      expect(m.sidebar, isTrue);
      expect(m.queueMaximized, isTrue);
      expect(_selected(tester, 'queue'), isTrue);
      expect(_selected(tester, 'sftp'), isFalse);
      expect(find.byType(SftpSidebar), findsNothing);
      expect(find.byType(FilesPanel), findsNothing);
      expect(find.byType(TransferQueue), findsOneWidget);
      expect(find.byKey(const ValueKey('queue-grip')), findsNothing);
      expect(_terminalLeft(tester), open, reason: 'the panel kept its width');
      // 本地文件 takes the panel's place the same way (its own queue strip
      // under the list, as before).
      await tester.tap(_rail('local'));
      await tester.pumpAndSettle();
      expect(m.localFiles, isTrue);
      expect(m.queueMaximized, isFalse);
      expect(_selected(tester, 'local'), isTrue);
      expect(_selected(tester, 'queue'), isFalse);
      expect(find.byType(LocalFilesSidebar), findsOneWidget);
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      expect(_terminalLeft(tester), open);
      // A second tap on the entry in front collapses the panel: no entry is
      // lit, no grip, and the terminal takes everything right of the rail.
      await tester.tap(_rail('local'));
      await tester.pumpAndSettle();
      expect(m.sidebar, isFalse);
      for (final id in ['sftp', 'queue', 'local']) {
        expect(_selected(tester, id), isFalse, reason: id);
      }
      expect(find.byKey(const ValueKey('sidebar-grip')), findsNothing);
      expect(find.byType(LocalFilesSidebar), findsNothing);
      expect(find.byKey(const ValueKey('side-rail')), findsOneWidget);
      // Right of the rail (plus the terminal area's own 4dp padding and
      // 1dp pane border).
      expect(_terminalLeft(tester), 48 + 4 + 1);
      // SFTP opens again on its entry, and the panel header's collapse
      // button is the same as a second tap on that entry.
      await tester.tap(_rail('sftp'));
      await tester.pumpAndSettle();
      expect(find.byType(SftpSidebar), findsOneWidget);
      expect(_selected(tester, 'sftp'), isTrue);
      await tester.tap(find.byKey(const ValueKey('collapse-sftp')));
      await tester.pumpAndSettle();
      expect(m.sidebar, isFalse);
      expect(_selected(tester, 'sftp'), isFalse);
      expect(find.byKey(const ValueKey('side-rail')), findsOneWidget);
      // The embedded queue strip's maximize button switches to the queue
      // panel like the rail's entry; the queue's own restore button returns
      // to the files.
      await tester.tap(_rail('sftp'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('maximize-queue')));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isTrue);
      expect(find.byType(SftpSidebar), findsNothing);
      expect(_selected(tester, 'queue'), isTrue);
      await tester.tap(find.byKey(const ValueKey('maximize-queue')));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isFalse);
      expect(find.byType(SftpSidebar), findsOneWidget);
      expect(_selected(tester, 'sftp'), isTrue);
      // The command palette's entries behave like the rail's.
      Future<void> palette(String query, String label) async {
        await tester.tap(find.byKey(const ValueKey('app-menu')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('应用命令面板'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('app-command-query')),
          query,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }

      await palette('传输队列面板', '打开或切换到传输队列面板');
      expect(find.byType(SftpSidebar), findsNothing);
      expect(_selected(tester, 'queue'), isTrue);
      await palette('SFTP 面板', '打开或收起 SFTP 面板');
      expect(_selected(tester, 'sftp'), isTrue);
      expect(m.sidebar, isTrue);
      await palette('SFTP 面板', '打开或收起 SFTP 面板');
      expect(m.sidebar, isFalse);
      expect(find.byKey(const ValueKey('side-rail')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets('desktop: the panel boundary drags and the settled width is the '
      "device-local memory's; switching panels keeps it", (tester) async {
    final m = _demo();
    final settled = <double>[];
    await _mount(tester, m, onPanelWidthSettled: settled.add);
    final grip = find.byKey(const ValueKey('sidebar-grip'));
    expect(grip, findsOneWidget);
    expect(tester.getRect(find.byType(SftpSidebar)).width, 380);
    await tester.drag(grip, const Offset(45, 0));
    await tester.pumpAndSettle();
    final width = m.sidebarWidth;
    expect(width, greaterThan(380));
    expect(settled.last, width);
    expect(tester.getRect(find.byType(SftpSidebar)).width, width);
    // The queue panel and 本地文件 show at the same width.
    await tester.tap(_rail('queue'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(TransferQueue)).width, width);
    await tester.drag(grip, const Offset(20, 0));
    await tester.pumpAndSettle();
    expect(m.sidebarWidth, greaterThan(width));
    expect(settled.last, m.sidebarWidth);
    await tester.tap(_rail('local'));
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.byType(LocalFilesSidebar)).width,
      m.sidebarWidth,
    );
    // Collapsed and reopened: the width is kept, and the terminal keeps at
    // least 245 of the room beside the rail.
    await tester.tap(_rail('local'));
    await tester.pumpAndSettle();
    await tester.tap(_rail('sftp'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byType(SftpSidebar)).width, m.sidebarWidth);
    final terminal = tester.getRect(
      find.byKey(const ValueKey('fake-terminal')),
    );
    expect(terminal.width, greaterThanOrEqualTo(245));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    m.dispose();
  });

  testWidgets(
    'desktop: a narrow window keeps the rail, clamps the panel to its '
    'minimum, and can still collapse it',
    (tester) async {
      final m = _demo();
      await _mount(tester, m, size: const Size(560, 480));
      expect(find.byKey(const ValueKey('side-rail')), findsOneWidget);
      expect(tester.getRect(_rail('sftp')).left, 0);
      // 560 - 48 (rail) - 245 (the terminal's least) is below the panel's
      // minimum: the panel takes 276 and the terminal the rest of the room.
      expect(tester.getRect(find.byType(SftpSidebar)).width, 276);
      expect(_terminalLeft(tester), 48 + 276 + 7 + 4 + 1);
      await tester.tap(_rail('sftp'));
      await tester.pumpAndSettle();
      expect(m.sidebar, isFalse);
      expect(find.byKey(const ValueKey('side-rail')), findsOneWidget);
      expect(find.byKey(const ValueKey('sidebar-grip')), findsNothing);
      expect(find.byType(SftpSidebar), findsNothing);
      expect(_terminalLeft(tester), 48 + 4 + 1);
      // The other panels open at the same minimum and collapse the same way.
      await tester.tap(_rail('queue'));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(TransferQueue)).width, 276);
      await tester.tap(_rail('queue'));
      await tester.pumpAndSettle();
      expect(m.sidebar, isFalse);
      await tester.tap(_rail('local'));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(LocalFilesSidebar)).width, 276);
      await tester.tap(_rail('local'));
      await tester.pumpAndSettle();
      expect(m.sidebar, isFalse);
      expect(_terminalLeft(tester), 48 + 4 + 1);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'desktop: beside the quick-connect page the rail stays; 本地文件 opens '
    'beside it, SFTP and the queue make a session-backed page give way, and '
    'without any session those two wait greyed',
    (tester) async {
      final m = _demo();
      await _mount(tester, m);
      // The + strip's new tab: the page fills the terminal area, the rail
      // stays, and the panel that was open does not open over the page.
      await tester.tap(find.byKey(const ValueKey('new-terminal')));
      await tester.pumpAndSettle();
      expect(m.startPage, isTrue);
      expect(find.text('开始新的连接'), findsOneWidget);
      expect(find.byKey(const ValueKey('side-rail')), findsOneWidget);
      expect(find.byType(SftpSidebar), findsNothing);
      expect(_selected(tester, 'sftp'), isFalse);
      // 本地文件 opens its panel beside the page.
      await tester.tap(_rail('local'));
      await tester.pumpAndSettle();
      expect(m.startPage, isTrue);
      expect(find.byType(LocalFilesSidebar), findsOneWidget);
      expect(find.text('开始新的连接'), findsOneWidget);
      expect(_selected(tester, 'local'), isTrue);
      expect(
        tester.getRect(find.text('开始新的连接').first).left,
        greaterThan(48 + 276),
      );
      // SFTP makes the page give way to the workbench and opens there.
      await tester.tap(_rail('sftp'));
      await tester.pumpAndSettle();
      expect(m.startPage, isFalse);
      expect(find.text('开始新的连接'), findsNothing);
      expect(find.byType(SftpSidebar), findsOneWidget);
      expect(_selected(tester, 'sftp'), isTrue);
      // No session at all: the page, the rail, SFTP and the queue greyed with
      // the reason in their tooltips; 本地文件 still works.
      while (m.tabs.isNotEmpty) {
        m.closeTab(m.tabs.first.id);
      }
      await tester.pumpAndSettle();
      expect(m.sessions, isEmpty);
      expect(find.text('开始新的连接'), findsOneWidget);
      expect(find.byKey(const ValueKey('side-rail')), findsOneWidget);
      expect(find.byTooltip('SFTP · 请先连接主机'), findsOneWidget);
      expect(find.byTooltip('传输队列 · 请先连接主机'), findsOneWidget);
      final sftp = tester.widget<InkWell>(_rail('sftp'));
      expect(sftp.onTap, isNull);
      // A tap on a greyed entry changes nothing: the page stays, no panel.
      final before = (m.sidebar, m.queueMaximized, m.localFiles, m.startPage);
      await tester.tap(_rail('queue'), warnIfMissed: false);
      await tester.pumpAndSettle();
      expect((m.sidebar, m.queueMaximized, m.localFiles, m.startPage), before);
      expect(find.text('开始新的连接'), findsOneWidget);
      expect(find.byType(TransferQueue), findsNothing);
      await tester.tap(_rail('local'));
      await tester.pumpAndSettle();
      expect(m.sidebar, isTrue);
      expect(m.localFiles, isTrue);
      expect(find.byType(LocalFilesSidebar), findsOneWidget);
      expect(_selected(tester, 'local'), isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'desktop: the open panel and the collapsed state are this device\'s own '
    'memory and come back on the next start, with the width',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1400, 900);
      addTearDown(tester.view.reset);
      final gateway = _MemoryGateway(
        const UiLayoutPrefs(
          sidePanelWidth: 412,
          sidePanelOpen: false,
          sidePanel: WorkbenchPanel.queue,
        ),
      );
      // A live terminal keeps scheduling frames (cursor blink); bounded
      // pumps instead of pumpAndSettle, which would never settle.
      Future<void> settle() async {
        for (var n = 0; n < 6; n++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      Future<LiveWorkbenchModel> boot() async {
        final model = _RailModel(FakeBackend());
        // The catalog load runs real async work (store, typography); under
        // the widget clock it needs runAsync to complete.
        await tester.runAsync(() async {
          await model.load();
          model.openHost(model.hosts.single);
          await Future<void>.delayed(Duration.zero);
        });
        await tester.pumpWidget(
          WorkbenchApp(
            model: model,
            uiLayoutGateway: gateway,
            quickCommandsGateway: MemoryQuickCommandsGateway(),
            quickCommandsStore: FakeQuickCommandsStore(),
          ),
        );
        await settle();
        return model;
      }

      Future<void> quit(LiveWorkbenchModel model) async {
        await tester.pumpWidget(const SizedBox());
        await drainAsync(tester, model.shutdown());
        // Shutting the controller down reads as a drop to the model, which
        // arms its (here inert) delayed reconnect check; let it expire.
        await tester.pump(const Duration(seconds: 4));
        model.dispose();
      }

      // First start: remembered collapsed, 412 wide.
      final first = await boot();
      try {
        expect(first.sidebar, isFalse);
        expect(first.sidebarWidth, 412);
        expect(find.byKey(const ValueKey('side-rail')), findsOneWidget);
        expect(find.byKey(const ValueKey('sidebar-grip')), findsNothing);
        expect(find.byType(SftpSidebar), findsNothing);
        // Nothing is written back until the user changes something.
        expect(gateway.saves, isEmpty);
        // The rail's 传输队列 opens the queue panel: remembered at once,
        // together with the panel in front.
        await tester.tap(_rail('queue'));
        await settle();
        expect(first.sidebar, isTrue);
        expect(first.queueMaximized, isTrue);
        expect(find.byType(LiveTransferQueue), findsOneWidget);
        expect(find.byType(SftpSidebar), findsNothing);
        expect(gateway.stored.sidePanelOpen, isTrue);
        expect(gateway.stored.sidePanel, WorkbenchPanel.queue);
        expect(gateway.stored.sidePanelWidth, 412);
        // Collapsed again: the state is remembered, the width untouched.
        await tester.tap(_rail('queue'));
        await settle();
        expect(first.sidebar, isFalse);
        expect(gateway.stored.sidePanelOpen, isFalse);
        // A panel header's collapse button is remembered the same way.
        await tester.tap(_rail('sftp'));
        await settle();
        expect(first.sidebar, isTrue);
        expect(gateway.stored.sidePanel, WorkbenchPanel.sftp);
        expect(gateway.stored.sidePanelOpen, isTrue);
      } finally {
        await quit(first);
      }
      // Next start: the SFTP panel open again, as it was left.
      final second = await boot();
      try {
        expect(second.sidebar, isTrue);
        expect(second.localFiles, isFalse);
        expect(second.sidebarWidth, 412);
        expect(find.byType(SftpSidebar), findsOneWidget);
        expect(find.byKey(const ValueKey('sidebar-grip')), findsOneWidget);
        expect(tester.getRect(find.byType(SftpSidebar)).width, 412);
        expect(_selected(tester, 'sftp'), isTrue);
        // Leaving it open writes nothing new.
        final writes = gateway.saves.length;
        await settle();
        expect(gateway.saves.length, writes);
        // Collapsed for the next start.
        await tester.tap(_rail('sftp'));
        await settle();
        expect(second.sidebar, isFalse);
        expect(gateway.stored.sidePanelOpen, isFalse);
      } finally {
        await quit(second);
      }
      // Third start: collapsed, as left.
      final third = await boot();
      try {
        expect(third.sidebar, isFalse);
        expect(find.byKey(const ValueKey('side-rail')), findsOneWidget);
        expect(find.byKey(const ValueKey('sidebar-grip')), findsNothing);
        expect(find.byType(SftpSidebar), findsNothing);
        // The terminal area starts right after the rail.
        expect(tester.getRect(find.byType(TerminalWorkspace)).left, 48);
      } finally {
        await quit(third);
      }
    },
  );
}

/// In-memory stand-in for the device-local layout store.
class _MemoryGateway implements UiLayoutPreferenceGateway {
  _MemoryGateway(this.stored);
  UiLayoutPrefs stored;
  final saves = <UiLayoutPrefs>[];

  @override
  Future<UiLayoutPrefs> load() async => stored;

  @override
  Future<UiLayoutPrefs> save(UiLayoutPrefs value) async {
    saves.add(value);
    return stored = value;
  }
}

class _Catalog extends Fake implements HostStore {
  @override
  Future<List<rust.HostConfig>> hosts() async => [
    rust.HostConfig(
      id: 'host-00000000000000000000000000000001',
      name: 'Side rail fixture',
      address: '127.0.0.1',
      port: 22,
      username: 'fixture',
      privateKey: true,
      groupId: 'group-default',
      favorite: false,
      note: '',
      credentialSet: true,
      timeoutSeconds: 30,
      keepaliveSeconds: 30,
      keepaliveFailures: 3,
      openSftp: false,
    ),
  ];

  @override
  Future<List<rust.HostGroupConfig>> groups() async => [
    rust.HostGroupConfig(id: 'group-default', name: '未分组'),
  ];

  @override
  Future<List<rust.HostConfig>> drafts() async => [];
}

/// Router-only fixture: no preview cache, no native library, a fake core,
/// an empty transfer list.
class _RailModel extends LiveWorkbenchModel {
  _RailModel(FakeBackend backend)
    : super(
        store: _Catalog(),
        backendFactory: () => backend,
        transferLister: () async => [],
        paletteLoader: () async => const PaletteShortcutView(
          vaultScope: 'fake-scope',
          revision: 'fake-revision',
          enabled: false,
          key: 'KeyP',
          modifiers: 5,
          applicationInTerminal: false,
        ),
      );

  @override
  Future<void> initializePreviewCache() async {}
}
