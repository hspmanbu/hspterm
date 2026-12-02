import 'package:hspterm/src/rust/shortcut_settings.dart';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/prototype/design.dart';
import 'package:hspterm/prototype/tabs.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/src/rust/forwardings.dart';
import 'package:hspterm/src/rust/forwardings/runtime.dart';
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/store.dart';

import 'support/fake_backend.dart';

class _Catalog extends Fake implements HostStore {
  @override
  Future<List<rust.HostConfig>> hosts() async => [
    rust.HostConfig(
      id: 'host-00000000000000000000000000000001',
      name: 'Marker fixture',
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

LiveWorkbenchModel modelWith(FakeBackend backend) => LiveWorkbenchModel(
  store: _Catalog(),
  backendFactory: () => backend,
  paletteLoader: () async => const PaletteShortcutView(
    vaultScope: 'fake-scope',
    revision: 'fake-revision',
    enabled: true,
    key: 'KeyP',
    modifiers: 5,
    applicationInTerminal: false,
  ),
);

RuleConfig rule({bool enabled = true}) => RuleConfig(
  id: 'forward-00000000000000000000000000000001',
  name: 'Marker rule',
  kind: 'local',
  bindAddress: '127.0.0.1',
  bindPort: 0,
  targetAddress: '127.0.0.1',
  targetPort: 80,
  enabled: enabled,
  restoreOnReconnect: false,
  startAfterConnect: false,
);

RunStatus run(String phase) => RunStatus(
  token: 'forward-1-7-1',
  generation: 7,
  ruleId: 'forward-00000000000000000000000000000001',
  name: 'Marker rule',
  kind: 'local',
  phase: phase,
  bindAddress: '127.0.0.1',
  bindPort: 54321,
  accepted: 0,
  active: 0,
  failed: 0,
);

void main() {
  testWidgets(
    'tab forwarding marker follows saved rules, run state and opens the dialog',
    (tester) async {
      tester.view.physicalSize = const Size(900, 300);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final backend = FakeBackend();
      final model = modelWith(backend);
      late LiveTerminalSession session;
      // Model IO (fake store, real timers) runs in the real async zone; the
      // widget assertions below use the fake test clock.
      await tester.runAsync(() async {
        await model.load();
        model.openHost(model.hosts.single);
        await Future<void>.delayed(Duration.zero);
      });
      session = model.focus! as LiveTerminalSession;
      session.controller
        ..id = 1
        ..generation = 7
        ..phase = 'Connected';
      await tester.pumpWidget(
        MaterialApp(
          theme: Desk.theme(false),
          home: Scaffold(
            body: SizedBox(
              width: 900,
              height: 43,
              child: TerminalTabStrip(
                model: model,
                group: model.layoutGroups.single,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final marker = find.byIcon(Icons.alt_route);
      final disabled = Theme.of(tester.element(find.byType(Scaffold)))
          .disabledColor;
      // A host whose rule metadata has not loaded (or has no rules) never
      // shows a marker.
      expect(marker, findsNothing);
      session.forwardings.rules.value = [];
      await tester.pump();
      expect(marker, findsNothing);
      // Rules without a running listener: gray marker.
      session.forwardings.rules.value = [rule()];
      await tester.pump();
      expect(marker, findsOneWidget);
      expect(tester.widget<Icon>(marker).color, disabled);
      // Any running listener: normal theme color.
      session.forwardings.runs.value = [run('listening')];
      await tester.pump();
      expect(tester.widget<Icon>(marker).color, Desk.accent);
      // Stopped or failed runs are not running: back to gray.
      session.forwardings.runs.value = [run('stopped')];
      await tester.pump();
      expect(tester.widget<Icon>(marker).color, disabled);
      session.forwardings.runs.value = const [];
      await tester.pump();
      // Clicking the marker opens the forwarding settings dialog for the
      // same terminal, exactly like the tab context menu entry.
      await tester.tap(marker);
      await tester.pumpAndSettle();
      expect(find.text('端口转发 · Marker fixture'), findsOneWidget);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => model.shutdown());
      model.dispose();
    },
  );
}
