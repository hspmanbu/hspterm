import 'package:flutter/services.dart';

/// What the Android system back press does next (touch shell policy).
enum BackAction { closePanel, backToWorkspace, armBackground, background }

/// State machine for the shell back key: an open panel closes first, a
/// secondary page returns to the workspace, and on the terminal the first
/// press only arms while a second press within [window] moves the task to the
/// background. Nothing here exits the process, closes a session or reconnects.
class BackPolicy {
  BackPolicy({this.window = const Duration(seconds: 2), int Function()? now})
    : _now = now ?? (() => DateTime.now().millisecondsSinceEpoch);

  final Duration window;
  final int Function() _now;
  int? _armedAt;

  bool get armed => _armedAt != null;

  BackAction press({required bool panelOpen, required bool onWorkspace}) {
    if (panelOpen) {
      disarm();
      return BackAction.closePanel;
    }
    if (!onWorkspace) {
      disarm();
      return BackAction.backToWorkspace;
    }
    final at = _armedAt;
    if (at != null && _now() - at <= window.inMilliseconds) {
      _armedAt = null;
      return BackAction.background;
    }
    _armedAt = _now();
    return BackAction.armBackground;
  }

  void disarm() => _armedAt = null;
}

/// Native hook for the second back press. The Kotlin side (a later stage)
/// answers by moving the task to the back stack; until then this build has no
/// handler and the shell keeps the session alive, telling the user to use
/// the system Home gesture instead of destroying the Flutter engine.
const androidTaskChannel = MethodChannel('hspterm/android_task');

/// Returns true when the native side moved the task to the background.
/// Never falls back to `SystemNavigator.pop()`: on the current embedding that
/// finishes the activity and would tear down every running SSH session.
Future<bool> moveAndroidTaskToBack() async {
  try {
    return await androidTaskChannel.invokeMethod<bool>('moveTaskToBack') ??
        false;
  } on MissingPluginException {
    return false;
  } on PlatformException {
    return false;
  }
}

/// Explicit "退出应用" only: finishes the activity, and with it the engine.
/// The caller must already have confirmed and shut every session down; the
/// system back key never comes here (see [moveAndroidTaskToBack]).
Future<bool> finishAndroidApp() async {
  try {
    return await androidTaskChannel.invokeMethod<bool>('finish') ?? false;
  } on MissingPluginException {
    return false;
  } on PlatformException {
    return false;
  }
}
