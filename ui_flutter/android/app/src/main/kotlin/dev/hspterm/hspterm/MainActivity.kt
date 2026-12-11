package dev.hspterm.hspterm

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/// [FlutterActivity] with the Android-specific shell hooks HSPTerm needs.
///
/// The Flutter engine (and with it every running SSH session) lives as long
/// as this activity's engine. The system back gesture therefore must never
/// finish the activity: the second back press asks the task to move behind
/// the Home screen instead, keeping the process and its sessions alive.
/// [UNVERIFIED device]: written and built on Linux, verified on an x86_64
/// emulator with arm64 translation only.
class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "hspterm/android_task",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                // true only when the task really left the foreground.
                "moveTaskToBack" -> result.success(moveTaskToBack(true))
                else -> result.notImplemented()
            }
        }
    }
}
