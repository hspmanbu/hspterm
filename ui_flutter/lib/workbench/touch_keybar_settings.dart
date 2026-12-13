import 'dart:async';

import 'package:flutter/material.dart';

import '../prototype/model.dart' show WorkbenchModel;
import '../prototype/settings_style.dart';
import '../src/rust/api.dart' as rust;

/// Device-local store of the touch keybar preference: whether the auxiliary
/// key strip hides with the soft keyboard (the documented default) or stays
/// at the bottom of the terminal. Never synced, never in backups.
abstract interface class TouchKeybarPreferenceGateway {
  Future<bool> load();

  /// Returns the value the store confirmed.
  Future<bool> save(bool hideWhenKeyboardClosed);
}

class NativeTouchKeybarPreferenceGateway
    implements TouchKeybarPreferenceGateway {
  const NativeTouchKeybarPreferenceGateway();

  @override
  Future<bool> load() => rust.loadTouchKeybarPreference();

  @override
  Future<bool> save(bool hideWhenKeyboardClosed) =>
      rust.saveTouchKeybarPreference(
        hideWhenKeyboardClosed: hideWhenKeyboardClosed,
      );
}

/// The preference as the shell reads it. Until the stored answer arrives the
/// documented default applies, so a locked vault or a failed read never
/// changes what the user saw before.
class TouchKeybarPreferenceController extends ChangeNotifier {
  TouchKeybarPreferenceController({TouchKeybarPreferenceGateway? gateway})
    : _gateway = gateway ?? const NativeTouchKeybarPreferenceGateway();

  final TouchKeybarPreferenceGateway _gateway;
  bool _hideWhenKeyboardClosed = false;
  bool _loaded = false, _busy = false, _disposed = false;
  String? _error;
  Future<void>? _loading;

  /// True: the strip shows only while the soft keyboard is open. False: the
  /// strip stays at the bottom of the terminal whatever the keyboard does
  /// (the documented default; a record stored by an earlier version keeps
  /// its own value).
  bool get hideWhenKeyboardClosed => _hideWhenKeyboardClosed;
  bool get loaded => _loaded;
  bool get busy => _busy;
  String? get error => _error;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  /// Reads the stored preference once; later calls share or repeat nothing.
  Future<void> load() => _loading ??= () async {
    try {
      final stored = await _gateway.load();
      if (_disposed) return;
      _hideWhenKeyboardClosed = stored;
      _loaded = true;
      _error = null;
    } catch (error) {
      if (_disposed) return;
      // The default stays in effect; the settings page shows why.
      _error = '读取快捷键条偏好失败；暂按默认（常驻终端底部）显示。';
    }
    _notify();
  }();

  /// Stores the preference and applies the confirmed value.
  Future<void> setHideWhenKeyboardClosed(bool value) async {
    if (_disposed || _busy) return;
    _busy = true;
    _error = null;
    _notify();
    try {
      final confirmed = await _gateway.save(value);
      if (_disposed) return;
      _hideWhenKeyboardClosed = confirmed;
      _loaded = true;
    } catch (error) {
      if (_disposed) return;
      _error = '保存快捷键条偏好失败；原设置保留。';
    } finally {
      _busy = false;
      _notify();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// The preference as the shell applies it: the strip always shows while the
/// IME is open; once it closes, only a user who left the hiding off keeps
/// it under the terminal — and only while the terminal itself is in front
/// ([terminalInFront]): the SFTP panel and the queue page replace the
/// terminal on a phone, and the keys have no terminal to reach there.
bool touchKeybarShows({
  required bool keyboardOpen,
  required bool hideWhenKeyboardClosed,
  bool terminalInFront = true,
}) => keyboardOpen || (!hideWhenKeyboardClosed && terminalInFront);

/// Whether the terminal area of the workbench is on screen: on a phone the
/// open SFTP panel (files, or the queue page behind its button) replaces
/// it; on a tablet the panel sits beside it unless maximized.
bool touchKeybarTerminalInFront(WorkbenchModel model) =>
    !(model.sidebar && (model.touchNarrow || model.filesMaximized));

/// Settings entry of the touch keybar preference. The switch saves at once;
/// a failed save returns the switch to the value still in effect.
class TouchKeybarSettingsPanel extends StatefulWidget {
  const TouchKeybarSettingsPanel({super.key, required this.controller});
  final TouchKeybarPreferenceController controller;

  @override
  State<TouchKeybarSettingsPanel> createState() =>
      _TouchKeybarSettingsPanelState();
}

class _TouchKeybarSettingsPanelState extends State<TouchKeybarSettingsPanel> {
  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    unawaited(widget.controller.load());
  }

  @override
  void didUpdateWidget(covariant TouchKeybarSettingsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
      unawaited(widget.controller.load());
    }
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final error = c.error;
    return CompactSettingsToggle(
      child: SwitchListTile(
        key: const ValueKey('touch-keybar-hide-when-keyboard-closed'),
        contentPadding: EdgeInsets.zero,
        title: const Text('软键盘收起时隐藏快捷键条'),
        subtitle: Text(
          error ??
              '默认关闭：快捷键条常驻在终端底部，不随键盘收起（SFTP 面板在前台时不显示）。'
                  '开启后快捷键条仅随软键盘显示。',
          style: TextStyle(
            fontSize: 11,
            color: error == null ? null : Theme.of(context).colorScheme.error,
          ),
        ),
        value: c.hideWhenKeyboardClosed,
        onChanged: c.busy
            ? null
            : (value) => unawaited(c.setHideWhenKeyboardClosed(value)),
      ),
    );
  }
}
