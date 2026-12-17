import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/widgets.dart' show BuildContext, MediaQuery, View;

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

/// Landscape of the touch shell: a window at least this wide (before the
/// interface scale) gets the fixed left rail with the three panel entries
/// and a single-row key strip. The same width as the narrow breakpoint.
const touchLandscapeBreakpoint = touchNarrowBreakpoint;

/// Width of the SFTP toolbar row (scaled layout units) below which the row
/// keeps the two bookmark entries and demotes 新建文件夹 into 更多.
const touchToolbarCompactWidth = 400.0;

/// Touch shell: the host form (the whole page below the breakpoint) needs
/// this much height for the fixed title row, the fixed category tabs and a
/// fixed footer under a usable body — on a phone the footer's two rows of
/// buttons alone take about 140 layout units. Below it the actions scroll
/// with the fields under the pinned title and tabs (see
/// [touchFormMinBody]), and the page's own title row above the form gives
/// way while the form is up.
const touchFormFixedFooterMinHeight = 340.0;

/// Touch shell: the least body a host form keeps under its pinned title row
/// and category tabs. A shorter window (landscape at a large interface
/// scale) scrolls the whole form — title, tabs, fields and actions
/// together — instead of squeezing the fields between fixed rows.
const touchFormMinBody = 150.0;

/// Touch shell: a side panel (SFTP, 本地文件) shorter than this in layout
/// units drops its title row — in landscape the rail beside it already
/// offers the queue and the way to collapse — so the list keeps the height.
const touchPanelCompactHeight = 205.0;

/// Touch shell: a side panel shorter than this also drops its bottom status
/// row (the terminal-link tools); the path and the toolbar stay.
const touchPanelBareHeight = 150.0;

/// Touch shell: a file list area (column header included) shorter than this
/// hides the column header and gives its row to the entries — the header
/// plus one entry row must fit for the header to pay off.
const touchListHeaderMinHeight = 70.0;

/// Touch shell: a transfer-queue panel shorter than this drops its title
/// row (the rail beside it has the queue) so the tasks keep a usable
/// height under the session filter row.
const touchQueueCompactHeight = 104.0;

/// Touch shell: the most of the host list column the search, filter and
/// drop-target rows may take. A short window (landscape at a large
/// interface scale) scrolls them inside that share; whatever a taller
/// window leaves unused goes to the host list below them, never to an
/// empty band.
const touchListControlsMaxFraction = 0.4;

/// The window's width in logical pixels before the interface scale: the
/// view's physical width over its real pixel ratio. Every layout breakpoint
/// of the touch shell (narrow / landscape, the rail, the key strip rows) is
/// decided on this width, so enlarging the interface never turns a tablet
/// into a phone layout.
double touchWindowWidth(BuildContext context) {
  // The view's own properties never notify their readers (see `View.of`):
  // a rotation would leave every breakpoint at its stale value until some
  // unrelated rebuild. The MediaQuery below the interface scale follows the
  // window's size all the same, so depending on it rebuilds the caller.
  MediaQuery.maybeSizeOf(context);
  final view = View.of(context);
  return view.physicalSize.width / view.devicePixelRatio;
}

/// True while the window is narrower than [touchNarrowBreakpoint] before the
/// interface scale: one pane at a time with the bottom navigation.
bool touchNarrowLayout(BuildContext context) =>
    touchWindowWidth(context) < touchNarrowBreakpoint;

/// True while the window is at least [touchLandscapeBreakpoint] wide before
/// the interface scale: the fixed rail, the side panel and the terminal
/// share the row, and the key strip is a single line.
bool touchLandscapeLayout(BuildContext context) =>
    touchWindowWidth(context) >= touchLandscapeBreakpoint;
