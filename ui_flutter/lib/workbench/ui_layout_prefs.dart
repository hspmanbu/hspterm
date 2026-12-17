import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

/// The six interface scales of the touch shell (设置 → 外观 → 界面缩放).
/// The whole interface grows — layout dimensions and text together, like the
/// system's display size — by laying the window out at `width / scale` and
/// painting it `scale` times larger (see [UiScale]). Layout breakpoints of the
/// touch shell are decided on the width before the scale (see
/// `touch_shell.dart`), so a tablet never turns into a phone layout.
const uiScaleSteps = <double>[1.0, 1.15, 1.3, 1.5, 1.75, 2.0];

/// Index of [scale] in [uiScaleSteps]; the nearest step for any other value.
int uiScaleStepOf(double scale) {
  var best = 0;
  for (var i = 1; i < uiScaleSteps.length; i++) {
    if ((scale - uiScaleSteps[i]).abs() < (scale - uiScaleSteps[best]).abs()) {
      best = i;
    }
  }
  return best;
}

/// Width of the touch shell's side panel when nothing was remembered yet.
const touchPanelDefaultWidth = 380.0;

/// Device-local layout preferences of the touch shell: the interface scale
/// and the side panel width. Neither is ever synced or backed up.
class UiLayoutPrefs {
  const UiLayoutPrefs({this.uiScale = 1.0, this.sidePanelWidth});
  final double uiScale;

  /// Null until the user dragged the panel boundary once.
  final double? sidePanelWidth;
}

abstract interface class UiLayoutPreferenceGateway {
  Future<UiLayoutPrefs> load();
  Future<UiLayoutPrefs> save(UiLayoutPrefs value);
}

/// Stores the preferences in a small JSON file beside the vault. It is plain
/// on purpose: the file has to be readable before the vault opens, so the
/// lock screen already comes up at the chosen scale. There is nothing
/// secret in it — a scale factor and a width. A missing or damaged file
/// yields the defaults; the file is replaced atomically.
class FileUiLayoutPreferenceGateway implements UiLayoutPreferenceGateway {
  const FileUiLayoutPreferenceGateway({this.directory});

  /// The directory holding the file; defaults to the app's support
  /// directory (where the vault lives too).
  final Future<Directory> Function()? directory;

  static const fileName = 'ui-layout.json';

  Future<File> _file() async {
    final dir = await (directory ?? getApplicationSupportDirectory)();
    return File('${dir.path}${Platform.pathSeparator}$fileName');
  }

  @override
  Future<UiLayoutPrefs> load() async {
    try {
      final raw = await (await _file()).readAsString();
      return parseUiLayoutPrefs(raw) ?? const UiLayoutPrefs();
    } on FileSystemException {
      return const UiLayoutPrefs();
    }
  }

  @override
  Future<UiLayoutPrefs> save(UiLayoutPrefs value) async {
    final file = await _file();
    await file.parent.create(recursive: true);
    final text = jsonEncode({
      'version': 1,
      'uiScaleStep': uiScaleStepOf(value.uiScale),
      if (value.sidePanelWidth case final width?)
        'sidePanelWidth': (width * 2).round() / 2,
    });
    // Replace atomically: a half-written file would read as corrupt (and
    // silently fall back to the defaults) after a crash.
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(text, flush: true);
    await temp.rename(file.path);
    return value;
  }
}

/// Parses the stored document; null for anything this build does not
/// understand (a future version, a damaged file), which keeps the defaults.
UiLayoutPrefs? parseUiLayoutPrefs(String raw) {
  try {
    final document = jsonDecode(raw);
    if (document is! Map<String, dynamic> || document['version'] != 1) {
      return null;
    }
    final step = document['uiScaleStep'];
    if (step is! int || step < 0 || step >= uiScaleSteps.length) return null;
    final width = document['sidePanelWidth'];
    if (width != null && width is! num) return null;
    final sidePanelWidth = width?.toDouble();
    if (sidePanelWidth != null &&
        (!sidePanelWidth.isFinite ||
            sidePanelWidth < 200 ||
            sidePanelWidth > 2000)) {
      return null;
    }
    return UiLayoutPrefs(
      uiScale: uiScaleSteps[step],
      sidePanelWidth: sidePanelWidth,
    );
  } on FormatException {
    return null;
  }
}

/// The preferences as the shell reads them: the scale at once (until the
/// stored answer arrives the default 1.0 applies), the panel width as it
/// was last confirmed. Writes go through [UiLayoutPreferenceGateway]; a
/// failed write keeps the value in effect and is reported for the settings
/// page.
class UiLayoutPreferenceController extends ChangeNotifier {
  UiLayoutPreferenceController({UiLayoutPreferenceGateway? gateway})
    : _gateway = gateway ?? const FileUiLayoutPreferenceGateway();

  final UiLayoutPreferenceGateway _gateway;
  final _scale = ValueNotifier<double>(1.0);
  double? _sidePanelWidth;
  bool _loaded = false, _disposed = false;
  String? _error;
  Future<void>? _loading;
  Timer? _widthSave;
  double? _widthPending;

  /// The interface scale, for the root that applies it to the MediaQuery.
  ValueListenable<double> get scale => _scale;
  double get uiScale => _scale.value;
  double? get sidePanelWidth => _sidePanelWidth;
  bool get loaded => _loaded;

  /// The last failure to read or write the store; null when all is well.
  String? get error => _error;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Reads the store once; later calls share the same answer.
  Future<void> load() => _loading ??= () async {
    try {
      final stored = await _gateway.load();
      if (_disposed) return;
      _scale.value = stored.uiScale;
      _sidePanelWidth = stored.sidePanelWidth;
      _loaded = true;
      _error = null;
    } catch (error) {
      if (_disposed) return;
      // The defaults stay in effect; the settings page shows why.
      _error = '读取界面布局偏好失败；暂按默认（缩放 1.0、面板默认宽度）显示。';
    }
    _notify();
  }();

  /// Picks one of [uiScaleSteps] (the nearest one) and stores it at once.
  Future<void> setUiScale(double value) async {
    if (_disposed) return;
    final next = uiScaleSteps[uiScaleStepOf(value)];
    if (next == _scale.value && _loaded) return;
    _scale.value = next;
    _notify();
    try {
      final confirmed = await _gateway.save(
        UiLayoutPrefs(uiScale: next, sidePanelWidth: _sidePanelWidth),
      );
      if (_disposed) return;
      _scale.value = confirmed.uiScale;
      _error = null;
    } catch (error) {
      if (_disposed) return;
      _error = '保存界面缩放失败；本次运行仍按所选缩放显示，重启后恢复原设置。';
    }
    _notify();
  }

  /// Remembers the side panel width once the drag settled (debounced: a
  /// drag produces many values, only the last one is worth a write).
  void setSidePanelWidth(double width) {
    if (_disposed || !width.isFinite) return;
    _sidePanelWidth = width;
    _widthPending = width;
    _widthSave?.cancel();
    _widthSave = Timer(const Duration(milliseconds: 600), () async {
      final pending = _widthPending;
      if (pending == null || _disposed) return;
      try {
        await _gateway.save(
          UiLayoutPrefs(uiScale: _scale.value, sidePanelWidth: pending),
        );
        if (!_disposed) _error = null;
      } catch (error) {
        if (_disposed) return;
        _error = '保存侧面板宽度失败；本次运行仍生效，重启后恢复原宽度。';
      }
      _notify();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _widthSave?.cancel();
    _scale.dispose();
    super.dispose();
  }
}

/// The view's metrics under the interface scale: the window is [scale] times
/// smaller in layout units and every inset (keyboard, system bars) shrinks
/// with it, so a layout unit is always `scale` real logical pixels.
MediaQueryData scaledMediaQuery(MediaQueryData data, double scale) =>
    data.copyWith(
      size: Size(data.size.width / scale, data.size.height / scale),
      devicePixelRatio: data.devicePixelRatio * scale,
      padding: data.padding / scale,
      viewPadding: data.viewPadding / scale,
      viewInsets: data.viewInsets / scale,
      systemGestureInsets: data.systemGestureInsets / scale,
    );

/// Enlarges the whole interface by [scale] like the system's display size:
/// the child is laid out for a window [scale] times smaller and painted
/// [scale] times larger, so layout dimensions and text grow together, and
/// the MediaQuery it sees carries the scaled metrics. Pointer positions
/// arrive in the child's own (small) coordinate space. Scale 1 is the
/// identity — desktop never enters this widget.
class UiScale extends StatelessWidget {
  const UiScale({super.key, required this.scale, required this.child});
  final double scale;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (scale == 1) return child;
    final data = MediaQuery.of(context);
    return MediaQuery(
      data: scaledMediaQuery(data, scale),
      // The overflow box lays the child out at exactly the scaled window
      // size whatever constraints arrive here (the window's own size, which
      // is `scale` times larger), at its top-left, so the paint transform
      // fills the window edge to edge.
      child: Transform.scale(
        scale: scale,
        alignment: Alignment.topLeft,
        child: OverflowBox(
          alignment: Alignment.topLeft,
          minWidth: data.size.width / scale,
          maxWidth: data.size.width / scale,
          minHeight: data.size.height / scale,
          maxHeight: data.size.height / scale,
          child: child,
        ),
      ),
    );
  }
}
