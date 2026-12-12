import 'dart:async';

import '../src/rust/api.dart' as rust;
import 'controller.dart';
import 'tmux_history.dart';

/// Android touch shell: a one-finger drag also scrolls the history tmux keeps
/// on the remote, where the terminal itself has none to scroll (tmux draws in
/// the alternate screen, so the local scrollback stays empty). Desktop never
/// uses this.
///
/// Two routes, by what the app knows about the session:
///
/// - An attached tmux session the app holds the identity of: the pane's view
///   is moved through the guarded history request the desktop rail uses,
///   which enters and leaves copy-mode on the tmux side under that identity.
/// - A tmux session the app holds no identity for (`tmux` typed in a plain
///   shell): only keys can reach it. They are sent only after the user
///   confirmed that this screen is tmux and named its prefix, because the
///   same keys are plain input to any other full-screen program. The pane is
///   then scrolled with tmux's copy-mode view keys (Ctrl+Y up, Ctrl+E down,
///   the same bindings in the emacs and the vi table) and left with `q`.
///   The confirmation lasts for this alternate-screen episode only.
///
/// Copy-mode is never entered by selection: a long press stays a local
/// selection of what is on screen. While history is up, the next input from
/// this device leaves copy-mode first, so keys reach the live pane again.
/// Nothing here reconnects or rewrites the terminal's own content.
class TouchTmuxScroll {
  TouchTmuxScroll(this._c);
  final TerminalController _c;

  /// The tmux prefix key the user confirmed for this alternate-screen
  /// episode: `'b'` (Ctrl+B, the tmux default) or `'a'` (Ctrl+A); null while
  /// unconfirmed or declined.
  String? prefix;

  /// Whether this episode already asked; a declined or dismissed question is
  /// not repeated until another program takes the alternate screen.
  bool offered = false;

  /// Lines of tmux history the copy-mode keys showed above the live view.
  int _lines = 0;

  /// The guarded route asked for a position above the live view.
  bool _sought = false;
  Future<void>? _leaving;

  /// The view's shared history tracker of an attached session; set by the
  /// terminal view while it is mounted.
  TmuxHistoryTracker? tracker;

  /// Copy-mode is up because of a drag, or its exit is still on its way.
  bool get pending => _lines > 0 || _sought || _leaving != null;

  /// The program that owned the alternate screen is gone: whatever was
  /// confirmed about it (tmux, prefix) no longer holds, and its copy-mode
  /// went with it.
  void leftAlternateScreen() {
    prefix = null;
    offered = false;
    _lines = 0;
    _sought = false;
  }

  /// A drag of [lines] (positive: towards older history) on a screen the
  /// local terminal cannot scroll. Returns true when the drag needs nothing
  /// else; false when the keys route is the remaining way and may be offered
  /// to the user (never for a read-only viewer: tmux refuses copy-mode there).
  bool drag(int lines) {
    if (!_c.connected) return true;
    final attached = _c.tmuxReadonly;
    if (attached == null) {
      final prefix = this.prefix;
      if (prefix == null) return false;
      unawaited(_scrollKeys(lines, prefix));
      return true;
    }
    final tracker = this.tracker;
    // The app attached this session: move the pane's view through the
    // guarded request. A read-only viewer cannot enter copy-mode.
    if (attached || tracker == null) return true;
    final target = tracker.dragBy(lines);
    if (target != null) {
      if (target > 0) {
        _sought = true;
      } else if (_sought) {
        // Back at the live view: wait for the cancel to be answered before
        // any input continues, as after a tap.
        unawaited(leave());
      }
      return true;
    }
    // Not proven scrollable. Only a server without the history support
    // leaves the keys as a route worth offering; a snapshot still loading
    // says nothing yet.
    return tracker.error == null;
  }

  /// The drag ended: the next one starts from the position the server reports.
  void dragEnd() => tracker?.dragEnd();

  Future<void> _scrollKeys(int lines, String prefix) async {
    // Dragging down on the live view has nothing to reveal, and Ctrl+E is
    // plain input (end of line) outside copy-mode: send nothing.
    if (lines == 0 || lines < 0 && _lines == 0) return;
    final entering = _lines == 0;
    final next = (_lines + lines).clamp(0, _shownLimit);
    final leaving = next == 0;
    _lines = next;
    await _c.orderedKeys([
      if (entering) ...[_ctrl(prefix), _plain('[', '[')],
      // One view line per line of finger travel; tmux stops at its real
      // history, so an over-count only costs extra travel on the way back.
      for (var i = 0; i < lines.abs(); i++) _ctrl(lines > 0 ? 'y' : 'e'),
      if (leaving) _plain('q', 'q'),
    ]);
  }

  /// Leaves copy-mode before input from this device continues, so the input
  /// reaches the live pane. Concurrent callers share one exit.
  ///
  /// [key] / [text] is the input about to be sent. On the keys route a plain
  /// `q` is exactly the key that leaves copy-mode, so it is sent once as the
  /// exit and reported as consumed instead of being sent twice.
  Future<bool> leave({rust.KeyboardInput? key, String? text}) async {
    final pending = _leaving;
    if (_lines == 0 && !_sought) {
      await pending;
      return false;
    }
    final keys = _lines > 0;
    final consumed =
        keys &&
        (key != null
            ? key.key == 'q' &&
                  key.kind != 2 &&
                  key.modifiers == 0 &&
                  (key.text ?? 'q') == 'q'
            : text == 'q');
    _lines = 0;
    _sought = false;
    final leaving = () async {
      if (keys) {
        await _c.orderedKeys([_plain('q', 'q')]);
      } else {
        try {
          await tracker?.leaveCopyMode().timeout(const Duration(seconds: 3));
        } catch (_) {
          // The inspection channel is busy or the session changed: the
          // user's own `q` still leaves copy-mode; nothing else is sent.
        }
      }
    }();
    _leaving = leaving;
    try {
      await leaving;
    } finally {
      if (identical(_leaving, leaving)) _leaving = null;
    }
    return consumed;
  }

  /// Upper bound of the line counter: tmux stops at its real history, so the
  /// count only needs to stay finite for a long fling.
  static const _shownLimit = 1 << 20;
}

rust.KeyboardInput _ctrl(String key) =>
    rust.KeyboardInput(key: key, modifiers: 4, kind: 0);

rust.KeyboardInput _plain(String key, String text) =>
    rust.KeyboardInput(key: key, text: text, modifiers: 0, kind: 0);
