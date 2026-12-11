import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;

/// Test hook selecting the touch shell explicitly. Widget tests run on a host
/// where [Platform.isAndroid] is false while `defaultTargetPlatform` already
/// reports android, so the framework platform override is not the switch.
@visibleForTesting
bool? touchShellOverride;

/// Android touch-shell gate for the stage-2 minimal set: terminal touch
/// gestures, the soft-keyboard key strip, narrow single-column navigation and
/// the system back policy. Windows/Linux and the mock prototype never enter
/// these paths, so desktop behaviour stays as it was.
bool get touchShell => touchShellOverride ?? (!kIsWeb && Platform.isAndroid);

/// Width (logical pixels) below which the touch shell shows one pane at a time
/// (terminal / SFTP / queue) with bottom navigation instead of side-by-side
/// panels. Tablets and landscape keep the desktop split layout.
const touchNarrowBreakpoint = 600.0;
