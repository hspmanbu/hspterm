import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import '../prototype/model.dart' show WorkbenchPanel;

/// The six interface scales of the touch shell (设置 → 外观 → 界面缩放).
/// The whole interface grows — layout dimensions and text together, like the
/// system's display size — by laying the window out at `width / scale` and
/// painting it `scale` times larger (see [UiScale]). Layout breakpoints of
/// the touch shell are decided on the width before the scale (see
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

/// Device-local layout preferences, never synced or backed up: the touch
/// shell's interface scale and side panel width, and — desktop — the side
/// panel's content and whether it was in front.
class UiLayoutPrefs {
  const UiLayoutPrefs({
    this.uiScale = 1.0,
    this.sidePanelWidth,
    this.sidePanel,
    this.sidePanelOpen,
  });
  final double uiScale;

  /// Null until the user dragged the panel boundary once.
  final double? sidePanelWidth;

  /// Desktop: the content the side panel last showed (the icon rail's
  /// entry); null until the user chose one.
  final WorkbenchPanel? sidePanel;

  /// Desktop: whether the side panel was in front; null until the user
  /// opened or collapsed it once.
  final bool? sidePanelOpen;

  UiLayoutPrefs copyWith({
    double? uiScale,
    double? sidePanelWidth,
    WorkbenchPanel? sidePanel,
    bool? sidePanelOpen,
  }) => UiLayoutPrefs(
    uiScale: uiScale ?? this.uiScale,
    sidePanelWidth: sidePanelWidth ?? this.sidePanelWidth,
    sidePanel: sidePanel ?? this.sidePanel,
    sidePanelOpen: sidePanelOpen ?? this.sidePanelOpen,
  );
}

abstract interface class UiLayoutPreferenceGateway {
  Future<UiLayoutPrefs> load();
  Future<UiLayoutPrefs> save(UiLayoutPrefs value);
}

/// Stores the preferences in a small JSON file beside the vault. It is plain
/// on purpose: the file has to be readable before the vault opens, so the
/// lock screen already comes up at the chosen scale. There is nothing
/// secret in it — a scale factor, a width and the panel state. A missing or
/// damaged file yields the defaults; the file is replaced atomically.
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
      // The desktop panel state; a build without the icon rail ignores
      // both keys, and one from before it simply has neither.
      if (value.sidePanel case final panel?) 'sidePanel': panel.name,
      'sidePanelOpen': ?value.sidePanelOpen,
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
    final panel = document['sidePanel'];
    if (panel != null && panel is! String) return null;
    // A panel this build does not know is a future format: the defaults.
    final sidePanel = panel == null
        ? null
        : WorkbenchPanel.values.asNameMap()[panel];
    if (panel != null && sidePanel == null) return null;
    final open = document['sidePanelOpen'];
    if (open != null && open is! bool) return null;
    return UiLayoutPrefs(
      uiScale: uiScaleSteps[step],
      sidePanelWidth: sidePanelWidth,
      sidePanel: sidePanel,
      sidePanelOpen: open as bool?,
    );
  } on FormatException {
    return null;
  }
}

/// The preferences as the shell reads them: the scale at once (until the
/// stored answer arrives the default 1.0 applies), the panel width as it
/// was last confirmed, and — desktop — the panel that was in front and
/// whether it was open. Writes go through [UiLayoutPreferenceGateway]; a
/// failed write keeps the value in effect and is reported for the settings
/// page.
class UiLayoutPreferenceController extends ChangeNotifier {
  UiLayoutPreferenceController({UiLayoutPreferenceGateway? gateway})
    : _gateway = gateway ?? const FileUiLayoutPreferenceGateway();

  final UiLayoutPreferenceGateway _gateway;
  final _scale = ValueNotifier<double>(1.0);
  UiLayoutPrefs _prefs = const UiLayoutPrefs();
  bool _loaded = false, _disposed = false;
  String? _error;
  Future<void>? _loading;
  Timer? _widthSave;

  /// The interface scale, for the root that applies it to the MediaQuery.
  ValueListenable<double> get scale => _scale;
  double get uiScale => _scale.value;
  double? get sidePanelWidth => _prefs.sidePanelWidth;

  /// Desktop: the panel that was in front, and whether it was open —
  /// null each until the user chose once.
  WorkbenchPanel? get sidePanel => _prefs.sidePanel;
  bool? get sidePanelOpen => _prefs.sidePanelOpen;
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
      _prefs = stored;
      _loaded = true;
      _error = null;
    } catch (error) {
      if (_disposed) return;
      // The defaults stay in effect; the settings page shows why.
      _error = '读取界面布局偏好失败；暂按默认（缩放 1.0、面板默认宽度）显示。';
    }
    _notify();
  }();

  /// Writes the preferences in effect; the store's answer replaces them
  /// (the file keeps half-dp widths, for one). A failure changes nothing
  /// for this run and is reported through [error].
  Future<void> _save(String failure) async {
    try {
      final confirmed = await _gateway.save(_prefs);
      if (_disposed) return;
      _prefs = confirmed;
      _scale.value = confirmed.uiScale;
      _error = null;
    } catch (error) {
      if (_disposed) return;
      _error = failure;
    }
    _notify();
  }

  /// Picks one of [uiScaleSteps] (the nearest one) and stores it at once.
  Future<void> setUiScale(double value) async {
    if (_disposed) return;
    final next = uiScaleSteps[uiScaleStepOf(value)];
    if (next == _scale.value && _loaded) return;
    _scale.value = next;
    _prefs = _prefs.copyWith(uiScale: next);
    _notify();
    await _save('保存界面缩放失败；本次运行仍按所选缩放显示，重启后恢复原设置。');
  }

  /// Remembers the side panel width once the drag settled (debounced: a
  /// drag produces many values, only the last one is worth a write).
  void setSidePanelWidth(double width) {
    if (_disposed || !width.isFinite) return;
    _prefs = _prefs.copyWith(sidePanelWidth: width);
    _widthSave?.cancel();
    _widthSave = Timer(const Duration(milliseconds: 600), () {
      if (_disposed) return;
      unawaited(_save('保存侧面板宽度失败；本次运行仍生效，重启后恢复原宽度。'));
    });
  }

  /// Desktop: remembers which panel was in front and whether it was —
  /// a discrete change (the icon rail, a header's collapse button), so
  /// unlike a drag's widths it is written at once.
  void setSidePanel({required bool open, required WorkbenchPanel panel}) {
    if (_disposed) return;
    _prefs = _prefs.copyWith(sidePanelOpen: open, sidePanel: panel);
    unawaited(_save('保存侧面板状态失败；本次运行仍生效，重启后恢复原状态。'));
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
