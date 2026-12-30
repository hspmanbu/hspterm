import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/settings.dart';
import 'package:hspterm/workbench/ui_layout_prefs.dart';
import 'package:hspterm/workbench/ui_scale_settings.dart';

/// In-memory stand-in for the device-local store.
class MemoryGateway implements UiLayoutPreferenceGateway {
  UiLayoutPrefs? stored;
  bool failLoad = false, failSave = false;
  final saves = <UiLayoutPrefs>[];

  @override
  Future<UiLayoutPrefs> load() async {
    if (failLoad) throw StateError('unreadable');
    return stored ?? const UiLayoutPrefs();
  }

  @override
  Future<UiLayoutPrefs> save(UiLayoutPrefs value) async {
    saves.add(value);
    if (failSave) throw StateError('disk full');
    return stored = value;
  }
}

void main() {
  test('six steps, 1.0 the default; any value snaps to the nearest step', () {
    expect(uiScaleSteps, [1.0, 1.15, 1.3, 1.5, 1.75, 2.0]);
    expect(uiScaleStepOf(1.0), 0);
    expect(uiScaleStepOf(1.42), 3, reason: '1.42 is nearer to 1.5');
    expect(uiScaleStepOf(1.31), 2, reason: '1.31 is nearer to 1.3');
    expect(uiScaleStepOf(9), 5);
    expect(uiScaleLabel(1.0), '1.0×');
    expect(uiScaleLabel(1.15), '1.15×');
    expect(uiScaleLabel(1.3), '1.3×');
    expect(uiScaleLabel(2.0), '2.0×');
  });

  test('the stored document round-trips; anything else keeps the defaults', () {
    final prefs = parseUiLayoutPrefs(
      '{"version":1,"uiScaleStep":4,"sidePanelWidth":392.5}',
    )!;
    expect(prefs.uiScale, 1.75);
    expect(prefs.sidePanelWidth, 392.5);
    final scaleOnly = parseUiLayoutPrefs('{"version":1,"uiScaleStep":0}')!;
    expect(scaleOnly.uiScale, 1.0);
    expect(scaleOnly.sidePanelWidth, isNull);
    expect(scaleOnly.sidePanel, isNull, reason: 'a file from before the rail');
    expect(scaleOnly.sidePanelOpen, isNull);
    // The desktop icon rail's state rides along: which panel, whether open.
    final rail = parseUiLayoutPrefs(
      '{"version":1,"uiScaleStep":0,"sidePanelWidth":412,'
      '"sidePanel":"local","sidePanelOpen":false}',
    )!;
    expect(rail.sidePanel, WorkbenchPanel.local);
    expect(rail.sidePanelOpen, isFalse);
    for (final bad in [
      'not json',
      '{"version":2,"uiScaleStep":1}',
      '{"version":1,"uiScaleStep":6}',
      '{"version":1,"uiScaleStep":"1"}',
      '{"version":1,"uiScaleStep":1,"sidePanelWidth":"wide"}',
      '{"version":1,"uiScaleStep":1,"sidePanelWidth":-5}',
      '{"version":1,"uiScaleStep":1,"sidePanelWidth":1e9}',
      '{"version":1,"uiScaleStep":1,"sidePanel":"terminal"}',
      '{"version":1,"uiScaleStep":1,"sidePanel":2}',
      '{"version":1,"uiScaleStep":1,"sidePanelOpen":"yes"}',
    ]) {
      expect(parseUiLayoutPrefs(bad), isNull, reason: bad);
    }
  });

  test('the file gateway persists beside the vault and survives a damaged file', () async {
    final dir = await Directory.systemTemp.createTemp('hspterm-ui-layout-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final gateway = FileUiLayoutPreferenceGateway(directory: () async => dir);
    // Nothing stored yet: the defaults.
    final fresh = await gateway.load();
    expect(fresh.uiScale, 1.0);
    expect(fresh.sidePanelWidth, isNull);
    await gateway.save(
      const UiLayoutPrefs(uiScale: 1.5, sidePanelWidth: 412.34),
    );
    final file = File(
      '${dir.path}${Platform.pathSeparator}${FileUiLayoutPreferenceGateway.fileName}',
    );
    expect(file.existsSync(), isTrue);
    expect(
      File('${file.path}.tmp').existsSync(),
      isFalse,
      reason: 'renamed into place',
    );
    final back = await gateway.load();
    expect(back.uiScale, 1.5);
    expect(back.sidePanelWidth, 412.5, reason: 'half-dp precision');
    // The desktop panel state round-trips with it; the panel is stored by
    // name, so a later build can tell what it was.
    await gateway.save(
      back.copyWith(sidePanel: WorkbenchPanel.queue, sidePanelOpen: true),
    );
    expect(file.readAsStringSync(), contains('"sidePanel":"queue"'));
    expect(file.readAsStringSync(), contains('"sidePanelOpen":true'));
    final state = await gateway.load();
    expect(state.sidePanel, WorkbenchPanel.queue);
    expect(state.sidePanelOpen, isTrue);
    expect(state.sidePanelWidth, 412.5, reason: 'the width survived the write');
    // A damaged or future file reads as the defaults instead of throwing.
    file.writeAsStringSync('{broken');
    final damaged = await gateway.load();
    expect(damaged.uiScale, 1.0);
    expect(damaged.sidePanelWidth, isNull);
    expect(damaged.sidePanel, isNull);
    file.writeAsStringSync('{"version":7}');
    expect((await gateway.load()).uiScale, 1.0);
  });

  test('controller: the scale snaps and saves at once; the panel width saves debounced', () async {
    final gateway = MemoryGateway();
    final controller = UiLayoutPreferenceController(gateway: gateway);
    addTearDown(controller.dispose);
    expect(controller.uiScale, 1.0);
    expect(controller.sidePanelWidth, isNull);
    await controller.load();
    expect(controller.loaded, isTrue);
    // 1.42 snaps to 1.5 and reaches the store at once.
    await controller.setUiScale(1.42);
    expect(controller.uiScale, 1.5);
    expect(controller.scale.value, 1.5);
    expect(gateway.saves.single.uiScale, 1.5);
    // The same step again writes nothing.
    await controller.setUiScale(1.5);
    expect(gateway.saves, hasLength(1));
    // A drag's many widths: only the last one is written, after the pause.
    controller.setSidePanelWidth(300);
    controller.setSidePanelWidth(330);
    controller.setSidePanelWidth(360);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(gateway.saves, hasLength(1));
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(gateway.saves, hasLength(2));
    expect(gateway.saves.last.sidePanelWidth, 360);
    expect(gateway.saves.last.uiScale, 1.5);
    expect(controller.sidePanelWidth, 360);
    expect(controller.error, isNull);
  });

  test('controller: the desktop panel state saves at once with the rest, loads back, and a failed save keeps it for this run', () async {
    final gateway = MemoryGateway();
    final controller = UiLayoutPreferenceController(gateway: gateway);
    addTearDown(controller.dispose);
    expect(controller.sidePanel, isNull);
    expect(controller.sidePanelOpen, isNull);
    await controller.load();
    controller.setSidePanel(open: true, panel: WorkbenchPanel.queue);
    expect(controller.sidePanel, WorkbenchPanel.queue);
    expect(controller.sidePanelOpen, isTrue);
    expect(gateway.saves.single.sidePanel, WorkbenchPanel.queue);
    expect(gateway.saves.single.sidePanelOpen, isTrue);
    // A later scale change carries the panel state along.
    await controller.setUiScale(1.3);
    expect(gateway.saves.last.sidePanel, WorkbenchPanel.queue);
    expect(gateway.saves.last.sidePanelOpen, isTrue);
    expect(gateway.saves.last.uiScale, 1.3);
    // The next start reads back what was stored.
    final again = UiLayoutPreferenceController(gateway: gateway);
    addTearDown(again.dispose);
    await again.load();
    expect(again.sidePanel, WorkbenchPanel.queue);
    expect(again.sidePanelOpen, isTrue);
    expect(again.uiScale, 1.3);
    // A failed write keeps the state in effect for this run and says so.
    gateway.failSave = true;
    again.setSidePanel(open: false, panel: WorkbenchPanel.local);
    expect(again.sidePanelOpen, isFalse);
    expect(again.sidePanel, WorkbenchPanel.local);
    await Future<void>.delayed(Duration.zero);
    expect(again.error, contains('保存侧面板状态失败'));
  });

  test(
    'controller: failures keep what was in effect and are reported',
    () async {
      final gateway = MemoryGateway()..failLoad = true;
      final controller = UiLayoutPreferenceController(gateway: gateway);
      addTearDown(controller.dispose);
      await controller.load();
      expect(controller.uiScale, 1.0);
      expect(controller.error, contains('读取界面布局偏好失败'));
      gateway.failLoad = false;
      gateway.failSave = true;
      await controller.setUiScale(2.0);
      expect(
        controller.uiScale,
        2.0,
        reason: 'this run keeps the chosen scale',
      );
      expect(controller.error, contains('保存界面缩放失败'));
    },
  );

  testWidgets(
    'UiScale: the child lays out for a smaller window and paints larger; taps land',
    (tester) async {
      // An 800x1200 logical window at dpr 2.
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(1600, 2400);
      addTearDown(tester.view.reset);
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => UiScale(scale: 2.0, child: child!),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 100,
                height: 100,
                child: GestureDetector(
                  key: const ValueKey('box'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => taps++,
                  child: const ColoredBox(color: Colors.red),
                ),
              ),
            ),
          ),
        ),
      );
      // The window is 400x600 layout units, every one worth two real ones.
      final context = tester.element(find.byKey(const ValueKey('box')));
      expect(MediaQuery.sizeOf(context), const Size(400, 600));
      expect(MediaQuery.devicePixelRatioOf(context), 4);
      // A 100-unit box covers 200 logical pixels, text and all.
      expect(
        tester.getRect(find.byKey(const ValueKey('box'))),
        const Rect.fromLTWH(0, 0, 200, 200),
      );
      // Pointer positions are mapped into the child's space: a tap at the
      // painted centre reaches the box.
      await tester.tapAt(const Offset(150, 150));
      expect(taps, 1);
      await tester.tapAt(const Offset(250, 250));
      expect(taps, 1, reason: 'outside the painted box');
      // Scale 1 is the identity: no transform, the real metrics.
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => UiScale(scale: 1.0, child: child!),
          home: const Scaffold(body: SizedBox.expand(key: ValueKey('plain'))),
        ),
      );
      final plain = tester.element(find.byKey(const ValueKey('plain')));
      expect(MediaQuery.sizeOf(plain), const Size(800, 1200));
      expect(MediaQuery.devicePixelRatioOf(plain), 2);
      expect(
        tester.getRect(find.byKey(const ValueKey('plain'))),
        const Rect.fromLTWH(0, 0, 800, 1200),
      );
    },
  );

  testWidgets(
    'UiScale carries the system-bar inset in scaled units and the body still ends above the keyboard',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(800, 1200);
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      tester.view.padding = const FakeViewPadding(top: 48);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => UiScale(scale: 2.0, child: child!),
          home: Scaffold(body: SizedBox.expand(key: ValueKey('body'))),
        ),
      );
      final context = tester.element(find.byKey(const ValueKey('body')));
      // The system-bar inset arrives in scaled units (the Scaffold hands the
      // keyboard inset on to its own geometry, as it does unscaled).
      expect(MediaQuery.paddingOf(context).top, 24);
      expect(MediaQuery.viewInsetsOf(context).bottom, 0);
      // The body ends right above the 300px keyboard (no app bar: the top
      // inset is the content's own business, as it is unscaled).
      expect(
        tester.getRect(find.byKey(const ValueKey('body'))).bottom,
        1200 - 300,
      );
    },
  );

  testWidgets(
    'settings: 外观 lists the six steps on Android, saves at once; desktop has no entry',
    (tester) async {
      final gateway = MemoryGateway();
      final controller = UiLayoutPreferenceController(gateway: gateway);
      addTearDown(controller.dispose);
      final m = WorkbenchModel();
      addTearDown(m.dispose);
      Widget app() => MaterialApp(
        home: Scaffold(
          body: SettingsPage(
            model: m,
            uiScaleSettingsBuilder: (_) =>
                UiScaleSettingsPanel(controller: controller),
          ),
        ),
      );
      touchShellOverride = true;
      addTearDown(() => touchShellOverride = null);
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      expect(find.text('界面缩放'), findsOneWidget);
      for (final step in uiScaleSteps) {
        expect(
          find.byKey(ValueKey('ui-scale-${uiScaleLabel(step)}')),
          findsOneWidget,
        );
      }
      bool chosen(String label) => tester
          .widget<ChoiceChip>(find.byKey(ValueKey('ui-scale-$label')))
          .selected;
      expect(chosen('1.0×'), isTrue);
      expect(chosen('1.5×'), isFalse);
      await tester.tap(find.byKey(const ValueKey('ui-scale-1.5×')));
      await tester.pumpAndSettle();
      expect(chosen('1.5×'), isTrue);
      expect(chosen('1.0×'), isFalse);
      expect(controller.uiScale, 1.5);
      expect(gateway.saves.single.uiScale, 1.5);
      expect(find.textContaining('仅保存在本机，不同步'), findsOneWidget);
      // A failed save says so under the chips and keeps the choice for now.
      gateway.failSave = true;
      await tester.tap(find.byKey(const ValueKey('ui-scale-2.0×')));
      await tester.pumpAndSettle();
      expect(controller.uiScale, 2.0);
      expect(find.textContaining('保存界面缩放失败'), findsOneWidget);
      // Desktop: nothing of the sort.
      touchShellOverride = null;
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ui-scale-setting')), findsNothing);
      expect(find.text('界面缩放'), findsNothing);
    },
  );
}
