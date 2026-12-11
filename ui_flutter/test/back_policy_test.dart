import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/prototype/back_policy.dart';

void main() {
  test('an open panel always closes first and disarms the exit window', () {
    var now = 0;
    final policy = BackPolicy(now: () => now);
    expect(
      policy.press(panelOpen: true, onWorkspace: true),
      BackAction.closePanel,
    );
    expect(policy.armed, isFalse);
    // Arm on the terminal, then a panel opens: the next press closes it and
    // the stale arm is forgotten.
    expect(
      policy.press(panelOpen: false, onWorkspace: true),
      BackAction.armBackground,
    );
    expect(policy.armed, isTrue);
    expect(
      policy.press(panelOpen: true, onWorkspace: true),
      BackAction.closePanel,
    );
    expect(policy.armed, isFalse);
  });

  test('secondary pages return to the workspace instead of arming', () {
    var now = 0;
    final policy = BackPolicy(now: () => now);
    expect(
      policy.press(panelOpen: false, onWorkspace: false),
      BackAction.backToWorkspace,
    );
    expect(policy.armed, isFalse);
    expect(
      policy.press(panelOpen: false, onWorkspace: true),
      BackAction.armBackground,
    );
    expect(
      policy.press(panelOpen: false, onWorkspace: false),
      BackAction.backToWorkspace,
    );
    expect(policy.armed, isFalse);
  });

  test(
    'the second press within the window backgrounds, a late one re-arms',
    () {
      var now = 1000;
      final policy = BackPolicy(now: () => now);
      expect(
        policy.press(panelOpen: false, onWorkspace: true),
        BackAction.armBackground,
      );
      now += 1999;
      expect(
        policy.press(panelOpen: false, onWorkspace: true),
        BackAction.background,
      );
      expect(policy.armed, isFalse);
      // The window elapsed: this press arms again rather than leaving the app.
      expect(
        policy.press(panelOpen: false, onWorkspace: true),
        BackAction.armBackground,
      );
      now += 2001;
      expect(
        policy.press(panelOpen: false, onWorkspace: true),
        BackAction.armBackground,
      );
      expect(policy.armed, isTrue);
      policy.disarm();
      expect(policy.armed, isFalse);
      expect(
        policy.press(panelOpen: false, onWorkspace: true),
        BackAction.armBackground,
      );
    },
  );

  test('a missing native hook reports false instead of throwing', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('hspterm/android_task');
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    messenger.setMockMethodCallHandler(channel, null);
    expect(await moveAndroidTaskToBack(), isFalse);
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'unavailable');
    });
    expect(await moveAndroidTaskToBack(), isFalse);
    messenger.setMockMethodCallHandler(channel, (call) async => true);
    expect(await moveAndroidTaskToBack(), isTrue);
  });

  test(
    'the explicit exit finishes the task; a missing hook reports false',
    () async {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const channel = MethodChannel('hspterm/android_task');
      final methods = <String>[];
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      messenger.setMockMethodCallHandler(channel, null);
      expect(await finishAndroidApp(), isFalse);
      messenger.setMockMethodCallHandler(channel, (call) async {
        methods.add(call.method);
        return true;
      });
      expect(await finishAndroidApp(), isTrue);
      // Only the finish request: the exit never backgrounds the task instead.
      expect(methods, ['finish']);
    },
  );
}
