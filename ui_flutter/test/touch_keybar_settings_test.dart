import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/settings.dart';
import 'package:hspterm/workbench/touch_keybar_settings.dart';

/// In-memory stand-in for the device-local record.
class MemoryGateway implements TouchKeybarPreferenceGateway {
  bool? stored;
  bool failLoad = false, failSave = false;
  final saves = <bool>[];

  @override
  Future<bool> load() async {
    if (failLoad) throw StateError('vault locked');
    return stored ?? false;
  }

  @override
  Future<bool> save(bool hideWhenKeyboardClosed) async {
    saves.add(hideWhenKeyboardClosed);
    if (failSave) throw StateError('record changed');
    return stored = hideWhenKeyboardClosed;
  }
}

Future<void> _mountPanel(
  WidgetTester tester,
  TouchKeybarPreferenceController controller,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: TouchKeybarSettingsPanel(controller: controller)),
    ),
  );
  await tester.pumpAndSettle();
}

SwitchListTile _switch(WidgetTester tester) => tester.widget<SwitchListTile>(
  find.byKey(const ValueKey('touch-keybar-hide-when-keyboard-closed')),
);

void main() {
  test('stays by default; a stored answer applies once loaded', () async {
    // A record left by an earlier version (the hiding was on) keeps its
    // value; the documented default for everyone else is the strip staying.
    final gateway = MemoryGateway()..stored = true;
    final controller = TouchKeybarPreferenceController(gateway: gateway);
    addTearDown(controller.dispose);
    expect(
      controller.hideWhenKeyboardClosed,
      isFalse,
      reason: 'documented default: the strip stays',
    );
    expect(controller.loaded, isFalse);
    await controller.load();
    expect(controller.hideWhenKeyboardClosed, isTrue);
    expect(controller.loaded, isTrue);
    expect(controller.error, isNull);
    // Loading again neither asks the store nor changes anything.
    await controller.load();
    expect(controller.hideWhenKeyboardClosed, isTrue);
    // No record at all: the default comes back from the store as well.
    final fresh = TouchKeybarPreferenceController(gateway: MemoryGateway());
    addTearDown(fresh.dispose);
    await fresh.load();
    expect(fresh.hideWhenKeyboardClosed, isFalse);
    expect(fresh.loaded, isTrue);
  });

  test(
    'turning the hiding on saves at once and applies the confirmed value',
    () async {
      final gateway = MemoryGateway();
      final controller = TouchKeybarPreferenceController(gateway: gateway);
      addTearDown(controller.dispose);
      var notified = 0;
      controller.addListener(() => notified++);
      await controller.setHideWhenKeyboardClosed(true);
      expect(gateway.saves, [true]);
      expect(gateway.stored, isTrue);
      expect(controller.hideWhenKeyboardClosed, isTrue);
      expect(controller.loaded, isTrue);
      expect(notified, greaterThan(0));
      // The next start finds it again.
      final again = TouchKeybarPreferenceController(gateway: gateway);
      addTearDown(again.dispose);
      await again.load();
      expect(again.hideWhenKeyboardClosed, isTrue);
      await controller.setHideWhenKeyboardClosed(false);
      expect(gateway.saves, [true, false]);
      expect(controller.hideWhenKeyboardClosed, isFalse);
    },
  );

  test('a failed save keeps the value in effect and says so', () async {
    final gateway = MemoryGateway()..failSave = true;
    final controller = TouchKeybarPreferenceController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.setHideWhenKeyboardClosed(true);
    expect(gateway.saves, [true]);
    expect(
      controller.hideWhenKeyboardClosed,
      isFalse,
      reason: 'still the default',
    );
    expect(controller.error, contains('保存快捷键条偏好失败'));
    expect(controller.busy, isFalse);
  });

  test(
    'a failed load keeps the default and reports it; a save recovers',
    () async {
      final gateway = MemoryGateway()..failLoad = true;
      final controller = TouchKeybarPreferenceController(gateway: gateway);
      addTearDown(controller.dispose);
      await controller.load();
      expect(controller.hideWhenKeyboardClosed, isFalse);
      expect(controller.error, contains('读取快捷键条偏好失败'));
      gateway.failLoad = false;
      await controller.setHideWhenKeyboardClosed(true);
      expect(controller.hideWhenKeyboardClosed, isTrue);
      expect(controller.error, isNull);
    },
  );

  test('the shell rule: the open keyboard always shows the strip', () {
    expect(
      touchKeybarShows(keyboardOpen: true, hideWhenKeyboardClosed: true),
      isTrue,
    );
    expect(
      touchKeybarShows(keyboardOpen: true, hideWhenKeyboardClosed: false),
      isTrue,
    );
    // The keyboard stays open even over the SFTP panel: the strip stays too.
    expect(
      touchKeybarShows(
        keyboardOpen: true,
        hideWhenKeyboardClosed: true,
        terminalInFront: false,
      ),
      isTrue,
    );
    expect(
      touchKeybarShows(keyboardOpen: false, hideWhenKeyboardClosed: true),
      isFalse,
      reason: 'hidden once the keyboard closes (user turned it on)',
    );
    expect(
      touchKeybarShows(keyboardOpen: false, hideWhenKeyboardClosed: false),
      isTrue,
      reason: 'kept under the terminal (default)',
    );
    // Kept under the terminal only while the terminal is in front: the
    // SFTP panel and the queue page replace it on a phone.
    expect(
      touchKeybarShows(
        keyboardOpen: false,
        hideWhenKeyboardClosed: false,
        terminalInFront: false,
      ),
      isFalse,
      reason: 'no terminal to reach while the SFTP panel is up',
    );
  });

  testWidgets('the switch shows the stored state and saves on toggle', (
    tester,
  ) async {
    final gateway = MemoryGateway();
    final controller = TouchKeybarPreferenceController(gateway: gateway);
    addTearDown(controller.dispose);
    await _mountPanel(tester, controller);
    expect(find.text('软键盘收起时隐藏快捷键条'), findsOneWidget);
    expect(_switch(tester).value, isFalse, reason: 'default: stays');
    expect(find.textContaining('默认关闭'), findsOneWidget);
    expect(gateway.saves, isEmpty, reason: 'nothing saved by showing it');
    await tester.tap(
      find.byKey(const ValueKey('touch-keybar-hide-when-keyboard-closed')),
    );
    await tester.pumpAndSettle();
    expect(gateway.saves, [true]);
    expect(_switch(tester).value, isTrue);
    expect(find.textContaining('保存快捷键条偏好失败'), findsNothing);
    // A failed save returns the switch to the value still in effect.
    gateway.failSave = true;
    await tester.tap(
      find.byKey(const ValueKey('touch-keybar-hide-when-keyboard-closed')),
    );
    await tester.pumpAndSettle();
    expect(gateway.saves, [true, false]);
    expect(_switch(tester).value, isTrue);
    expect(find.textContaining('保存快捷键条偏好失败'), findsOneWidget);
  });

  testWidgets(
    'settings: Android lists the key strip preference under 终端与输入; desktop never',
    (tester) async {
      Future<void> mount() async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SettingsPage(
                model: WorkbenchModel(),
                initialCategory: '终端与输入',
                touchKeybarSettingsBuilder: (_) =>
                    const Text('key strip preference entry'),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      touchShellOverride = true;
      try {
        await mount();
        expect(find.text('key strip preference entry'), findsOneWidget);
        expect(find.text('终端与输入'), findsWidgets);
        // The prototype fallback carries the same switch when no workbench
        // provides the real one.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SettingsPage(
                model: WorkbenchModel(),
                initialCategory: '终端与输入',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('软键盘收起时隐藏快捷键条'), findsOneWidget);
      } finally {
        touchShellOverride = null;
      }
      await mount();
      expect(find.text('key strip preference entry'), findsNothing);
      expect(find.text('软键盘收起时隐藏快捷键条'), findsNothing);
    },
  );
}
