import 'paste_editor.dart';
import '../prototype/design.dart';
import 'application_keys.dart';
import 'backend.dart';
import 'ime_buffer.dart';
import 'ime_configuration.dart';
import '../app_notice.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, Platform;
import 'dart:math';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../src/rust/api.dart' as rust;
import '../run_log.dart';
import '../platform/android_file.dart' show androidSafSupported;
import '../platform/save_document.dart' show produceDocument;
import '../platform/touch_shell.dart';
import 'controller.dart';
import 'suggestions.dart';
import 'suggestions_overlay.dart';
import 'painter.dart';
import 'scrollbar.dart';
import 'tmux_history.dart';
import 'links.dart';
import 'touch_keybar.dart' show touchShiftModifier;
import 'typography.dart';

/// Whether [link] has something the workbench can open or locate.
bool _canOpenLink(TerminalLink link) =>
    link.canForward ||
    link.uri != null ||
    link.remoteFileUri != null ||
    link.remotePath != null;

/// Label of the menu entry handing [link] to the workbench.
String _openLinkLabel(TerminalLink link) => link.remoteFileUri != null
    ? '在关联 SFTP 中定位文件链接'
    : link.remotePath != null
    ? '在关联 SFTP 中定位路径…'
    : link.canForward
    ? '确认后临时转发'
    : '确认后打开链接';

class TerminalView extends StatefulWidget {
  const TerminalView({
    super.key,
    required this.controller,
    this.fontSize = 15,
    this.typography,
    this.onLocatePath,
    this.onOpenLink,
    this.onPasteImage,
    this.onPasteFiles,
    this.onFirstConnectedPaint,
  });
  final TerminalController controller;
  final Future<void> Function()? onPasteImage;

  /// Clipboard-file paste (Windows CF_HDROP / Linux text/uri-list). Returns
  /// true when the clipboard held files and the paste ran; false lets the
  /// ordinary text/image paste continue.
  final Future<bool> Function()? onPasteFiles;
  final VoidCallback? onFirstConnectedPaint;
  final double fontSize;
  final TerminalTypography? typography;
  final Future<void> Function(String)? onLocatePath;
  final Future<void> Function(TerminalLink)? onOpenLink;
  @override
  State<TerminalView> createState() => TerminalViewState();
}

class TerminalViewState extends State<TerminalView>
    with WidgetsBindingObserver, TextInputClient {
  bool _reportedConnectedPaint = false;

  void _connectedPaint() {
    if (_reportedConnectedPaint || widget.onFirstConnectedPaint == null) return;
    _reportedConnectedPaint = true;
    final controller = c;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && identical(c, controller)) {
        widget.onFirstConnectedPaint?.call();
      }
    });
  }

  final _paintKey = GlobalKey();
  List<double>? _viewportTransform() {
    final box = _paintKey.currentContext?.findRenderObject();
    return box is RenderBox && box.attached
        ? box.getTransformTo(null).storage
        : null;
  }

  final _searchField = TextEditingController();
  final _searchFocus = FocusNode(debugLabel: "terminal search");
  bool _searchOpen = false;
  bool _suppressPassiveMouse = false;
  late TerminalSuggestionsController _suggestions;
  final _suggestionOwned = <PhysicalKeyboardKey>{};
  final _focus = FocusNode(debugLabel: 'SSH terminal');
  final _cache = TerminalPaintCache();
  final _blink = ValueNotifier(true);
  final _preedit = ValueNotifier('');
  final _hoverLink = ValueNotifier<TerminalLink?>(null);
  TextInputConnection? _connection;
  Timer? _blinkTimer;
  bool _active = true, _tickerVisible = true;
  Point<int>? _anchor;
  // Desktop local selection drag: the anchor's content line (see
  // TerminalController.contentLine), the pointer's last local position and
  // the viewport top both were given against. A wheel notch or the
  // drag-to-edge auto-scroll that moves the viewport under the held button
  // keeps the anchor on its text while the focus follows the pointer.
  int? _anchorLine;
  Offset? _dragPointer;
  int _dragFirst = 0;
  Timer? _dragScroll;
  int _dragScrollDirection = 0;
  static const _dragScrollInterval = Duration(milliseconds: 50);
  Point<int>? _pressCell;
  bool _pressPlain = false, _pressMoved = false;
  TerminalController? _pressSource;
  int? _pressId, _pressGeneration;
  int _button = 3;
  bool _remoteDrag = false;
  int? _dragMouseModifiers;
  // Android touch gesture state (stage 2); desktop never enters these paths.
  Timer? _touchLongPress;
  int? _touchPointer, _pinchPointer;
  Point<int>? _touchCell;
  Offset _touchOrigin = Offset.zero,
      _touchLast = Offset.zero,
      _pinchOrigin = Offset.zero;
  bool _touchSelecting = false, _touchScrolling = false;
  double _touchScrollCarry = 0, _pinchBaseSize = 0;
  double? _pinchDistance;
  // Free selection (long press): the pressed cell is the anchor. The
  // selection it produces before the finger moves is the base pair below;
  // the finger lifting on exactly that base is a blank-area long press (the
  // paste menu), anything wider is a selection (the copy menu). Comparing
  // the pair instead of the cell keeps a wide (CJK) glyph, whose base spans
  // two cells, on the paste side.
  Point<int>? _touchBaseStart, _touchBaseEnd;
  // Handle drag of a finished selection: the dragged end follows the finger
  // while the other end (_touchHandleFixed) stays. True while the start
  // handle is the dragged one, false for the end handle, null when no
  // handle is held; the offset maps the finger back to the handle's cell.
  bool? _touchHandleStart;
  Point<int>? _touchHandleFixed;
  Offset? _touchHandleOffset;
  // Touch shell: the view itself asked for its focus (a tap, a tab switch of
  // the workbench, the search closing) and the gain that follows is wanted.
  // Any other gain — the framework handing the focus back to the last
  // focused node when a menu, a dialog or the download-location picker
  // over the workbench closes — is refused in _focusChanged: operating the
  // SFTP panel or a dialog never returns the focus or the soft keyboard to
  // the terminal. The keyboard itself is raised by the plain tap only
  // (_showTouchKeyboard), never by a focus gain. Cleared once the request
  // was served, or in the microtask after it when nothing came of it.
  bool _touchFocusWanted = false;

  /// Android: the drag crossed a full-screen program the local terminal
  /// cannot scroll; when it ends, the tmux copy-mode route is offered once.
  bool _touchTmuxOffer = false;

  /// Android: wheel route for a mouse-reporting screen (tmux with `mouse
  /// on`, or a TUI that asked for the mouse). The drag becomes wheel events
  /// the program scrolls by itself — copy-mode cannot move a full-screen
  /// program, and the local scrollback has nothing of a pane tmux redraws.
  /// One event per [touchWheelLines] lines of finger travel (the usual
  /// three-line step of mouse-aware programs). A program that ignores wheel
  /// events gets PgUp/PgDn instead: a swipe whose wheel produced no output
  /// is a miss, two misses in a row switch the route for the rest of this
  /// mouse-reporting episode, and a single answered wheel proves the route
  /// for good. The probe is settled when the next swipe begins, so a slow
  /// link's answer still counts.
  static const touchWheelLines = 3, touchPageLines = 8;
  bool _touchWheelProven = false, _touchWheelDead = false;
  int _touchWheelMisses = 0;
  int? _touchWheelProbe;
  int _touchWheelCarry = 0;
  (bool, bool)? _touchWheelScreen;

  /// Shared tmux history request state of this terminal: the desktop rail and
  /// the Android touch drag use the same single outstanding request.
  late TmuxHistoryTracker _tmuxHistory;
  Size _cell = const Size(9, 20);
  static const _empty = TextEditingValue(
    text: '\u200b',
    selection: TextSelection.collapsed(offset: 1),
  );
  final _ime = TerminalImeBuffer();
  TextEditingValue get _editing => _ime.value;

  double get _zoom => c.fontZoom;
  set _zoom(double value) {
    c.fontZoom = value;
  }

  String? _shownOperationError;
  rust.KeyboardInput? _pendingTextKey;
  // Recovery for characters the platform text path dropped (Windows TSF can
  // skip updateEditingValue for the first key after toggling Caps Lock):
  // without a fallback the pending key would be silently overwritten by the
  // next press. The late-update strip keeps delivery exactly-once.
  Timer? _pendingTextTimer;
  int _pendingTextSetMs = 0;
  String? _flushedDirectText;
  int _flushedDirectMs = 0;
  int _inputSeq = 0;
  static const _flushStripWindowMs = 400;

  /// When the last non-printing key (End/Home/arrows/PgUp/PgDn/F-keys) went
  /// out, null when none is recent. Windows can turn such a key's WM_CHAR into
  /// a text commit on the IME connection after the handled key event — End
  /// arriving as a typed U+00FF — so [updateEditingValue] strips a lone
  /// character committed within [_nonPrintingEchoWindowMs] of it, with no
  /// printable key pending and nothing composing (see [_key]).
  int? _nonPrintingKeyMs;
  static const _nonPrintingEchoWindowMs = 400;
  @visibleForTesting
  static Duration pendingFlushDelay = const Duration(milliseconds: 150);

  /// Metadata-only input diagnostics gate (HSPTERM_INPUT_TRACE=1). Never
  /// records characters, only phases/modifier bits/sequence numbers.
  @visibleForTesting
  static bool traceInput = Platform.environment['HSPTERM_INPUT_TRACE'] == '1';
  @visibleForTesting
  static int Function() debugNowMs = () =>
      DateTime.now().millisecondsSinceEpoch;
  TerminalController get c => widget.controller;

  /// Grid cell size in logical pixels; tests use it to aim pointer events.
  @visibleForTesting
  Size get cellSize => _cell;

  void _traceInput(String phase, {int? kind}) {
    if (!traceInput) return;
    AppRunLog.instance.event(
      AppLogEvent.inputTrace,
      terminal: c.id,
      count: ++_inputSeq,
      fields: {'result': phase, 'kind': ?kind},
    );
  }

  /// Sends a still-pending printable key straight to the terminal because the
  /// platform text path never delivered it. Arms a one-shot strip marker so a
  /// late updateEditingValue for the same character is deduplicated.
  void _deliverPendingDirect(rust.KeyboardInput input, String reason) {
    _pendingTextKey = null;
    _pendingTextTimer?.cancel();
    _pendingTextTimer = null;
    _flushedDirectText = input.text;
    _flushedDirectMs = debugNowMs();
    _traceInput('direct-$reason');
    _snapToBottomForInput();
    _run(c.key(input));
  }

  /// Flushes a stale pending key before a new one replaces it. The minimum
  /// age keeps IME composition starts (which arrive within a frame) the owner
  /// of their key; a dropped WM_CHAR never arrives at any age.
  void _flushStalePendingTextKey() {
    final stale = _pendingTextKey;
    if (stale == null || _ime.composing) return;
    if (debugNowMs() - _pendingTextSetMs < 30) return;
    _deliverPendingDirect(stale, 'stale');
  }

  void _onPendingTextTimer() {
    _pendingTextTimer = null;
    final pending = _pendingTextKey;
    if (pending == null) return;
    _deliverPendingDirect(pending, 'timer');
    _syncSuggestions();
  }

  void _cancelPendingTextKey() {
    if (_pendingTextKey != null) _traceInput('reset');
    _pendingTextKey = null;
    _pendingTextTimer?.cancel();
    _pendingTextTimer = null;
    _flushedDirectText = null;
    _nonPrintingKeyMs = null;
  }

  TerminalTypography get _typography =>
      (widget.typography ?? TerminalTypography(size: widget.fontSize)).copyWith(
        size: ((widget.typography?.size ?? widget.fontSize) + _zoom).clamp(
          9,
          36,
        ),
      );

  /// The workbench focuses this terminal (a tab switch, a new session):
  /// on the touch shell the gain is wanted but raises no keyboard; only
  /// the plain tap does (see [_showTouchKeyboard]).
  void focusTerminal() => _requestFocus();

  /// Asks for the view's focus. Touch shell: the request marks the next
  /// gain as wanted (see [_touchFocusWanted]); the mark is dropped in the
  /// microtask after the request, once the focus manager applied it (the
  /// node already had the focus and nothing came of the request).
  void _requestFocus() {
    if (!_touch) {
      _focus.requestFocus();
      return;
    }
    _touchFocusWanted = true;
    _focus.requestFocus();
    scheduleMicrotask(() => _touchFocusWanted = false);
  }

  Map<String, int> get debugCacheStats => {
    "paints": _cache.paints,
    "row_builds": _cache.rowBuilds,
    "glyphs": _cache.glyphCount,
    "row_pictures": _cache.rowCount,
  };
  void _run(Future<void> future) => unawaited(future.catchError(c.report));

  /// Every input path assumes the user is typing at the live prompt, so a
  /// view scrolled back into history snaps to the bottom with exactly the
  /// semantics of the回底 button. Scrollback navigation, wheel paging, page
  /// keys and suggestion navigation never call this. A tmux read-only viewer
  /// never snaps: the controller interceptor may swallow the input, and a
  /// read-only attach ignores it remotely anyway.
  void _snapToBottomForInput() {
    final f = c.metadata;
    if (f == null ||
        f.displayOffset == 0 ||
        f.alternateScreen ||
        !c.connected) {
      return;
    }
    if (c.tmuxReadonly == true) return;
    _run(c.seek(f.historyLines));
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _focus.addListener(_focusChanged);
    _searchFocus.onKeyEvent = (node, event) {
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.escape) {
        hideSearch();
        return KeyEventResult.handled;
      }
      if (event is KeyDownEvent &&
          event.logicalKey == LogicalKeyboardKey.enter) {
        _run(
          c.navigateSearch(HardwareKeyboard.instance.isShiftPressed ? -1 : 1),
        );
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    };
    c.addListener(_changed);
    c.touchShiftEnterLf = _touch;
    _tmuxHistory = TmuxHistoryTracker(c);
    c.touchTmux.tracker = _tmuxHistory;
    _suggestions = TerminalSuggestionsController(c);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _tickerVisible = TickerMode.valuesOf(context).enabled;
    _visibility();
  }

  @override
  void didUpdateWidget(TerminalView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != c) {
      _reportedConnectedPaint = false;
      oldWidget.controller.composing = false;
      oldWidget.controller.removeListener(_changed);
      _suggestions.dispose();
      _suggestions = TerminalSuggestionsController(c);
      c.touchShiftEnterLf = _touch;
      c.addListener(_changed);
      _cache.clear();
      _cancelPendingTextKey();
      // A drag begun on the previous controller ends with it.
      _anchor = null;
      _anchorLine = null;
      _dragPointer = null;
      _stopDragScroll();
      oldWidget.controller.touchTmux.tracker = null;
      _tmuxHistory.dispose();
      _tmuxHistory = TmuxHistoryTracker(c);
      c.touchTmux.tracker = _tmuxHistory;
      _touchReset();
      _ime.reset();
      c.composing = false;
      _preedit.value = '';
      _connection?.setEditingState(_empty);
      _visibility();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Desktop focus loss reports `inactive`: the window is still on screen,
    // so the terminal keeps rendering (2026-11-06 feedback — a blank pane on
    // blur looked broken). Only genuinely hidden states stop painting.
    _active =
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    _visibility();
  }

  void _visibility() {
    _run(c.setVisible(_active && _tickerVisible));
    _changed();
  }

  void _syncSuggestions() {
    final f = c.metadata;
    // A tmux client lives in tmux's own alternate screen with mouse
    // reporting on for the whole attachment; there the private Readline
    // proof (Rust) alone decides, exactly as it does in a plain shell.
    final tmux = c.tmuxReadonly != null;
    _suggestions.setWanted(
      _focus.hasFocus &&
          _active &&
          _tickerVisible &&
          c.visible &&
          c.connected &&
          !_searchOpen &&
          _pendingTextKey == null &&
          !(_editing.composing.isValid && !_editing.composing.isCollapsed) &&
          f != null &&
          f.displayOffset == 0 &&
          (tmux || !f.alternateScreen) &&
          (tmux || !f.mouseReporting),
    );
  }

  /// Round-12 candidate delete from the overlay row button.
  Future<void> _deleteSuggestion(int index, String ticket) async {
    final deleted = await _suggestions.deleteCandidate(index);
    if (!mounted || !deleted) return;
    showAppNotice(context, '已删除该历史记录', level: AppNoticeLevel.success);
  }

  Future<void> _chooseSuggestion(
    bool execute, {
    int? index,
    String? ticket,
  }) async {
    final result = await _suggestions.choose(
      execute: execute,
      index: index,
      expectedTicket: ticket,
    );
    if (!mounted || result == 'Applied') return;
    showAppNotice(
      context,
      result == 'Unavailable'
          ? '普通Shell输入状态已改变，未发送候选。请继续正常输入。'
          : '候选提交结果未确认，请检查终端；未自动重试。',
      level: AppNoticeLevel.warning,
    );
  }

  void _changed() {
    // Hidden terminals keep their protocol grid/history in the controller,
    // not native Paragraph/Picture caches. The controller repaint listener
    // rebuilds these from the same cells when visibility returns. Desktop
    // focus loss is still visible and must never take this path.
    if (!c.visible) _cache.clear();
    // A frame that moved the viewport under a held drag selection (wheel,
    // edge auto-scroll, scrollbar) re-applies the focus at the pointer.
    _syncDragSelection();
    if (c.error == null) _shownOperationError = null;
    if (c.connected && c.error != null && c.error != _shownOperationError) {
      final message = c.error!;
      _shownOperationError = message;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !c.connected || c.error != message) return;
        showAppNotice(context, message, level: AppNoticeLevel.error);
        c.dismissError(message);
        _shownOperationError = null;
      });
    }
    _syncSuggestions();
    _hoverLink.value = null;
    final f = c.metadata;
    if (_touch && f != null) {
      // Another program took the screen, or this one turned the mouse off:
      // what was learned about the wheel route no longer holds.
      final screen = (f.mouseReporting, f.alternateScreen);
      if (_touchWheelScreen case final known?) {
        if (known != screen) _touchWheelReset();
      }
      _touchWheelScreen = screen;
    }
    final animate =
        c.visible &&
        _focus.hasFocus &&
        f != null &&
        f.cursorVisible &&
        f.cursorBlink &&
        f.cursorRow >= 0 &&
        f.cursorRow < f.rows;
    if (animate && _blinkTimer == null) {
      _blinkTimer = Timer.periodic(
        const Duration(milliseconds: 600),
        (_) => _blink.value = !_blink.value,
      );
    }
    if (!animate) {
      _blinkTimer?.cancel();
      _blinkTimer = null;
      _blink.value = true;
    }
    _syncImeGeometry(f);
  }

  /// Reports the terminal caret to the platform IME. The composing rect is the
  /// one Windows uses to place the candidate window: anchor it on the line
  /// below the cursor so candidates appear under the composed text. The caret
  /// rect stays for the macOS accent menu.
  void _syncImeGeometry(rust.RenderFrame? f) {
    if (!(_connection?.attached ?? false)) return;
    final box = context.findRenderObject();
    // A frame may still find the state mounted while its render object was
    // already taken out of the tree (the pane is being swapped); reporting
    // its transform then would only trip the framework's assertion.
    if (box is! RenderBox || !box.hasSize || !box.attached) return;
    _connection!.setEditableSizeAndTransform(
      box.size,
      box.getTransformTo(null),
    );
    if (f == null) return;
    final row = f.cursorRow.clamp(0, f.rows - 1);
    _connection!.setCaretRect(
      Rect.fromLTWH(
        f.cursorColumn * _cell.width,
        row * _cell.height,
        _cell.width,
        _cell.height,
      ),
    );
    _connection!.setComposingRect(
      Rect.fromLTWH(
        f.cursorColumn * _cell.width,
        (row + 1) * _cell.height,
        _cell.width,
        _cell.height,
      ),
    );
  }

  void _focusChanged() {
    if (_focus.hasFocus) {
      // Touch shell: the focus came back on its own — the framework returns
      // it to the last focused node when the route of a menu, a dialog or
      // the download-location picker closes over the workbench, and a
      // MenuAnchor requests it for its anchor on close. Neither may bring
      // the focus or the keyboard back to the terminal: refuse it, and
      // drop the terminal from the scope's history so the next close lands
      // nowhere either. A descendant taking the focus (the search field)
      // leaves this node's connection as it was.
      if (_touch && !_touchFocusWanted && _focus.hasPrimaryFocus) {
        _focus.unfocus();
        return;
      }
      _touchFocusWanted = false;
      _ime.reset();
      c.composing = false;
      _preedit.value = '';
      _connection = TextInput.attach(
        this,
        // Plain text, never a password declaration: see terminalInputConfiguration.
        terminalInputConfiguration(viewId: View.of(context).viewId),
      );
      _connection!.setEditingState(_editing);
      // Android: the system back key can hide the IME while this connection
      // stays open, and the selection menu re-focuses the view when it
      // closes. A focus gain therefore never raises the keyboard on the
      // touch shell; only the plain tap does (_showTouchKeyboard). Desktop
      // requests the IME with the focus, as before.
      if (!_touch) _connection!.show();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && (_connection?.attached ?? false)) {
          _syncImeGeometry(c.metadata);
        }
      });
    } else {
      _connection?.close();
      _connection = null;
      c.composing = false;
      _preedit.value = '';
      // A keystroke pending only its platform delivery is stale once focus
      // leaves; recovering it later would type into an unfocused terminal.
      _cancelPendingTextKey();
      // Likewise a sticky touch-keybar modifier must not outlive the focus
      // it was armed under.
      c.touchModifierBits = 0;
    }
    final id = c.id;
    if (id != null && c.connected) _run(c.focus(_focus.hasFocus));
    _changed();
    if (mounted) setState(() {});
  }

  int get _mods =>
      (HardwareKeyboard.instance.isShiftPressed ? 1 : 0) |
      (HardwareKeyboard.instance.isAltPressed ? 2 : 0) |
      (HardwareKeyboard.instance.isControlPressed ? 4 : 0) |
      (HardwareKeyboard.instance.isMetaPressed ? 8 : 0) |
      (HardwareKeyboard.instance.lockModesEnabled.contains(
            KeyboardLockMode.capsLock,
          )
          ? 64
          : 0) |
      (HardwareKeyboard.instance.lockModesEnabled.contains(
            KeyboardLockMode.numLock,
          )
          ? 128
          : 0);
  static final _keys = <LogicalKeyboardKey, String>{
    LogicalKeyboardKey.shiftLeft: 'ShiftLeft',
    LogicalKeyboardKey.controlLeft: 'ControlLeft',
    LogicalKeyboardKey.altLeft: 'AltLeft',
    LogicalKeyboardKey.metaLeft: 'MetaLeft',
    LogicalKeyboardKey.shiftRight: 'ShiftRight',
    LogicalKeyboardKey.controlRight: 'ControlRight',
    LogicalKeyboardKey.altRight: 'AltRight',
    LogicalKeyboardKey.metaRight: 'MetaRight',
    LogicalKeyboardKey.capsLock: 'CapsLock',
    LogicalKeyboardKey.numLock: 'NumLock',
    LogicalKeyboardKey.scrollLock: 'ScrollLock',
    LogicalKeyboardKey.enter: 'Enter',
    LogicalKeyboardKey.numpadEnter: 'Enter',
    LogicalKeyboardKey.tab: 'Tab',
    LogicalKeyboardKey.escape: 'Escape',
    LogicalKeyboardKey.backspace: 'Backspace',
    LogicalKeyboardKey.delete: 'Delete',
    LogicalKeyboardKey.insert: 'Insert',
    LogicalKeyboardKey.arrowUp: 'ArrowUp',
    LogicalKeyboardKey.arrowDown: 'ArrowDown',
    LogicalKeyboardKey.arrowLeft: 'ArrowLeft',
    LogicalKeyboardKey.arrowRight: 'ArrowRight',
    LogicalKeyboardKey.home: 'Home',
    LogicalKeyboardKey.end: 'End',
    LogicalKeyboardKey.pageUp: 'PageUp',
    LogicalKeyboardKey.pageDown: 'PageDown',
    LogicalKeyboardKey.f1: 'F1',
    LogicalKeyboardKey.f2: 'F2',
    LogicalKeyboardKey.f3: 'F3',
    LogicalKeyboardKey.f4: 'F4',
    LogicalKeyboardKey.f5: 'F5',
    LogicalKeyboardKey.f6: 'F6',
    LogicalKeyboardKey.f7: 'F7',
    LogicalKeyboardKey.f8: 'F8',
    LogicalKeyboardKey.f9: 'F9',
    LogicalKeyboardKey.f10: 'F10',
    LogicalKeyboardKey.f11: 'F11',
    LogicalKeyboardKey.f12: 'F12',
  };
  bool _isModifier(LogicalKeyboardKey key) => {
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
  }.contains(key);

  /// Plain caret-only movement (arrows/Home/End, no modifiers) never edits
  /// the remote Readline line, so the candidate prefix is still exact and the
  /// native proof survives it. Hiding here could never be undone: no input
  /// revision changes, so no reload would bring the box back.
  bool _caretOnlyKey(LogicalKeyboardKey key, int mods) =>
      mods == 0 &&
      (key == LogicalKeyboardKey.arrowLeft ||
          key == LogicalKeyboardKey.arrowRight ||
          key == LogicalKeyboardKey.home ||
          key == LogicalKeyboardKey.end);
  KeyEventResult _key(FocusNode node, KeyEvent event) {
    final mods = _mods, down = event is! KeyUpEvent, key = event.logicalKey;
    if (down && !_isModifier(key) && key != LogicalKeyboardKey.escape) {
      _suppressPassiveMouse = false;
    }
    // Any fresh press first recovers a character the platform dropped, so a
    // following Enter/Backspace cannot overtake it.
    if (event is KeyDownEvent) _flushStalePendingTextKey();
    final composing =
        _editing.composing.isValid && !_editing.composing.isCollapsed;
    final local = ApplicationKeyScope.terminal(
      context,
      event,
      composing: composing,
    );
    if (local != KeyEventResult.ignored) {
      if (event is KeyUpEvent) _suggestionOwned.remove(event.physicalKey);
      return local;
    }
    if (event is KeyUpEvent && _suggestionOwned.remove(event.physicalKey)) {
      return KeyEventResult.handled;
    }
    if (event is KeyRepeatEvent &&
        _suggestionOwned.contains(event.physicalKey)) {
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent) _suggestionOwned.remove(event.physicalKey);
    final suggestionKeys =
        !composing &&
        mods == 0 &&
        _suggestions.showing &&
        {
          LogicalKeyboardKey.arrowUp,
          LogicalKeyboardKey.arrowDown,
          LogicalKeyboardKey.enter,
          LogicalKeyboardKey.numpadEnter,
          LogicalKeyboardKey.tab,
          LogicalKeyboardKey.escape,
        }.contains(key);
    // Enter/Tab keep their normal shell meaning (submit / readline completion)
    // while no candidate is explicitly selected; only arrows/Esc own the box.
    final commitKey =
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.tab;
    if (suggestionKeys && (!commitKey || _suggestions.selected >= 0)) {
      if (down) {
        ApplicationKeyScope.claim(context, event);
        _suggestionOwned.add(event.physicalKey);
        if (key == LogicalKeyboardKey.arrowUp) {
          _suggestions.move(-1);
        } else if (key == LogicalKeyboardKey.arrowDown) {
          _suggestions.move(1);
        } else if (key == LogicalKeyboardKey.escape) {
          _suggestions.dismiss();
        } else {
          _run(_chooseSuggestion(key != LogicalKeyboardKey.tab));
        }
      }
      return KeyEventResult.handled;
    }
    if (down && !_isModifier(key) && !_caretOnlyKey(key, mods)) {
      _suggestions.inputChanged();
    }
    if (composing && mods & 6 == 0) return KeyEventResult.ignored;
    if (!composing &&
        widget.onPasteImage != null &&
        c.imagePasteBinding.matches(event)) {
      if (event is KeyDownEvent) {
        ApplicationKeyScope.claim(context, event);
        _run(widget.onPasteImage!());
      }
      return KeyEventResult.handled;
    }
    // Desktop copy/paste shortcuts. The touch shell has exactly two local
    // entries — the long-press selection menu and the blank-area long-press
    // paste menu — so with a hardware keyboard these combinations keep
    // travelling to the remote as typed instead of copying behind the
    // user's back (Ctrl+C stays the interrupt it is in a terminal).
    if (!_touch &&
        (mods & 4 != 0 &&
                mods & 1 != 0 &&
                (key == LogicalKeyboardKey.keyC ||
                    key == LogicalKeyboardKey.keyV) ||
            mods & 1 != 0 && key == LogicalKeyboardKey.insert)) {
      if (down) {
        if (key == LogicalKeyboardKey.keyC) {
          _run(copy());
        } else {
          _run(paste());
        }
      }
      return KeyEventResult.handled;
    }
    if (!_touch &&
        mods & 63 == 4 &&
        key == LogicalKeyboardKey.keyC &&
        c.selectedText().isNotEmpty) {
      if (down) _run(copy());
      return KeyEventResult.handled;
    }
    if (mods & 63 == 1 &&
        (key == LogicalKeyboardKey.pageUp ||
            key == LogicalKeyboardKey.pageDown)) {
      if (down && c.id != null) {
        _run(
          c.scroll(
            (key == LogicalKeyboardKey.pageUp ? 1 : -1) *
                (c.metadata?.rows ?? 24),
          ),
        );
      }
      return KeyEventResult.handled;
    }
    if (down &&
        !composing &&
        (key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter)) {
      _ime.reset();
      _connection?.setEditingState(_empty);
    }
    final special = _keys[key];
    if (down && key == LogicalKeyboardKey.escape) {
      // Interrupts can leave the remote app briefly accepting plain input
      // before its mouse modes are reset. Do not interleave unsolicited SGR
      // hover reports with Escape; a fresh intentional action restores them.
      _suppressPassiveMouse = true;
    }
    final label = key.keyLabel.toLowerCase();
    if (special == null && label.runes.length != 1) {
      return KeyEventResult.ignored;
    }
    if (special == null && mods & 14 == 0 && down) {
      // A printable key owns the next text commit itself; any echo window
      // of an earlier navigation key is over.
      _nonPrintingKeyMs = null;
      _pendingTextKey = rust.KeyboardInput(
        key: label,
        text: event.character ?? (key == LogicalKeyboardKey.space ? ' ' : null),
        modifiers: mods,
        kind: event is KeyRepeatEvent ? 1 : 0,
        shifted: event.character,
        base: label,
      );
      _pendingTextSetMs = debugNowMs();
      _pendingTextTimer?.cancel();
      _pendingTextTimer = Timer(pendingFlushDelay, _onPendingTextTimer);
      _traceInput('set', kind: mods);
      _syncSuggestions();
      return key == LogicalKeyboardKey.space
          ? KeyEventResult.skipRemainingHandlers
          : KeyEventResult.ignored;
    }
    if (_isModifier(key) && event is KeyDownEvent) {
      final target = c, id = c.id, generation = c.generation;
      ApplicationKeyScope.forwardedModifier(context, event, (release) {
        if (!target.connected ||
            target.id != id ||
            target.generation != generation) {
          return;
        }
        unawaited(
          target
              .key(rust.KeyboardInput(key: special!, modifiers: _mods, kind: 2))
              .catchError(target.report),
        );
      });
    }
    // The main key path snaps for real input only: no key-up (kind 2) and
    // no bare modifier press/release.
    if (event is! KeyUpEvent && !_isModifier(key)) _snapToBottomForInput();
    final printing = special == null;
    if (!printing && event is! KeyUpEvent && !_isModifier(key)) {
      _nonPrintingKeyMs = debugNowMs();
    }
    // A non-printing key carries no text. The Windows embedder attaches a
    // WM_CHAR character to navigation keys (End arrives as U+00FF), and it
    // must never travel as typed input: only the key's own sequence
    // (\x1b[F, \x1bOF, ...) does. The encoder ignores text for these keys
    // except under kitty's associated-text reporting, where the bogus
    // character would be relayed verbatim.
    final text = printing ? event.character : null;
    _run(
      c.key(
        rust.KeyboardInput(
          key: special ?? label,
          text: text,
          modifiers: mods,
          kind: event is KeyUpEvent
              ? 2
              : event is KeyRepeatEvent
              ? 1
              : 0,
          shifted: text,
          base: printing && label.runes.length == 1 ? label : null,
        ),
      ),
    );
    return KeyEventResult.handled;
  }

  Future<void> copy() async {
    final text = await c.selectionText();
    if (text.isNotEmpty) await Clipboard.setData(ClipboardData(text: text));
  }

  void _copySelectionIfWanted() {
    if (!c.copyOnSelection) return;
    _run(() async {
      final text = await c.selectionText();
      if (text.isEmpty || text.trim().isEmpty) return;
      await Clipboard.setData(ClipboardData(text: text));
    }());
  }

  Future<void> paste() async {
    final source = c, id = c.id, generation = c.generation;
    bool current() =>
        mounted &&
        identical(source, c) &&
        source.id == id &&
        source.generation == generation &&
        source.connected;
    if (id == null || !current()) return;
    // File clipboard (Windows CF_HDROP / Linux text/uri-list) outranks text:
    // a file-manager copy usually also advertises the URIs as plain text, and
    // the user expects the upload, not pasting a URI string. A quiet false
    // falls back to the text/image chain unchanged.
    final files = widget.onPasteFiles;
    if (files != null && await files()) return;
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!current()) return;
    final text = data?.text;
    if (text == null || text.isEmpty) {
      await widget.onPasteImage?.call();
      return;
    }
    final result = await source.paste(text, false);
    if (!result.needsConfirmation && current()) _snapToBottomForInput();
    if (!mounted || !result.needsConfirmation || !current()) return;
    final confirmed = await showAppDialog<String>(
      context: context,
      builder: (_) => TerminalPastePreview(
        text: text,
        target: source.connectionLabel,
        lines: result.lines,
        bytes: result.bytes,
      ),
    );
    if (confirmed != null && current()) {
      await source.paste(confirmed, true);
      _snapToBottomForInput();
    }
  }

  Point<int> _point(Offset position) => Point(
    (position.dx / _cell.width).floor().clamp(
      0,
      (c.metadata?.columns ?? 80) - 1,
    ),
    (position.dy / _cell.height).floor().clamp(0, (c.metadata?.rows ?? 24) - 1),
  );
  bool get _pressCurrent =>
      identical(_pressSource, c) &&
      _pressId == c.id &&
      _pressGeneration == c.generation;
  bool get _capture =>
      c.metadata?.mouseReporting == true && _mods & 1 == 0 && c.connected;
  void _mouse(Offset position, int action, int button) {
    if (action == 0 || action == 3 || action == 4) {
      _suppressPassiveMouse = false;
    }
    if (_suppressPassiveMouse && action == 2 && button == 3) return;
    final id = c.id;
    final p = _point(position);
    if (id != null && c.connected) {
      _run(
        c.mouse(
          p.x,
          p.y,
          action,
          button,
          _remoteDrag ? (_dragMouseModifiers ?? _mods) : _mods,
        ),
      );
    }
  }

  /// Remote mouse forwarding only while the capture is credible: with the
  /// plain-shell proof ready, leftover TUI mouse mode gets no events. The
  /// touch shell forwards no presses here — a mouse-reporting program and
  /// the tmux viewer get the same local gestures as a plain shell (long-press
  /// selection, tap for the keyboard); a drag goes through the wheel route
  /// of [_touchWheel] instead, the only pointer input it ever sends.
  bool get _forwardRemoteMouse => !_touch && _capture && !c.shellInputReady;

  /// Anchor cell of the active local drag in the current viewport. The
  /// anchor keeps its column and its content line; the row is negative or
  /// past the last one once the viewport paged beyond it, which the painter
  /// and the copy treat as "the selection reaches the edge".
  Point<int> _anchorCell() {
    final anchor = _anchor!, line = _anchorLine;
    return line == null || _touch
        ? anchor
        : Point(anchor.x, c.viewportRow(line));
  }

  /// A viewport change under an active local drag — a wheel notch, the
  /// drag-to-edge auto-scroll, a scrollbar drag or output that scrolls the
  /// view — re-applies the selection: the anchor stays on its content line
  /// and the focus returns to the pointer's row, so paging with the button
  /// held extends the selection exactly as moving the pointer would. The
  /// controller has already moved a finished selection the same way.
  void _syncDragSelection() {
    final pointer = _dragPointer, line = _anchorLine;
    if (_anchor == null ||
        line == null ||
        pointer == null ||
        _button != 0 ||
        _remoteDrag ||
        _touch) {
      return;
    }
    final first = c.contentLine(0);
    if (first == _dragFirst) return;
    _dragFirst = first;
    c.select(Point(_anchor!.x, c.viewportRow(line)), _point(pointer));
    // Paging turned the press into a drag as soon as it selected something;
    // a press whose anchor and pointer row still coincide stays a click.
    if (c.selectionStart != c.selectionEnd) _pressMoved = true;
  }

  /// Drag-to-edge auto-scroll of a local desktop selection: with the button
  /// held and the pointer in the outer half of the first or last row, or
  /// beyond the grid, the history pages one line per tick toward that edge
  /// and the selection follows through [_syncDragSelection]. Nothing starts
  /// while that edge is already at the end of the history, and a mirrored
  /// remote drag or the touch shell never gets here (the program owns its
  /// own scrolling; touch drags scroll through [_scrollLines]).
  void _edgeAutoScroll(Offset local) {
    final frame = c.metadata;
    var direction = 0;
    if (frame != null && !_remoteDrag && !_touch) {
      if (local.dy < _cell.height / 2) {
        direction = 1;
      } else if (local.dy > (frame.rows - 0.5) * _cell.height) {
        direction = -1;
      }
      if (!_canScroll(frame, direction)) direction = 0;
    }
    if (direction == _dragScrollDirection) return;
    _dragScroll?.cancel();
    _dragScroll = null;
    _dragScrollDirection = direction;
    if (direction == 0) return;
    _dragScroll = Timer.periodic(_dragScrollInterval, (_) {
      final frame = c.metadata;
      if (_anchor == null ||
          _anchorLine == null ||
          _button != 0 ||
          _remoteDrag ||
          frame == null ||
          c.id == null) {
        _stopDragScroll();
        return;
      }
      if (!_canScroll(frame, _dragScrollDirection)) return;
      _run(c.scroll(_dragScrollDirection));
    });
  }

  /// True when the viewport can still move toward [direction] (1 = into the
  /// history, -1 = toward the live screen).
  static bool _canScroll(rust.RenderFrame frame, int direction) => direction > 0
      ? frame.displayOffset < frame.historyLines
      : direction < 0 && frame.displayOffset > 0;

  void _stopDragScroll() {
    _dragScroll?.cancel();
    _dragScroll = null;
    _dragScrollDirection = 0;
  }

  /// Local caret navigation and the tmux inner application's mouse routing.
  void _clickToCursor(Point<int> cell, {bool mouseForwarded = false}) {
    final frame = c.metadata;
    if (frame == null ||
        !c.connected ||
        c.id == null ||
        frame.displayOffset != 0 ||
        c.composing) {
      return;
    }
    if (c.tmuxReadonly != null) {
      // A tmux pane click may resolve to the inner application's mouse: only
      // an already forwarded press covers that, and on the touch shell no
      // press ever is, so a tap there stays on the keyboard route.
      _run(
        c.clickTmuxCursor(
          frame,
          cell,
          mouseForwarded: mouseForwarded || _touch,
        ),
      );
      return;
    }
    // Alternate-screen TUIs, hidden carets and mouse-reporting programs get
    // no synthetic keys; a visible caret on the primary screen can still be
    // a line editor's input line, which moveCaret verifies before sending.
    if (frame.mouseReporting || frame.alternateScreen || !frame.cursorVisible) {
      return;
    }
    _run(c.moveCaret(frame, cell));
  }

  /// Android touch gestures (stage 2): single-finger drag scrolls history,
  /// long press starts a free selection whose handles can be dragged, a
  /// finger lifting on a bare long press opens the paste menu, two fingers
  /// pinch to zoom the font. No press, drag or release reaches the remote as
  /// a mouse event, whatever the remote program negotiated. The single
  /// exception is the drag on a mouse-reporting screen, which becomes wheel
  /// events so the program scrolls itself (see [_touchWheel]). Desktop never
  /// enters these paths.
  bool get _touch => touchShell;
  bool _touchEvent(PointerEvent event) =>
      _touch && event.kind == PointerDeviceKind.touch;

  /// One history line per cell height of finger travel, routed exactly like
  /// a wheel notch on the local scrollback. A mouse-reporting program gets
  /// the drag as wheel events instead (the one exception to "nothing reaches
  /// the remote as a mouse": it is the only way a tmux pane's own program
  /// scrolls); every other screen scrolls locally.
  void _scrollLines(Offset local, int lines) {
    if (lines == 0 || c.id == null) return;
    if (_touch && _touchTmuxScroll(local, lines)) return;
    _run(c.scroll(lines));
  }

  /// Android: a screen the local terminal cannot scroll — a full-screen
  /// program (tmux, any TUI), or a writable pane of an attached tmux session
  /// with no local history of its own (an inline TUI inside tmux) — leaves
  /// nothing for a drag to move. The lines go to the history tmux keeps
  /// instead: the guarded view request of a session the app attached, or
  /// copy-mode keys once the user confirmed this screen is tmux (see
  /// TouchTmuxScroll). A route the user confirmed holds whatever screen the
  /// pane shows now. True when the lines were consumed there. The local
  /// scroll serves every other screen, desktop included.
  ///
  /// A mouse-reporting screen comes first: its program wants the wheel and
  /// copy-mode cannot move it, so the drag is sent as wheel events
  /// ([_touchWheel]); without mouse reporting the copy-mode routes below
  /// stay as they were.
  bool _touchTmuxScroll(Offset local, int lines) {
    final frame = c.metadata;
    if (frame == null) return false;
    final tmux = c.touchTmux;
    final attached = c.tmuxReadonly;
    final confirmed = tmux.prefix != null || tmux.pending;
    final unscrollable =
        frame.alternateScreen || (attached == false && frame.historyLines == 0);
    if (frame.mouseReporting &&
        attached != true &&
        (unscrollable || attached != null || confirmed)) {
      // A mouse-reporting screen tmux certainly owns, or a full-screen one,
      // scrolls itself: tmux passes the wheel to the pane's program or pages
      // its own history, and a TUI outside tmux scrolls by its own rules.
      // The local scroll stays for a primary screen with local history and
      // no tmux known (nothing says the wheel would be answered). A
      // read-only viewer can neither scroll nor be sent input: nothing is.
      _touchWheel(local, lines, frame);
      return true;
    }
    if (!frame.mouseReporting) _touchWheelReset();
    if (!confirmed && !unscrollable) return false;
    if (tmux.drag(lines)) return true;
    // An attached session on the primary screen keeps its local history
    // when nothing was proven: only a full-screen program leaves nothing.
    if (attached != null && !frame.alternateScreen) return false;
    // Keys are the remaining route; a dialog mid-gesture would cancel it,
    // so the question waits for the finger to lift.
    _touchTmuxOffer = true;
    return true;
  }

  /// Asks once per full-screen episode whether this is tmux and which prefix
  /// it uses. The answer holds until another program takes the screen. From
  /// the long-press menu ([asked]) the question is put again — also for a
  /// program that keeps the primary screen — whatever was answered before.
  Future<void> _offerTouchTmuxScroll({bool asked = false}) async {
    final tmux = c.touchTmux;
    if (!asked && (tmux.offered || tmux.prefix != null) || !mounted) return;
    tmux.offered = true;
    final source = c, id = c.id, generation = c.generation;
    final prefix = await showAppDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('拖动滚动 tmux 历史'),
        content: const Text(
          '当前屏幕在终端本地没有可滚动的历史。'
          '如果这是 tmux 会话，拖动时会用 tmux 复制模式滚动：'
          '向 tmux 发送「前缀 + [」进入复制模式，再用 Ctrl+↑ / Ctrl+↓ 逐行滚动。'
          '拖回底部或下一次输入前自动退出复制模式。请选择该 tmux 的前缀键；'
          '不是 tmux 请选“不滚动”，这些按键对其他程序是普通输入。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialog).pop(),
            child: const Text('不滚动'),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialog).pop('a'),
            child: const Text('tmux · 前缀 Ctrl+A'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialog).pop('b'),
            child: const Text('tmux · 前缀 Ctrl+B'),
          ),
        ],
      ),
    );
    if (!mounted ||
        prefix == null ||
        !identical(source, c) ||
        id != c.id ||
        generation != c.generation) {
      return;
    }
    tmux.prefix = prefix;
  }

  /// The drag [lines] (positive: towards older history) on a mouse-reporting
  /// screen, sent as wheel events at the cell under the finger (SGR
  /// `ESC[<64;x;yM` / `ESC[<65;x;yM` when the program negotiated SGR, the
  /// legacy encoding otherwise — the terminal's own mouse encoder decides,
  /// exactly like the desktop wheel). One event per [touchWheelLines] lines
  /// of travel; once the route proved dead, one PgUp/PgDn per
  /// [touchPageLines] lines instead.
  void _touchWheel(Offset local, int lines, rust.RenderFrame frame) {
    if (!c.connected) return;
    if (!_touchWheelProven && !_touchWheelDead && _touchWheelProbe == null) {
      // Armed by the first event of this swipe; settled at the next swipe's
      // start, when any answer had time to arrive.
      _touchWheelProbe = frame.contentRevision;
    }
    final dead = _touchWheelDead,
        unit = dead ? touchPageLines : touchWheelLines;
    _touchWheelCarry += lines;
    final count = _touchWheelCarry ~/ unit;
    if (count == 0) return;
    _touchWheelCarry -= count * unit;
    final cell = _point(local);
    for (var i = 0; i < count.abs(); i++) {
      if (dead) {
        _run(
          c.orderedKeys([
            rust.KeyboardInput(
              key: count > 0 ? 'PageUp' : 'PageDown',
              modifiers: 0,
              kind: 0,
            ),
          ]),
        );
      } else {
        // Action 3 = wheel up, 4 = wheel down (the desktop wheel's codes).
        _run(c.mouse(cell.x, cell.y, count > 0 ? 3 : 4, 3, 0));
      }
    }
  }

  /// A new swipe begins: the previous swipe's wheel probe is settled against
  /// the frame as it stands now (output since then = the program answered).
  void _touchWheelSwipeBegan() {
    final probe = _touchWheelProbe;
    _touchWheelProbe = null;
    _touchWheelCarry = 0;
    if (probe == null || _touchWheelProven || _touchWheelDead) return;
    final frame = c.metadata;
    if (frame == null) return;
    if (frame.contentRevision != probe) {
      _touchWheelProven = true;
      _touchWheelMisses = 0;
    } else if (++_touchWheelMisses >= 2) {
      _touchWheelDead = true;
    }
  }

  /// Another screen (mouse turned off, or the full-screen program ended):
  /// what was learned about this program's wheel no longer holds.
  void _touchWheelReset() {
    _touchWheelProven = _touchWheelDead = false;
    _touchWheelMisses = 0;
    _touchWheelProbe = null;
    _touchWheelCarry = 0;
  }

  void _touchDown(PointerDownEvent event) {
    _suppressPassiveMouse = false;
    _suggestions.dismiss();
    // The keyboard is requested only once the gesture turns out to be a
    // plain tap: a scroll, a pinch or a long-press selection must not raise
    // it (see _showTouchKeyboard). The focus itself is wanted (the terminal
    // is the one thing a touch on it works on); the gain stays quiet.
    _requestFocus();
    if (_touchPointer != null) {
      // Second finger: the gesture becomes a pinch (font zoom, the touch
      // form of Ctrl+wheel) and any pending/started selection is dropped.
      _touchLongPress?.cancel();
      _touchLongPress = null;
      if (_touchSelecting) c.clearSelection();
      _anchor = null;
      _touchSelecting = _touchScrolling = false;
      _touchScrollCarry = 0;
      _pinchPointer = event.pointer;
      // Scale reference: the two fingers as they touch down.
      _touchOrigin = _touchLast;
      _pinchOrigin = event.localPosition;
      _pinchDistance = (event.localPosition - _touchLast).distance;
      _pinchBaseSize = _typography.size;
      return;
    }
    _touchPointer = event.pointer;
    _touchOrigin = _touchLast = event.localPosition;
    _touchCell = _point(event.localPosition);
    _touchSelecting = _touchScrolling = false;
    _touchScrollCarry = 0;
    _touchLongPress = Timer(kLongPressTimeout, _touchLongPressFired);
  }

  /// Long press enters free selection: the pressed cell is the anchor (its
  /// start handle marks it) and nothing else is selected yet, so a drag
  /// selects exactly what the finger covers — from the anchor towards the
  /// finger in either direction — instead of whole words. A selection left
  /// by an earlier gesture is replaced.
  void _touchLongPressFired() {
    _touchLongPress = null;
    final cell = _touchCell;
    if (cell == null || _touchPointer == null || !mounted) return;
    _touchSelecting = true;
    _anchor = cell;
    c.select(cell, cell);
    _touchBaseStart = c.selectionStart;
    _touchBaseEnd = c.selectionEnd;
    unawaited(HapticFeedback.selectionClick());
    // The menu opens when the finger lifts (Android text-selection order):
    // until then dragging extends the selection, and pushing a route while
    // the pointer is down would cancel the gesture.
    if (mounted) setState(() {});
  }

  /// Whether the long-press gesture widened its selection past the cell it
  /// started on. False means a bare long press: the paste menu, no selection.
  bool get _touchExtended =>
      _touchBaseStart != null &&
      c.selectionStart != null &&
      (c.selectionStart != _touchBaseStart || c.selectionEnd != _touchBaseEnd);

  /// Raises the soft keyboard for an already focused terminal. Android lets
  /// the user dismiss the IME (back key, keyboard button) while the text
  /// input connection and the focus stay, so a later tap must ask the IME to
  /// show again; `requestFocus` alone is a no-op on a focused node. This is
  /// the one place the touch shell shows the keyboard: a focus gain never
  /// does (see _focusChanged), so a menu or dialog closing over the
  /// workbench leaves it down.
  void _showTouchKeyboard() {
    if (!(_connection?.attached ?? false)) return;
    _connection!.show();
  }

  /// Context menu of the touch shell, opened where the finger lifted. [cell]
  /// is the cell the gesture anchored (link and OSC133 command lookups).
  /// With [selected] the gesture made a selection and 复制 leads; a bare
  /// long press selected nothing and 粘贴 leads. The two entries never share
  /// a menu, and no other copy or paste entry exists on the touch shell (no
  /// right-click, no Ctrl+Shift+C/V), so the gesture decides alone.
  void _showTouchMenu(
    Offset global,
    Point<int> cell, {
    required bool selected,
  }) {
    final source = c, id = c.id, generation = c.generation;
    final frame = c.metadata;
    final link = TerminalLink.atGrid(
      c.rows,
      cell.y,
      cell.x,
      hyperlinks: c.hyperlinks,
    );
    final selectedText = selected ? c.selectedText() : '';
    final selectedReference = TerminalLink.parse(selectedText);
    final locate = widget.onLocatePath, openLink = widget.onOpenLink;
    final commandRow = frame == null
        ? null
        : frame.historyLines - frame.displayOffset + cell.y;
    final connected = id != null && c.connected;
    final canLocate = selected && selectedText.isNotEmpty && connected;
    // The menu's coordinates are the overlay's own (the interface scale
    // lays it out in a smaller window than it paints); `global` stays the
    // window point the cell mapping below needs.
    final menuAt = overlayMenuPoint(context, global);
    unawaited(
      showMenu<String>(
        context: context,
        position: RelativeRect.fromLTRB(
          menuAt.dx,
          menuAt.dy,
          menuAt.dx,
          menuAt.dy,
        ),
        items: [
          if (selected)
            const PopupMenuItem(value: 'copy', child: Text('复制'))
          else
            PopupMenuItem(
              value: 'paste',
              enabled: connected,
              child: const Text('粘贴'),
            ),
          if (c.commandOperationsAvailable && frame != null)
            const PopupMenuItem(
              value: 'commandCopy',
              child: Text('复制所在命令的输出（OSC133）'),
            ),
          // Confirmed earlier on this screen; turning it off also leaves the
          // tmux copy-mode a drag may have opened. Switching it on asks for
          // the prefix: the way to reach a tmux pane that keeps the primary
          // screen (an inline TUI), which a drag alone cannot tell from a
          // shell. A read-only viewer is never sent keys.
          if (c.touchTmux.prefix != null)
            const PopupMenuItem(
              value: 'tmuxScrollOff',
              child: Text('关闭 tmux 拖动滚动'),
            )
          else if (c.tmuxReadonly != true)
            const PopupMenuItem(
              value: 'tmuxScrollOn',
              child: Text('tmux 拖动滚动（选择前缀）…'),
            ),
          if (c.rows.isNotEmpty && (c.metadata?.columns ?? 0) > 0)
            const PopupMenuItem(value: 'selectAll', child: Text('全选当前屏幕')),
          const PopupMenuItem(value: 'search', child: Text('搜索终端历史')),
          if (link != null) ...[
            const PopupMenuItem(value: 'copyLink', child: Text('复制链接文本')),
            if (link.address.isNotEmpty)
              const PopupMenuItem(
                value: 'copyAddress',
                child: Text('复制 IP / 地址'),
              ),
            if (openLink != null && _canOpenLink(link))
              PopupMenuItem(
                value: 'openLink',
                child: Text(_openLinkLabel(link)),
              ),
          ],
          if (selected &&
              openLink != null &&
              connected &&
              selectedReference?.remotePath?.hasLocation == true)
            const PopupMenuItem(
              value: 'locateReference',
              child: Text('定位选中路径（含行列提示）…'),
            ),
          if (canLocate && locate != null)
            const PopupMenuItem(value: 'locate', child: Text('在关联 SFTP 中定位')),
        ],
      ).then((value) {
        if (!mounted ||
            value == null ||
            !identical(source, c) ||
            id != c.id ||
            generation != c.generation) {
          return;
        }
        if (value == 'search') showSearch();
        if (value == 'copy') _run(copy());
        if (value == 'paste') _run(paste());
        if (value == 'selectAll') _touchSelectAll(global, cell);
        if (value == 'tmuxScrollOff') {
          c.touchTmux.prefix = null;
          _run(c.touchTmux.leave());
        }
        if (value == 'tmuxScrollOn') {
          unawaited(_offerTouchTmuxScroll(asked: true));
        }
        if (value == 'commandCopy' && frame != null && commandRow != null) {
          _run(() async {
            final text = await source.copyCommandAt(
              commandRow,
              cell.x,
              frame.contentRevision,
            );
            if (text != null &&
                mounted &&
                identical(source, c) &&
                generation == c.generation &&
                id == c.id) {
              await Clipboard.setData(ClipboardData(text: text));
            }
          }());
        }
        if (link != null && value == 'copyLink') {
          _run(Clipboard.setData(ClipboardData(text: link.text)));
        }
        if (link != null && value == 'copyAddress') {
          _run(Clipboard.setData(ClipboardData(text: link.address)));
        }
        if (link != null && value == 'openLink' && openLink != null) {
          _run(openLink(link));
        }
        if (value == 'locateReference' &&
            selectedReference != null &&
            openLink != null) {
          _run(openLink(selectedReference));
        }
        if (value == 'locate' && locate != null && canLocate) {
          _run(Future<void>.sync(() => locate(selectedText)));
        }
      }),
    );
  }

  /// 全选: the whole visible grid becomes the selection, and the menu
  /// returns for it exactly as after a drag.
  void _touchSelectAll(Offset global, Point<int> cell) {
    if (!mounted || c.rows.isEmpty) return;
    final columns = c.metadata?.columns ?? c.rows.first.length;
    if (columns <= 0) return;
    c.select(const Point(0, 0), Point(columns - 1, c.rows.length - 1));
    setState(() {});
    _showTouchMenu(global, cell, selected: true);
  }

  void _applyPinch(double size) {
    final zoom =
        size.clamp(9.0, 36.0) - (widget.typography?.size ?? widget.fontSize);
    if (zoom == _zoom) return;
    setState(() => _zoom = zoom);
  }

  /// Returns true when the event was consumed by the touch path.
  bool _touchMove(PointerMoveEvent event) {
    final pinch = _pinchPointer;
    if (pinch != null &&
        (event.pointer == pinch || event.pointer == _touchPointer)) {
      if (event.pointer == pinch) {
        _pinchOrigin = event.localPosition;
      } else {
        _touchOrigin = event.localPosition;
      }
      final distance = (_pinchOrigin - _touchOrigin).distance;
      final base = _pinchDistance ??= distance;
      if (base > 0 && distance > 0) {
        final steps = (log(distance / base) / log(1.2)).round();
        _applyPinch(_pinchBaseSize + steps);
      }
      return true;
    }
    if (event.pointer != _touchPointer) return true;
    if (_touchSelecting) {
      // The anchor stays where the finger pressed; the selection reaches
      // the finger in whichever direction it moved. Both handles follow the
      // selection ends.
      if (_anchor != null) c.select(_anchor!, _point(event.localPosition));
      _touchLast = event.localPosition;
      if (mounted) setState(() {});
      return true;
    }
    if (!_touchScrolling &&
        (event.localPosition - _touchOrigin).distance > kTouchSlop) {
      _touchScrolling = true;
      _touchWheelSwipeBegan();
      _touchLongPress?.cancel();
      _touchLongPress = null;
    }
    if (_touchScrolling) {
      _touchScrollCarry += event.localPosition.dy - _touchLast.dy;
      final lines = (_touchScrollCarry / _cell.height).truncate();
      if (lines != 0) {
        _touchScrollCarry -= lines * _cell.height;
        _scrollLines(event.localPosition, lines);
      }
    }
    _touchLast = event.localPosition;
    return true;
  }

  /// Returns true when the event was consumed by the touch path.
  bool _touchUp(PointerUpEvent event) {
    if (_pinchPointer != null) {
      // Either finger lifting ends the pinch; the other one is ignored until
      // it lifts as well.
      _touchReset();
      return true;
    }
    if (event.pointer != _touchPointer) return true;
    _touchLongPress?.cancel();
    _touchLongPress = null;
    final selecting = _touchSelecting, scrolling = _touchScrolling;
    final extended = _touchExtended;
    final cell = _touchCell;
    // A drag over a full-screen program may have found no tmux route; the
    // question about copy-mode keys waits for this lift.
    final offer = scrolling && _touchTmuxOffer;
    _touchTmuxOffer = false;
    c.touchTmux.dragEnd();
    _touchReset();
    if (selecting) {
      _anchor = null;
      if (extended) {
        _copySelectionIfWanted();
      } else {
        // A long press that never dragged is a blank-area press: nothing is
        // selected and no handle stays behind.
        setState(() => c.clearSelection());
      }
      // The keyboard stays down while the menu is up and after a tap
      // dismissed it: that tap only closes the menu (the modal barrier
      // consumes it, so the terminal sees neither a click nor a caret move).
      if (cell != null && mounted) {
        _showTouchMenu(event.position, cell, selected: extended);
      }
      return true;
    }
    if (scrolling) {
      if (offer) unawaited(_offerTouchTmuxScroll());
      return true;
    }
    // A tap brings the keyboard back and leaves no finished selection
    // (Android taps clear the selection). A pane still showing tmux history
    // returns to its live view first, so the keyboard types into it.
    if (c.touchTmux.pending) _run(c.touchTmux.leave());
    if (c.selectionStart != null) {
      setState(() => c.clearSelection());
    }
    _showTouchKeyboard();
    // A plain tap places the caret exactly like a primary mouse click.
    if (cell != null &&
        cell == _point(event.localPosition) &&
        _mods & 15 == 0) {
      _clickToCursor(cell);
    }
    return true;
  }

  /// Returns true when the event was consumed by the touch path.
  bool _touchCancel(PointerCancelEvent event) {
    if (event.pointer == _touchPointer || event.pointer == _pinchPointer) {
      c.touchTmux.dragEnd();
      final selecting = _touchSelecting, extended = _touchExtended;
      _touchReset();
      if (selecting) {
        // The system took the pointer away (route change, app pause): the
        // selection made so far stays for its handles, the menu never opens;
        // a bare long press leaves nothing behind.
        _anchor = null;
        if (!extended) c.clearSelection();
        if (mounted) setState(() {});
      }
    }
    return true;
  }

  void _touchReset() {
    _touchLongPress?.cancel();
    _touchLongPress = null;
    _touchPointer = _pinchPointer = null;
    _pinchDistance = null;
    _touchCell = null;
    _touchBaseStart = _touchBaseEnd = null;
    _touchSelecting = _touchScrolling = false;
    _touchScrollCarry = 0;
    _touchWheelCarry = 0;
  }

  /// Grid cell under a global position, or null before the first layout.
  Point<int>? _touchCellAt(Offset global) {
    final box = _paintKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    return _point(box.globalToLocal(global));
  }

  /// A selection handle was pressed. The dragged end follows the finger
  /// while the other end stays; this is no tap, so the keyboard stays as it
  /// is and the menu (closed, or the pointer could not reach the handle)
  /// reopens when the finger lifts. The selection follows the handle's
  /// cell centre rather than the finger: the mark hangs under the row, and
  /// a finger holding it sits below the text line it bounds.
  void _touchHandleDown(bool start, PointerDownEvent event) {
    _suppressPassiveMouse = false;
    _suggestions.dismiss();
    final a = c.selectionStart, b = c.selectionEnd;
    final box = _paintKey.currentContext?.findRenderObject();
    if (a == null ||
        b == null ||
        box is! RenderBox ||
        !box.attached ||
        !box.hasSize) {
      return;
    }
    _touchHandleStart = start;
    _touchHandleFixed = start ? b : a;
    final edge = start ? a : b;
    _touchHandleOffset =
        box.localToGlobal(
          Offset(
            edge.x * _cell.width + _cell.width / 2,
            edge.y * _cell.height + _cell.height / 2,
          ),
        ) -
        event.position;
    // A handle press is no tap: the focus is wanted, the keyboard stays as
    // it is (no _showTouchKeyboard here).
    _requestFocus();
    unawaited(HapticFeedback.selectionClick());
  }

  void _touchHandleMove(PointerMoveEvent event) {
    final start = _touchHandleStart, fixed = _touchHandleFixed;
    final offset = _touchHandleOffset;
    if (start == null || fixed == null || offset == null || !mounted) return;
    final cell = _touchCellAt(event.position + offset);
    if (cell == null) return;
    c.select(start ? cell : fixed, start ? fixed : cell);
    setState(() {});
  }

  void _touchHandleUp(PointerUpEvent event) {
    final start = _touchHandleStart;
    _touchHandleStart = _touchHandleFixed = null;
    _touchHandleOffset = null;
    if (start == null || !mounted) return;
    final a = c.selectionStart, b = c.selectionEnd;
    if (a == null || b == null) return;
    _copySelectionIfWanted();
    // Like a platform text view: the adjusted selection gets its menu again.
    _showTouchMenu(event.position, start ? a : b, selected: true);
  }

  void _touchHandleCancel(PointerCancelEvent event) {
    _touchHandleStart = _touchHandleFixed = null;
    _touchHandleOffset = null;
  }

  /// The selection's handles: one under its first cell and, once it spans
  /// more than that, one under its last. Both drag their own end.
  List<Widget> _touchHandles(BuildContext context, double viewport) {
    final start = c.selectionStart, end = c.selectionEnd;
    if (start == null || end == null) return const [];
    final color = Theme.of(context).colorScheme.primary;
    return [
      _touchHandle(
        const ValueKey('touch-selection-handle-start'),
        cell: start,
        leading: true,
        color: color,
        viewport: viewport,
      ),
      if (end != start)
        _touchHandle(
          const ValueKey('touch-selection-handle-end'),
          cell: end,
          leading: false,
          color: color,
          viewport: viewport,
        ),
    ];
  }

  /// The start handle hangs under the selection's left edge, the end handle
  /// under its right edge; the 28x40 touch target is centred on the 14x22
  /// mark and stays inside the viewport at both edges. Only the bottom
  /// eight pixels of the selected row belong to the target, so the row's
  /// text still takes its own long press.
  Widget _touchHandle(
    Key key, {
    required Point<int> cell,
    required bool leading,
    required Color color,
    required double viewport,
  }) {
    final x = (leading ? cell.x : cell.x + 1) * _cell.width;
    return Positioned(
      key: key,
      left: (x - _TouchSelectionHandle.width / 2).clamp(
        0.0,
        max(0.0, viewport - _TouchSelectionHandle.width),
      ),
      top:
          (cell.y + 1) * _cell.height -
          _TouchSelectionHandle.stemOverlap -
          _TouchSelectionHandle.padTop,
      width: _TouchSelectionHandle.width,
      height: _TouchSelectionHandle.height,
      child: _TouchSelectionHandle(
        color: color,
        onDown: (event) => _touchHandleDown(leading, event),
        onMove: _touchHandleMove,
        onUp: _touchHandleUp,
        onCancel: _touchHandleCancel,
      ),
    );
  }

  /// Touch keybar entry (Android): the same ordered key path as a hardware
  /// key — suggestion ownership, scroll-to-bottom snap and passive-mouse
  /// restore included. Nothing is executed locally.
  void sendKey(rust.KeyboardInput input) {
    final down = input.kind != 2, key = input.key, mods = input.modifiers;
    if (down) {
      _suppressPassiveMouse = false;
      _flushStalePendingTextKey();
    }
    final composing =
        _editing.composing.isValid && !_editing.composing.isCollapsed;
    final suggestionKeys =
        !composing &&
        mods == 0 &&
        _suggestions.showing &&
        const {'ArrowUp', 'ArrowDown', 'Enter', 'Tab', 'Escape'}.contains(key);
    final commitKey = key == 'Enter' || key == 'Tab';
    if (suggestionKeys && (!commitKey || _suggestions.selected >= 0)) {
      if (down) {
        if (key == 'ArrowUp') {
          _suggestions.move(-1);
        } else if (key == 'ArrowDown') {
          _suggestions.move(1);
        } else if (key == 'Escape') {
          _suggestions.dismiss();
        } else {
          _run(_chooseSuggestion(key != 'Tab'));
        }
      }
      return;
    }
    if (down &&
        !(mods == 0 &&
            const {'ArrowLeft', 'ArrowRight', 'Home', 'End'}.contains(key))) {
      _suggestions.inputChanged();
    }
    if (down) _snapToBottomForInput();
    _run(c.key(input));
    _syncSuggestions();
  }

  void down(PointerDownEvent event) {
    if (_touchEvent(event)) {
      _touchDown(event);
      return;
    }
    _pointerDown(event);
  }

  void _pointerDown(PointerDownEvent event) {
    _suppressPassiveMouse = false;
    _suggestions.dismiss();
    // A mouse or stylus press on the touch shell wants the focus like a
    // tap does (a refused gain would leave a stylus unable to type).
    _requestFocus();
    _button = event.buttons & kPrimaryMouseButton != 0
        ? 0
        : event.buttons & kMiddleMouseButton != 0
        ? 1
        : 2;
    _pressSource = c;
    _pressId = c.id;
    _pressGeneration = c.generation;
    _pressCell = _button == 0 ? _point(event.localPosition) : null;
    _pressPlain = _mods & 15 == 0;
    _pressMoved = false;
    // Touch shell: the desktop pointer entries to copy and paste do not
    // exist there. A right button neither pastes nor opens the context menu;
    // the long-press menus are the only way (see _showTouchMenu).
    // Right-click paste stays local even while the remote reports mouse
    // events: TUI programs almost never bind button 3, and terminal users
    // expect right-click paste in CLI tools like codex. Shift+right-click
    // still opens the local menu path below.
    if (!_touch &&
        _capture &&
        _button == 2 &&
        c.rightClickPaste &&
        _mods & 1 == 0) {
      _anchor = null;
      _run(paste());
      return;
    }
    final tmuxLocal =
        c.tmuxReadonly != null &&
        c.tmuxLocalSelection &&
        _button == 0 &&
        !HardwareKeyboard.instance.isAltPressed &&
        _point(event.localPosition).x < (c.metadata?.columns ?? 80) - 2;
    _remoteDrag = _forwardRemoteMouse && !tmuxLocal;
    // Alt is the local selection override here, not an application modifier.
    // Keep the choice for the whole gesture, including release after Alt-up.
    _dragMouseModifiers =
        c.tmuxReadonly != null &&
            c.tmuxLocalSelection &&
            _button == 0 &&
            HardwareKeyboard.instance.isAltPressed
        ? _mods & ~2
        : _mods;
    if (_remoteDrag) {
      _mouse(event.localPosition, 0, _button);
      // tmux with mouse on (or any mouse-reporting remote) still receives the
      // exact same event stream, but a plain primary drag inside the grid now
      // also drives HSPTerm's own selection: when the drag lands in tmux
      // copy-mode its copy stays inside the tmux buffer (OSC52 needs server
      // `set-clipboard`), and with an inner mouse app nothing is selected at
      // all. Mirroring keeps drag-to-copy working without changing what the
      // remote sees. Modifier drags (Alt forwarding) never mirror; the last
      // two columns stay tmux's native scrollbar strip, as with tmuxLocal.
      if (_button == 0 &&
          _pressPlain &&
          _pressCell!.x < (c.metadata?.columns ?? 80) - 2) {
        _anchor = _pressCell;
        // The mirrored selection is screen-based: the remote program owns
        // its own scrolling, so no content pinning or edge auto-scroll.
        _anchorLine = null;
        _dragPointer = null;
      }
      return;
    }
    final point = _point(event.localPosition);
    final link = TerminalLink.atGrid(
      c.rows,
      point.y,
      point.x,
      hyperlinks: c.hyperlinks,
    );
    if (_button == 0 &&
        HardwareKeyboard.instance.isControlPressed &&
        link != null &&
        (link.canForward ||
            link.uri != null ||
            link.remoteFileUri != null ||
            link.remotePath != null) &&
        widget.onOpenLink != null) {
      _anchor = null;
      _button = 3;
      _run(widget.onOpenLink!(link));
      return;
    }
    if (_button == 0) {
      _anchor = _point(event.localPosition);
      // Remember the plain press for caret placement on release; the
      // no-shift requirement is captured once, for the whole gesture.
      _pressCell = _anchor;
      _pressPlain = _mods & 15 == 0;
      // The anchor is pinned to its content line, not to this screen row:
      // paging while the button is held moves the text under the anchor
      // (see _syncDragSelection), the drag itself keeps extending from the
      // pressed character.
      _anchorLine = c.contentLine(_anchor!.y);
      _dragPointer = event.localPosition;
      _dragFirst = c.contentLine(0);
      c.clearSelection();
    }
    if (_button == 2 && !_touch) {
      if (c.rightClickPaste && _mods & 1 == 0) {
        _anchor = null;
        _run(paste());
        return;
      }
      final source = c, generation = c.generation, terminalId = c.id;
      final commandFrame = c.metadata;
      final commandRow = commandFrame == null
          ? null
          : commandFrame.historyLines - commandFrame.displayOffset + point.y;
      final selectedPath = c.selectedText();
      final locate = widget.onLocatePath;
      final openLink = widget.onOpenLink;
      final selectedReference = TerminalLink.parse(selectedPath);
      showMenu<String>(
        context: context,
        position: RelativeRect.fromLTRB(
          event.position.dx,
          event.position.dy,
          event.position.dx,
          event.position.dy,
        ),
        items: [
          const PopupMenuItem(value: 'copy', child: Text('复制')),
          const PopupMenuItem(value: 'paste', child: Text('粘贴')),
          const PopupMenuItem(value: 'search', child: Text('搜索终端历史')),
          if (c.commandOperationsAvailable && commandFrame != null) ...[
            const PopupMenuItem(
              value: 'commandCopy',
              child: Text('复制所在命令的输出（OSC133）'),
            ),
            const PopupMenuItem(
              value: 'commandPrevious',
              child: Text('上一命令标记'),
            ),
            const PopupMenuItem(value: 'commandNext', child: Text('下一命令标记')),
          ],
          if (link != null) ...[
            const PopupMenuItem(value: 'copyLink', child: Text('复制链接文本')),
            if (link.address.isNotEmpty)
              const PopupMenuItem(
                value: 'copyAddress',
                child: Text('复制 IP / 地址'),
              ),
            if (openLink != null && _canOpenLink(link))
              PopupMenuItem(
                value: 'openLink',
                child: Text(_openLinkLabel(link)),
              ),
          ],
          if (openLink != null &&
              selectedReference?.remotePath?.hasLocation == true &&
              c.connected)
            const PopupMenuItem(
              value: 'locateReference',
              child: Text('定位选中路径（含行列提示）…'),
            ),
          if (locate != null && selectedPath.isNotEmpty && c.connected)
            const PopupMenuItem(value: 'locate', child: Text('在关联 SFTP 中定位')),
        ],
      ).then((v) {
        if (!mounted ||
            !identical(source, c) ||
            generation != c.generation ||
            terminalId != c.id) {
          return;
        }
        if (v == 'locateReference' &&
            selectedReference != null &&
            openLink != null) {
          _run(openLink(selectedReference));
        }
        if (v == 'search') showSearch();
        if (v == 'copy') _run(copy());
        if (v == 'paste') _run(paste());
        if (commandFrame != null && commandRow != null) {
          if (v == 'commandCopy') {
            _run(() async {
              final text = await source.copyCommandAt(
                commandRow,
                point.x,
                commandFrame.contentRevision,
              );
              if (text != null &&
                  mounted &&
                  identical(source, c) &&
                  generation == c.generation &&
                  terminalId == c.id) {
                await Clipboard.setData(ClipboardData(text: text));
              }
            }());
          }
          if (v == 'commandPrevious' || v == 'commandNext') {
            _run(
              source.navigateCommand(
                v == 'commandNext',
                commandFrame.historyLines - commandFrame.displayOffset,
                commandFrame.contentRevision,
              ),
            );
          }
        }
        if (link != null && v == 'copyLink') {
          _run(Clipboard.setData(ClipboardData(text: link.text)));
        }
        if (link != null && v == 'copyAddress') {
          _run(Clipboard.setData(ClipboardData(text: link.address)));
        }
        if (v == 'openLink' && link != null && openLink != null) {
          _run(openLink(link));
        }
        if (v == 'locate' && locate != null) {
          _run(Future<void>.sync(() => locate(selectedPath)));
        }
      });
    }
  }

  void showSearch() {
    _suggestions.setWanted(false);
    setState(() => _searchOpen = true);
    _searchFocus.requestFocus();
  }

  void hideSearch() {
    setState(() => _searchOpen = false);
    _run(c.setSearch(''));
    _requestFocus();
  }

  Future<void> exportHistory() async {
    final id = c.id;
    if (id == null) return;
    // The first export opens in the application root (the directory holding
    // the executable, e.g. the Windows install folder); later exports reuse
    // the directory of the last successful pick. A failed or missing
    // preference read never blocks the export itself.
    String? directory;
    final preferences = c.backend;
    if (preferences is TerminalExportDirectoryBackend) {
      try {
        directory = await (preferences as TerminalExportDirectoryBackend)
            .exportDirectory();
      } catch (_) {
        // Convenience only: fall back to the application root below.
      }
    }
    if (directory == null || !Directory(directory).existsSync()) {
      directory = File(Platform.resolvedExecutable).parent.path;
    }
    final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(
      RegExp(r'[:.]'),
      '-',
    );
    final name = 'HSPTerm-history-$stamp.txt';
    if (androidSafSupported) {
      await _exportHistoryDocument(id, name);
      return;
    }
    final path = await _pickExportDestination(
      initialDirectory: directory,
      suggestedName: name,
    );
    if (path == null || path.isEmpty) return;
    try {
      await c.backend.exportHistory(id, path);
    } catch (error) {
      c.report(error);
      return;
    }
    // Remember the picked directory only after the export actually wrote the
    // file, so a cancelled or failed export cannot move the default.
    if (preferences is TerminalExportDirectoryBackend) {
      final used = File(path).parent.path;
      if (used.isNotEmpty) {
        try {
          await (preferences as TerminalExportDirectoryBackend)
              .rememberExportDirectory(used);
        } catch (_) {
          // Losing the memory never fails the completed export.
        }
      }
    }
  }

  /// Android: the user first picks where the document goes
  /// (`ACTION_CREATE_DOCUMENT`); there is no path to hand to the core and no
  /// storage permission to request. The core still exports to an
  /// app-private temporary file, which is then streamed into the picked
  /// document and removed.
  Future<void> _exportHistoryDocument(int id, String name) async {
    try {
      await produceDocument(
        suggestedName: name,
        mimeType: 'text/plain',
        write: (path) => c.backend.exportHistory(id, path),
      );
    } catch (error) {
      c.report(error);
    }
  }

  /// Native save dialog; cancel returns null. The backend still refuses to
  /// overwrite an existing file, exactly as before.
  Future<String?> _pickExportDestination({
    required String initialDirectory,
    required String suggestedName,
  }) async {
    try {
      final location = await getSaveLocation(
        initialDirectory: initialDirectory,
        suggestedName: suggestedName,
        confirmButtonText: '导出',
        acceptedTypeGroups: [
          const XTypeGroup(label: '终端历史文本', extensions: ['txt']),
        ],
      );
      return location?.path;
    } catch (error) {
      c.report(error);
      return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final typography = _typography;
    final metric = TextPainter(
      text: TextSpan(text: 'M', style: typography.textStyle()),
      textDirection: TextDirection.ltr,
    )..layout();
    _cell = Size(
      max(1.0, metric.width),
      max(1.0, (typography.size * typography.lineHeight).ceilToDouble()),
    );
    metric.dispose();
    return LayoutBuilder(
      builder: (context, constraints) {
        c.resize(
          ((constraints.maxWidth - 12) / _cell.width).floor(),
          (constraints.maxHeight / _cell.height).floor(),
          _cell.width,
          _cell.height,
        );
        return Stack(
          children: [
            Positioned.fill(
              right: 12,
              child: Focus(
                focusNode: _focus,
                onKeyEvent: _key,
                child: Listener(
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: down,
                  onPointerUp: (e) {
                    if (_touchEvent(e) && _touchUp(e)) return;
                    final forwarded = _remoteDrag;
                    if (_remoteDrag && _pressCurrent) {
                      _mouse(e.localPosition, 1, _button);
                    }
                    _remoteDrag = false;
                    // A finished primary-button drag selects; honor the
                    // select-to-copy preference unless it is all whitespace.
                    // Requiring a real cell move keeps a plain click in a
                    // mouse-reporting remote from re-copying an older
                    // selection (the mirrored press never clears it).
                    final pressCell = _pressCell;
                    final plainPress =
                        _button == 0 &&
                        pressCell != null &&
                        _pressPlain &&
                        !_pressMoved &&
                        identical(_pressSource, c) &&
                        _pressId == c.id &&
                        _pressGeneration == c.generation;
                    _pressCell = null;
                    _pressSource = null;
                    _pressId = _pressGeneration = null;
                    final selected =
                        _anchor != null && _button == 0 && _pressMoved;
                    _anchor = null;
                    _anchorLine = null;
                    _dragPointer = null;
                    _stopDragScroll();
                    _button = 3;
                    if (selected) _copySelectionIfWanted();
                    // Touch shell: a mouse or stylus drag-select has no
                    // desktop follow-up (no right-click menu, no Ctrl+C), so
                    // it ends in the same selection menu as the long press;
                    // the handles follow whatever selection this path left.
                    if (_touch && mounted) {
                      setState(() {});
                      if (selected) {
                        _showTouchMenu(
                          e.position,
                          _point(e.localPosition),
                          selected: true,
                        );
                      }
                    }
                    // A plain click can position the caret without starting a drag.
                    if (plainPress && pressCell == _point(e.localPosition)) {
                      // Touch shell: a mouse or stylus click is the tap's
                      // equivalent — it raises the keyboard like one.
                      if (_touch) _showTouchKeyboard();
                      _clickToCursor(pressCell, mouseForwarded: forwarded);
                    }
                  },
                  onPointerCancel: (e) {
                    if (_touchEvent(e) && _touchCancel(e)) return;
                    if (_remoteDrag && _pressCurrent) {
                      _mouse(e.localPosition, 1, _button);
                    }
                    _remoteDrag = false;
                    _anchor = null;
                    _anchorLine = null;
                    _dragPointer = null;
                    _stopDragScroll();
                    _pressCell = null;
                    _pressSource = null;
                    _pressId = _pressGeneration = null;
                    _button = 3;
                  },
                  onPointerMove: (e) {
                    if (_touchEvent(e) && _touchMove(e)) return;
                    if (_remoteDrag && !_pressCurrent) {
                      _remoteDrag = false;
                      _anchor = null;
                      _anchorLine = null;
                      _dragPointer = null;
                      _stopDragScroll();
                      _pressCell = null;
                      return;
                    }
                    if (_pressCell != null &&
                        _point(e.localPosition) != _pressCell) {
                      _pressMoved = true;
                    }
                    if (_remoteDrag) {
                      _mouse(e.localPosition, 2, _button);
                      // Forwarding continues; the mirrored selection (see
                      // down()) extends with the same pointer.
                      if (_anchor != null) {
                        c.select(_anchor!, _point(e.localPosition));
                      }
                    } else if (_anchor != null) {
                      // Local drag: the anchor on its content line, the
                      // focus under the pointer; holding the pointer at the
                      // top or bottom edge pages the history.
                      _dragPointer = e.localPosition;
                      c.select(_anchorCell(), _point(e.localPosition));
                      _edgeAutoScroll(e.localPosition);
                    } else if (_forwardRemoteMouse) {
                      _mouse(e.localPosition, 2, _button);
                    }
                  },
                  onPointerHover: (e) {
                    if (_forwardRemoteMouse) {
                      _mouse(e.localPosition, 2, 3);
                    } else {
                      final point = _point(e.localPosition);
                      _hoverLink.value = TerminalLink.atGrid(
                        c.rows,
                        point.y,
                        point.x,
                        hyperlinks: c.hyperlinks,
                      );
                    }
                  },
                  onPointerSignal: (e) {
                    if (e is PointerScrollEvent && e.scrollDelta.dy != 0) {
                      GestureBinding.instance.pointerSignalResolver.register(
                        e,
                        (event) {
                          if (HardwareKeyboard.instance.isControlPressed) {
                            setState(
                              () => _zoom =
                                  (_typography.size +
                                          (e.scrollDelta.dy < 0 ? 1 : -1))
                                      .clamp(9, 36) -
                                  (widget.typography?.size ?? widget.fontSize),
                            );
                          } else if (_forwardRemoteMouse) {
                            _mouse(
                              e.localPosition,
                              e.scrollDelta.dy < 0 ? 3 : 4,
                              3,
                            );
                          } else if (c.id != null) {
                            _run(c.scroll(e.scrollDelta.dy < 0 ? 3 : -3));
                          }
                        },
                      );
                    }
                  },
                  child: ValueListenableBuilder<TerminalLink?>(
                    valueListenable: _hoverLink,
                    builder: (_, link, child) => MouseRegion(
                      onExit: (_) => _hoverLink.value = null,
                      cursor: link != null && widget.onOpenLink != null
                          ? SystemMouseCursors.click
                          : SystemMouseCursors.basic,
                      child: Tooltip(
                        // On Android the long press belongs to selection; the
                        // tooltip's own long-press recognizer (empty text on
                        // plain cells) must not pop up over the menu.
                        triggerMode: _touch ? TooltipTriggerMode.manual : null,
                        message: link?.text ?? '',
                        child: child!,
                      ),
                    ),
                    child: RepaintBoundary(
                      child: CustomPaint(
                        key: _paintKey,
                        painter: TerminalPainter(
                          c,
                          _cache,
                          typography.size,
                          _cell,
                          _blink,
                          _focus.hasFocus,
                          _preedit,
                          typography: typography,
                          devicePixelRatio: MediaQuery.devicePixelRatioOf(
                            context,
                          ),
                          viewportTransform: _viewportTransform,
                          onConnectedPaint: _connectedPaint,
                        ),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: 0,
              bottom: 0,
              right: 0,
              width: 12,
              child: c.tmuxReadonly == null
                  ? HistoryScrollbar(controller: c)
                  : TmuxHistoryScrollbar(controller: c, tracker: _tmuxHistory),
            ),
            TerminalSuggestionsOverlay(
              controller: _suggestions,
              viewport: Size(constraints.maxWidth, constraints.maxHeight),
              cell: _cell,
              cursorColumn: c.metadata?.cursorColumn ?? 0,
              cursorRow: c.metadata?.cursorRow ?? 0,
              choose: (index, ticket) =>
                  _run(_chooseSuggestion(true, index: index, ticket: ticket)),
              delete: (index, ticket) => _run(_deleteSuggestion(index, ticket)),
            ),
            // Android free selection: a handle under each end of the
            // selection drags that end; a single pressed cell has its start
            // handle only (the finger extends the selection from it).
            if (_touch) ..._touchHandles(context, constraints.maxWidth),
            if (_searchOpen)
              Positioned(
                top: 0,
                right: 16,
                left: constraints.maxWidth > 700
                    ? constraints.maxWidth - 650
                    : 0,
                child: Material(
                  elevation: 4,
                  color: const Color(0xff263445),
                  child: ListenableBuilder(
                    listenable: c,
                    builder: (context, _) => Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                key: const ValueKey('terminal-search-field'),
                                controller: _searchField,
                                focusNode: _searchFocus,
                                autofocus: true,
                                decoration: const InputDecoration(
                                  isDense: true,
                                  labelText: '当前终端搜索',
                                ),
                                onChanged: (value) => _run(c.setSearch(value)),
                                onSubmitted: (_) => _run(c.navigateSearch(1)),
                              ),
                            ),
                            IconButton(
                              tooltip: '正则表达式',
                              isSelected: c.searchRegex,
                              onPressed: () => _run(
                                c.setSearch(
                                  _searchField.text,
                                  regex: !c.searchRegex,
                                ),
                              ),
                              icon: const Text('.*'),
                            ),
                            IconButton(
                              tooltip: '区分大小写',
                              isSelected: c.searchCaseSensitive,
                              onPressed: () => _run(
                                c.setSearch(
                                  _searchField.text,
                                  caseSensitive: !c.searchCaseSensitive,
                                ),
                              ),
                              icon: const Text('Aa'),
                            ),
                            Text(
                              c.searchBusy
                                  ? '搜索中…'
                                  : '${c.activeSearch == null ? 0 : c.searchOrdinal + 1}/${c.searchSummary?.count ?? 0}',
                            ),
                            IconButton(
                              tooltip: '上一个匹配',
                              onPressed: () => _run(c.navigateSearch(-1)),
                              icon: const Icon(Icons.keyboard_arrow_up),
                            ),
                            IconButton(
                              tooltip: '下一个匹配',
                              onPressed: () => _run(c.navigateSearch(1)),
                              icon: const Icon(Icons.keyboard_arrow_down),
                            ),
                            IconButton(
                              tooltip: '关闭搜索',
                              onPressed: hideSearch,
                              icon: const Icon(Icons.close),
                            ),
                          ],
                        ),
                        if (c.searchError != null)
                          Text(
                            c.searchError!,
                            style: const TextStyle(color: Colors.orangeAccent),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            Positioned(
              right: 28,
              bottom: 8,
              child: ListenableBuilder(
                listenable: c,
                builder: (context, _) => c.newOutputLines > 0
                    ? FilledButton.tonal(
                        onPressed: () => _run(c.seek(c.metadata!.historyLines)),
                        child: Text('${c.newOutputLines} 行新输出 · 回到底部'),
                      )
                    : const SizedBox.shrink(),
              ),
            ),
          ],
        );
      },
    );
  }

  @override
  TextEditingValue get currentTextEditingValue => _editing;
  @override
  AutofillScope? get currentAutofillScope => null;
  @override
  void updateEditingValue(TextEditingValue value) {
    if (!_focus.hasFocus || !(_connection?.attached ?? false)) return;
    final change = _ime.update(value);
    c.composing = _ime.composing;
    _suggestions.inputChanged();
    _preedit.value = change.preedit;
    var text = change.text;
    if (text.isNotEmpty) _suppressPassiveMouse = false;
    final flushed = _flushedDirectText;
    _flushedDirectText = null;
    if (flushed != null &&
        text.startsWith(flushed) &&
        debugNowMs() - _flushedDirectMs <= _flushStripWindowMs) {
      // The platform delivered (late) a character the fallback already sent
      // directly; strip it so the terminal receives exactly one copy.
      text = text.substring(flushed.length);
      _traceInput('strip', kind: text.runes.length);
    }
    final pending = _pendingTextKey;
    _pendingTextKey = null;
    _pendingTextTimer?.cancel();
    _pendingTextTimer = null;
    // A deletion or committed edit is real input at the prompt: snap a
    // scrolled-back view down before the bytes go out.
    if (change.erase > 0 || text.isNotEmpty) _snapToBottomForInput();
    // Windows can commit a navigation key's WM_CHAR through the text path
    // right after the handled key event (End arriving as a typed U+00FF).
    // A lone character committed that soon after a non-printing key, with
    // no printable key pending and nothing composing, is that echo, not
    // typing: it is dropped. The window is one-shot: the first edit or
    // composition after the navigation key closes it.
    final composing = _ime.composing;
    final lastNavigation = _nonPrintingKeyMs;
    final echo =
        lastNavigation != null &&
        debugNowMs() - lastNavigation <= _nonPrintingEchoWindowMs;
    final loneEcho =
        text.runes.length == 1 &&
        change.erase == 0 &&
        pending == null &&
        !composing &&
        echo;
    if (loneEcho) {
      _traceInput('strip-nonprinting');
      text = '';
    }
    if (loneEcho || text.isNotEmpty || change.erase > 0 || composing) {
      _nonPrintingKeyMs = null;
    }
    for (var i = 0; i < change.erase; i++) {
      _run(c.key(rust.KeyboardInput(key: 'Backspace', modifiers: 0, kind: 0)));
    }
    if (text.isNotEmpty) {
      if (change.erase == 0 &&
          pending != null &&
          pending.text == text &&
          text.runes.length == 1) {
        _traceInput('consumed');
        _run(c.key(pending));
      } else if (change.erase == 0 &&
          c.touchModifiers.value != 0 &&
          text.runes.length == 1) {
        // Android touch keybar sticky Ctrl/Alt: the soft keyboard commits
        // plain text rather than key events, so the armed modifier is applied
        // to this one character and consumed.
        final sticky = c.touchModifiers.value;
        c.touchModifierBits = 0;
        _traceInput('sticky', kind: sticky);
        _run(
          c.key(
            rust.KeyboardInput(
              key: text,
              text: text,
              modifiers: sticky,
              kind: 0,
            ),
          ),
        );
      } else {
        c.touchModifierBits = 0;
        _traceInput('commit', kind: text.runes.length);
        _run(c.text(text));
      }
    }
    _syncSuggestions();
  }

  @override
  void performAction(TextInputAction action) {
    if (!_focus.hasFocus || _ime.composing) return;
    _snapToBottomForInput();
    // Touch keybar sticky Shift + the soft keyboard's Enter: a line feed
    // (NL) instead of the carriage return, through the same controller
    // path. Hardware Shift+Enter keeps the negotiated encoding.
    if (touchShell && (c.touchModifiers.value & touchShiftModifier) != 0) {
      c.touchModifierBits = 0;
      _traceInput('sticky', kind: touchShiftModifier);
      _run(
        c.key(
          rust.KeyboardInput(
            key: 'Enter',
            modifiers: touchShiftModifier,
            kind: 0,
          ),
        ),
      );
    } else {
      _run(c.key(rust.KeyboardInput(key: 'Enter', modifiers: 0, kind: 0)));
    }
    _ime.reset();
    _connection?.setEditingState(_empty);
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}
  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}
  @override
  void showAutocorrectionPromptRect(int start, int end) {}
  @override
  void connectionClosed() {
    _connection = null;
    _focus.unfocus();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    c.composing = false;
    c.removeListener(_changed);
    _suggestions.dispose();
    _focus.removeListener(_focusChanged);
    _focus.dispose();
    _searchFocus.dispose();
    _searchField.dispose();
    _connection?.close();
    _pendingTextTimer?.cancel();
    _touchLongPress?.cancel();
    _dragScroll?.cancel();
    if (identical(c.touchTmux.tracker, _tmuxHistory)) {
      c.touchTmux.tracker = null;
    }
    _tmuxHistory.dispose();
    _blinkTimer?.cancel();
    _blink.dispose();
    _preedit.dispose();
    _hoverLink.dispose();
    _cache.dispose();
    super.dispose();
  }
}

/// One end of an Android free selection: a stem under the selection
/// boundary widening into a drop, like the platform text-selection handles.
/// The [width]x[height] box is the touch target; the 14x22 mark hangs
/// [padTop] below its top centre, its stem overlapping the selected row by
/// [stemOverlap] pixels.
class _TouchSelectionHandle extends StatelessWidget {
  const _TouchSelectionHandle({
    required this.color,
    required this.onDown,
    required this.onMove,
    required this.onUp,
    required this.onCancel,
  });
  static const width = 28.0, height = 40.0, padTop = 6.0, stemOverlap = 2.0;
  final Color color;
  final void Function(PointerDownEvent) onDown;
  final void Function(PointerMoveEvent) onMove;
  final void Function(PointerUpEvent) onUp;
  final void Function(PointerCancelEvent) onCancel;

  @override
  Widget build(BuildContext context) => Listener(
    // The box is the target, not just the mark: a finger aimed at the small
    // drop still grabs the handle.
    behavior: HitTestBehavior.opaque,
    onPointerDown: onDown,
    onPointerMove: onMove,
    onPointerUp: onUp,
    onPointerCancel: onCancel,
    child: Padding(
      padding: const EdgeInsets.only(top: padTop),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 3, height: 10, color: color),
          Container(
            key: const ValueKey('touch-selection-handle-mark'),
            width: 14,
            height: 12,
            decoration: BoxDecoration(
              color: color,
              borderRadius: const BorderRadius.vertical(
                bottom: Radius.circular(7),
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

/// The route owns this editor until it unmounts, including the exit animation.
/// Only an explicit final text result can be sent to the original session.
class TerminalPastePreview extends StatefulWidget {
  const TerminalPastePreview({
    super.key,
    required this.text,
    required this.target,
    required this.lines,
    required this.bytes,
  });
  final String text, target;
  final int lines, bytes;
  @override
  State<TerminalPastePreview> createState() => _TerminalPastePreviewState();
}

class _TerminalPastePreviewState extends State<TerminalPastePreview> {
  late final editor = TextEditingController(text: widget.text);
  late int _lines = widget.lines, _bytes = widget.bytes;
  @override
  void dispose() {
    editor.clear();
    editor.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(
      '确认粘贴 · $_lines 行 / $_bytes 字节',
      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
    ),
    content: SizedBox(
      width: 600,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '目标：${widget.target} · 多行内容可能执行多条命令',
            style: const TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 8),
          PasteEditor(
            controller: editor,
            onChanged: (text) => setState(() {
              var lines = 1;
              for (var i = 0; i < text.length; i++) {
                if (text.codeUnitAt(i) == 10 ||
                    (text.codeUnitAt(i) == 13 &&
                        (i + 1 == text.length ||
                            text.codeUnitAt(i + 1) != 10))) {
                  lines++;
                }
              }
              _lines = lines;
              _bytes = utf8.encode(text).length;
            }),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(
        autofocus: true,
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('terminal-paste-confirm'),
        onPressed: () {
          if (editor.value.composing.isValid &&
              !editor.value.composing.isCollapsed) {
            return;
          }
          final confirmed = editor.text;
          editor.clear();
          Navigator.pop(context, confirmed);
        },
        child: const Text('发送'),
      ),
    ],
  );
}
