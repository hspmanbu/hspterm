import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_notice.dart';
import '../platform/android_file.dart';
import '../platform/local_storage.dart';
import '../platform/touch_shell.dart';
import '../run_log.dart';
import '../workbench/file_preview.dart' show openAsMimes;
import '../workbench/local_files_model.dart';
import '../workbench/local_location_memory.dart' show RememberedLocalLocation;
import '../workbench/model.dart' show LiveTerminalSession, LiveWorkbenchModel;
import '../workbench/panel_transfer.dart';
import '../workbench/remote_move_target.dart' show showRemoteMoveTarget;
import 'design.dart';
import 'file_columns_touch.dart';
import 'file_scrollbar.dart';
import 'files.dart';
import 'model.dart';
import 'queue.dart';
import 'touch_downloads.dart';

/// The "本地文件" pane: the SFTP panel's list (columns, sort, filter,
/// multi-select) over the device's own storage — on Android the app's
/// directory, the whole shared storage under Android 11+ "所有文件访问权限"
/// (tapping that location without the grant opens the dialog that sends the
/// user to the system settings page; Android 10 and below authorize folders
/// through the Storage Access Framework instead), and every authorized
/// folder; on a desktop the app's data directory alone — plus the transfer
/// queue page and the download line the SFTP pane has. One toolbar row
/// serves both states: nothing selected shows 新建 and 粘贴, a selection
/// switches the same row to 已选 N 项 + its actions, so the list never
/// moves. Nothing here connects anything: "发送到 SFTP" hands the resolved
/// local paths to the focused session's queue. In [LocalFilesPanel.picker]
/// mode the same list picks a download location (see
/// `showLocalDirectoryPicker`).
///
/// On the desktop (the icon rail's 本地文件 entry) the list takes the SFTP
/// list's own mouse and keyboard: a press selects (Ctrl toggles, Shift
/// spans from the anchor), a double click opens a file with the system
/// default program, a right click opens the file menu (打开, 打开所在位置,
/// 复制 / 剪切 / 粘贴, 重命名, 新建, 删除, 刷新, 属性) and on blank space the
/// folder menu, a left drag on blank space sweeps a rubber band over the
/// rows, a click on blank space clears the selection, and Delete / F2 /
/// Enter act on it. The touch shell keeps its tap and long-press paths.
class LocalFilesSidebar extends StatelessWidget {
  const LocalFilesSidebar({super.key, required this.model, this.queueBuilder});
  final WorkbenchModel model;
  final WidgetBuilder? queueBuilder;

  @override
  Widget build(BuildContext context) {
    if (touchShell) {
      return Material(
        color: Theme.of(context).colorScheme.surface,
        child: model.queueMaximized
            ? queueBuilder?.call(context) ?? TransferQueue(model: model)
            : Column(
                children: [
                  Expanded(child: LocalFilesPanel(model: model)),
                  TouchDownloadLine(model: model),
                ],
              ),
      );
    }
    return LayoutBuilder(
      builder: (context, bounds) {
        final height = model.queueHeight.clamp(
          130.0,
          (bounds.maxHeight * .57).clamp(130, 600),
        );
        return Material(
          color: Theme.of(context).colorScheme.surface,
          child: Column(
            children: [
              if (!model.queueMaximized)
                Expanded(child: LocalFilesPanel(model: model)),
              if (!model.queueMaximized)
                ColoredBox(
                  color: Theme.of(context).colorScheme.primary
                      .withValues(alpha: .15),
                  child: ResizeGrip(
                    key: const ValueKey('queue-grip'),
                    horizontal: false,
                    onDelta: (d) {
                      model.queueHeight = (model.queueHeight - d).clamp(
                        130,
                        bounds.maxHeight * .75,
                      );
                      model.changed();
                    },
                  ),
                ),
              SizedBox(
                height: model.queueMaximized
                    ? bounds.maxHeight
                    : height.toDouble(),
                child:
                    queueBuilder?.call(context) ?? TransferQueue(model: model),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Columns of the local list: the shared vocabulary minus permissions and
/// owner, which a phone's storage does not report.
const _localColumnIds = ['name', 'size', 'modified', 'kind'];

/// The location menu's icon for a root: the phone's storages and the
/// authorized folders on Android, the desktop's well-known folders (a U 盘
/// among the drive letters), the app's own directory on either.
IconData localRootIcon(LocalRoot root) => switch (root.kind) {
  LocalRootKind.app =>
    androidSafSupported
        ? Icons.phone_android_outlined
        : Icons.folder_special_outlined,
  LocalRootKind.storage => Icons.sd_storage_outlined,
  LocalRootKind.volume => Icons.usb,
  LocalRootKind.tree => Icons.folder_shared_outlined,
  LocalRootKind.home => Icons.home_outlined,
  LocalRootKind.downloads => Icons.download_outlined,
  LocalRootKind.desktop => Icons.desktop_windows_outlined,
  LocalRootKind.documents => Icons.description_outlined,
  LocalRootKind.drive => root.removable ? Icons.usb : Icons.storage_outlined,
};

class LocalFilesPanel extends StatefulWidget {
  const LocalFilesPanel({
    super.key,
    required this.model,
    this.store,
    this.picker = false,
  });
  final WorkbenchModel model;

  /// A controller other than the workbench's own: the download-location
  /// picker browses with its own directory and history, leaving the main
  /// panel where it was.
  final LocalFilesController? store;

  /// Picker mode: no multi-select, a tap enters folders only, and no queue
  /// or collapse entries — the host dialog's button returns the directory
  /// shown (see `showLocalDirectoryPicker`).
  final bool picker;

  @override
  State<LocalFilesPanel> createState() => _LocalFilesPanelState();
}

/// The panel watches the app lifecycle on Android: "去设置" opens the
/// permission page as another activity, and the grant is picked up when
/// the user comes back.
class _LocalFilesPanelState extends State<LocalFilesPanel>
    with WidgetsBindingObserver {
  WorkbenchModel get m => widget.model;
  LocalFilesController get store => widget.store ?? m.localStore;
  bool get _picker => widget.picker;
  final _fileMenu = MenuController();
  final _fileMenuAnchor = GlobalKey();
  final selected = <String>{};
  String? anchor;
  bool _multiSelect = false;
  final _filter = TextEditingController();
  bool filtering = false, hidden = false, compact = false, foldersFirst = true;
  int sortColumn = 0;
  bool ascending = true;
  final widths = <String, double>{...fileColumnDefaultWidths};

  /// Touch shell column resizing, the same three paths as the SFTP list
  /// (boundary zones with a guide line, long-press handles, 列设置 under
  /// 更多); the widths and the sort are remembered on this device under 本地.
  bool get _touch => touchShell;
  bool _touchColumns = false;
  double? _touchGuideX, _touchGuideOrigin, _touchDragBase;
  final _listStackKey = GlobalKey();
  final _headerKey = GlobalKey();
  Timer? _widthSave;
  VoidCallback? _flushWidths;

  /// Desktop: the list's own focus, so Delete / F2 / Enter reach it while a
  /// text field below it (the filter) keeps its own keys.
  final _focus = FocusNode();

  /// Desktop rubber-band selection, the SFTP list's: a primary mouse press
  /// on the list's blank space — below the last row or right of the columns —
  /// that moves past [_rubberBandSlop] draws a translucent rectangle; every
  /// row it crosses joins the selection (Ctrl adds to what was selected when
  /// the band appeared, Shift spans from the anchor, otherwise the band
  /// replaces it). A press on a row never starts one (the row's press-select
  /// keeps that pointer), and the header, column grips, scrollbar strips, an
  /// open menu, the picker and the touch shell are left alone. A press
  /// released before the slop is a click on blank space: it clears the
  /// selection, with Ctrl or Shift held it keeps it.
  static const _rubberBandSlop = 4.0;

  /// The right and bottom strips under the two viewport scrollbars, where a
  /// press belongs to the thumb rather than the list.
  static const _scrollbarChrome = 14.0;

  /// Holding the pointer this close to the list's top or bottom edge scrolls
  /// the list by [_bandScrollStep] every [_bandScrollTick] while the band is
  /// active, so rows keep sweeping through the rectangle.
  static const _bandEdgeZone = 28.0;
  static const _bandScrollStep = 14.0;
  static const _bandScrollTick = Duration(milliseconds: 48);
  _RubberBand? _band;
  Timer? _bandScroll;
  final _listKey = GlobalKey();

  /// The model revision whose remembered layout and sort this panel shows;
  /// a change (the device record arriving after the panel mounted, a
  /// layout written elsewhere) re-applies both, like the SFTP panel.
  Object? _defaultsRevision;
  List<DemoFile>? _visible;
  Object? _visibleKey;
  final _horizontal = ScrollController();
  final _vertical = ScrollController();
  bool _busy = false;

  double get _rowHeight => (compact ? 28 : 33.0);
  double get _nameSize => 11.0;
  double get _metaSize => 10.0;

  @override
  void initState() {
    super.initState();
    // Android resumes with a permission that may have changed; a desktop
    // resumes with a U 盘 possibly plugged in or pulled out — the roots are
    // read again either way (see LocalFilesController.resumed).
    WidgetsBinding.instance.addObserver(this);
    _applyRemembered();
    _start();
  }

  @override
  void didUpdateWidget(covariant LocalFilesPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _applyRemembered();
    // A path asked for while the panel was already up (the download
    // notice's 打开所在位置 where the system launcher opened nothing, see
    // WorkbenchModel.showLocalFiles): revealed here, the way _start does on
    // the first mount. The picker browses its own store.
    final request = m.localFilesRequest;
    if (request != null && !_picker && widget.store == null) {
      m.localFilesRequest = null;
      run(store.revealPath(request));
    }
  }

  /// The remembered widths and sort of the last visit (the device record
  /// under the reserved 本地 key); only ids this build shows survive,
  /// anything else keeps the default. Re-runs when the model's remembered
  /// state changes: the record is restored in the background after the
  /// catalog loads, and a panel that mounted before that reply arrived
  /// (the landscape start page) would otherwise keep the defaults until
  /// it was reopened. A width still debouncing is flushed first so the
  /// user's own drag is never overwritten by the older record.
  void _applyRemembered() {
    final revision = (m, m.fileDefaultsRevision);
    if (_defaultsRevision == revision) return;
    _widthSave?.cancel();
    _flushWidths?.call();
    _defaultsRevision = revision;
    widths
      ..clear()
      ..addAll(fileColumnDefaultWidths);
    final layout = m.rememberedColumns(localFilesColumnKey);
    if (layout != null) {
      for (final entry in layout.widths.entries) {
        final width = entry.value;
        if (_localColumnIds.contains(entry.key) &&
            width.isFinite &&
            width >= fileColumnMinWidth &&
            width <= fileColumnMaxWidth) {
          widths[entry.key] = width;
        }
      }
    }
    sortColumn = 0;
    ascending = true;
    if (m.rememberedSort(localFilesColumnKey) case final sort?) {
      if (sort.$1 >= 0 && sort.$1 < _localColumnIds.length) {
        sortColumn = sort.$1;
        ascending = sort.$2;
      }
    }
    _visible = null;
  }

  /// Remembers the widths under 本地 (drag updates are debounced, a settled
  /// drag or a dialog applies at once).
  void _rememberWidths({bool debounce = false}) {
    _widthSave?.cancel();
    void save() {
      _flushWidths = null;
      m.rememberColumns(
        localFilesColumnKey,
        SftpColumnLayout(
          order: List.of(_localColumnIds),
          hidden: const {},
          widths: Map.of(widths),
        ),
      );
    }

    _flushWidths = save;
    if (debounce) {
      _widthSave = Timer(const Duration(milliseconds: 800), save);
    } else {
      save();
    }
  }

  /// A header tap sorts by [index] (the canonical column index) and, like
  /// the SFTP list, remembers the sort under 本地 for the next visit.
  void _sort(int index) {
    setState(() {
      ascending = sortColumn == index ? !ascending : true;
      sortColumn = index;
    });
    if (!m.isMock) {
      m.rememberSort(localFilesColumnKey, index, ascending);
    }
  }

  /// The column an edge of [cell]'s header adjusts and the drag bookkeeping
  /// for it (the guide line follows the width, not the finger).
  TouchColumnResizeCallbacks _touchResize(String cell, TouchColumnEdge edge) =>
      (
        start: (strip) {
          final target = touchResizeTargetColumn(_localColumnIds, cell, edge);
          if (target == null) return;
          final stripBox = strip.findRenderObject();
          final stack = _listStackKey.currentContext?.findRenderObject();
          if (stripBox is! RenderBox || stack is! RenderBox) return;
          final boundary = stripBox.localToGlobal(
            Offset(
              edge == TouchColumnEdge.trailing ? touchColumnResizeZone : 0,
              0,
            ),
          );
          _touchDragBase = widths[target] ?? fileColumnDefaultWidths[target]!;
          _touchGuideOrigin = stack.globalToLocal(boundary).dx;
          setState(() => _touchGuideX = _touchGuideOrigin);
          unawaited(touchColumnHaptic());
        },
        delta: (dx) {
          final target = touchResizeTargetColumn(_localColumnIds, cell, edge);
          final base = _touchDragBase, origin = _touchGuideOrigin;
          if (target == null || base == null || origin == null) return;
          setState(() {
            final next = clampFileColumnWidth((widths[target] ?? base) + dx);
            widths[target] = next;
            _touchGuideX = origin + (next - base);
            _rememberWidths(debounce: true);
          });
        },
        end: () {
          if (_touchDragBase == null) return;
          _touchDragBase = null;
          setState(() => _touchGuideX = null);
          _rememberWidths();
        },
      );

  /// 更多 → 列设置: every column's width with − / + and a slider.
  Future<void> _touchColumnSettings() async {
    final result = await showFileColumnWidthsDialog(
      context,
      columns: _localColumnIds,
      labels: fileColumnLabels,
      widths: widths,
      defaults: fileColumnDefaultWidths,
    );
    if (result == null || !mounted) return;
    setState(() {
      for (final entry in result.entries) {
        if (_localColumnIds.contains(entry.key)) {
          widths[entry.key] = clampFileColumnWidth(entry.value);
        }
      }
    });
    _rememberWidths();
  }

  /// A press outside the header leaves the adjust mode.
  void _touchOutsideHeader(PointerDownEvent event) {
    if (!_touchColumns) return;
    final header = _headerKey.currentContext?.findRenderObject();
    if (header is RenderBox &&
        (header.localToGlobal(Offset.zero) & header.size).contains(
          event.position,
        )) {
      return;
    }
    setState(() => _touchColumns = false);
  }

  /// Header cell of the touch shell: sorting tap in the middle, ±12dp
  /// resize zones at the edges, long press enters the adjust mode.
  Widget _touchHeaderCell(BuildContext context, String id) {
    final index = fileColumnIds.indexOf(id);
    return Stack(
      children: [
        Positioned.fill(
          key: ValueKey('local-column-cell-$id'),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onLongPress: _touchColumns
                ? null
                : () {
                    setState(() => _touchColumns = true);
                    unawaited(touchColumnHaptic());
                  },
            child: InkWell(
              key: ValueKey('local-column-$id'),
              onTap: _touchColumns ? null : () => _sort(index),
              child: Padding(
                padding: const EdgeInsets.only(left: 10, right: 10),
                child: Text(
                  '${fileColumnLabels[id] ?? id}${sortColumn == index ? (ascending ? '  ↑' : '  ↓') : ''}',
                  style: TextStyle(
                    fontSize: _metaSize,
                    color: Theme.of(context).hintColor,
                  ),
                ),
              ),
            ),
          ),
        ),
        TouchColumnResizeZone(
          edge: TouchColumnEdge.leading,
          callbacks: _touchResize(id, TouchColumnEdge.leading),
        ),
        TouchColumnResizeZone(
          edge: TouchColumnEdge.trailing,
          callbacks: _touchResize(id, TouchColumnEdge.trailing),
        ),
      ],
    );
  }

  /// One handle on every column's right boundary (adjust mode).
  List<Widget> _touchHandles() {
    final handles = <Widget>[];
    var x = 0.0;
    for (final id in _localColumnIds) {
      x += widths[id] ?? fileColumnDefaultWidths[id]!;
      handles.add(
        TouchColumnHandle(
          key: ValueKey('local-column-handle-$id'),
          left: x,
          callbacks: _touchResize(id, TouchColumnEdge.trailing),
        ),
      );
    }
    return handles;
  }

  /// The dividers of the touch header: a vertical line on every boundary
  /// between two columns (none after the last), following the widths. They
  /// paint only, under the handles of the adjust mode.
  List<Widget> _touchDividers() {
    final dividers = <Widget>[];
    var x = 0.0;
    for (final id in _localColumnIds.take(_localColumnIds.length - 1)) {
      x += widths[id] ?? fileColumnDefaultWidths[id]!;
      dividers.add(
        TouchColumnDivider(key: ValueKey('local-column-divider-$id'), left: x),
      );
    }
    return dividers;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) run(store.resumed());
  }

  Future<void> _start() async {
    try {
      if (_picker) {
        await store.start();
        return;
      }
      final request = m.localFilesRequest;
      m.localFilesRequest = null;
      await store.start(openPath: request);
    } on Object {
      // Reported through the controller's error banner.
    }
    await _drainNotice();
  }

  /// The controller fell back from the place it last stood on (a drive
  /// pulled out, a folder revoked): told once, as a warning.
  Future<void> _drainNotice() async {
    final text = store.fallbackNotice;
    if (text == null) return;
    store.fallbackNotice = null;
    if (!mounted) return;
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) notice(context, text, level: AppNoticeLevel.warning);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _widthSave?.cancel();
    _bandReset();
    _focus.dispose();
    // A width still debouncing (desktop drag that ended as the panel
    // closed) is written now, like the SFTP panel's.
    _flushWidths?.call();
    _filter.dispose();
    _horizontal.dispose();
    _vertical.dispose();
    super.dispose();
  }

  LocalEntry? _entryOf(DemoFile file) {
    for (final entry in store.entries) {
      if ((entry.path ?? entry.uri ?? entry.name) == file.id) return entry;
    }
    return null;
  }

  List<LocalEntry> get _selectedEntries {
    final result = <LocalEntry>[];
    for (final file in visible) {
      if (!selected.contains(file.id)) continue;
      final entry = _entryOf(file);
      if (entry != null) result.add(entry);
    }
    return result;
  }

  List<DemoFile> get visible {
    final cached = _visible;
    if (cached != null) return cached;
    final query = _filter.text.toLowerCase();
    final list = store.entries
        .map((e) => e.toDemoFile())
        .where(
          (f) =>
              (hidden || !f.name.startsWith('.')) &&
              f.name.toLowerCase().contains(query),
        )
        .toList();
    list.sort((a, b) {
      if (foldersFirst && a.folder != b.folder) return a.folder ? -1 : 1;
      final x = switch (sortColumn) {
        1 =>
          a.byteSize != null && b.byteSize != null
              ? a.byteSize!.compareTo(b.byteSize!)
              : a.size.compareTo(b.size),
        2 =>
          a.modifiedEpoch != null && b.modifiedEpoch != null
              ? a.modifiedEpoch!.compareTo(b.modifiedEpoch!)
              : a.modified.compareTo(b.modified),
        3 => compareFileText(a.kind, b.kind),
        _ => compareFileText(a.name, b.name),
      };
      return ascending ? x : -x;
    });
    return _visible = list;
  }

  /// Runs a controller action; a failure is reported, and a fallback the
  /// controller made on the way (a drive pulled out while the app was
  /// away) is told once.
  void run(Future<void> work) => unawaited(
    work
        .catchError((Object error) {
          if (mounted) {
            notice(context, '操作失败：$error', level: AppNoticeLevel.error);
          }
        })
        .then((_) => _drainNotice()),
  );

  // --- touch selection -----------------------------------------------------

  void _toggle(DemoFile f) {
    if (!selected.add(f.id)) selected.remove(f.id);
    anchor = f.id;
    setState(() {});
  }

  void _longPress(DemoFile f) {
    // Picker mode selects nothing: a tap enters a folder, that is all.
    if (_picker) return;
    if (!_multiSelect) {
      _multiSelect = true;
      selected
        ..clear()
        ..add(f.id);
    } else {
      _toggle(f);
    }
    anchor = f.id;
    setState(() {});
    unawaited(HapticFeedback.selectionClick());
  }

  void _tap(DemoFile f) {
    if (_picker) {
      // Only folders open; a file is not a download location.
      final entry = f.folder ? _entryOf(f) : null;
      if (entry != null) run(store.openEntry(entry));
      return;
    }
    if (_multiSelect) {
      _toggle(f);
      return;
    }
    _open(f);
  }

  /// Opens a row the way a double click does on the desktop and a tap on the
  /// touch shell: a folder is listed, a file goes to the system (the
  /// default program on a desktop).
  void _open(DemoFile f) {
    final entry = _entryOf(f);
    if (entry == null) return;
    run(store.openEntry(entry).then((_) => _refreshSelection()));
  }

  // --- desktop selection ---------------------------------------------------

  /// A primary press on a row (desktop): Shift spans from the anchor, Ctrl
  /// toggles, otherwise the row replaces the selection — the SFTP list's
  /// rule. Picker mode selects nothing.
  void _select(DemoFile f) {
    if (_picker) return;
    _focus.requestFocus();
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isShiftPressed &&
        anchor != null &&
        visible.any((r) => r.id == anchor)) {
      final a = visible.indexWhere((r) => r.id == anchor);
      final b = visible.indexOf(f);
      selected.addAll(
        visible.sublist(a < b ? a : b, (a > b ? a : b) + 1).map((r) => r.id),
      );
    } else if (keyboard.isControlPressed) {
      if (!selected.add(f.id)) selected.remove(f.id);
      anchor = f.id;
    } else {
      selected
        ..clear()
        ..add(f.id);
      anchor = f.id;
    }
    setState(() {});
  }

  /// Everything selected, in list order (the parent entry is never in it).
  List<DemoFile> get _selectedFiles => [
    for (final f in visible)
      if (selected.contains(f.id)) f,
  ];

  /// Delete / F2 / Enter / Ctrl+A of the list (desktop): file actions belong
  /// to the list's primary focus only, never to the filter field below it.
  KeyEventResult _onListKey(FocusNode node, KeyEvent event) {
    if (!node.hasPrimaryFocus || event is! KeyDownEvent || _picker) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.f2) {
      final row = _singleSelected, entry = row == null ? null : _entryOf(row);
      if (entry != null && !_busy) run(_rename(entry));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.delete) {
      if (selected.isNotEmpty && !_busy) _action('delete');
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter) {
      final row = _singleSelected ?? _selectedFiles.firstOrNull;
      if (row != null) _open(row);
      return KeyEventResult.handled;
    }
    if (HardwareKeyboard.instance.isControlPressed &&
        key == LogicalKeyboardKey.keyA) {
      setState(() => selected.addAll(visible.map((f) => f.id)));
      return KeyEventResult.handled;
    }
    // No Ctrl+C/X/V file shortcuts (the remote list's rule).
    return KeyEventResult.ignored;
  }

  RenderBox? _laid(GlobalKey key) {
    final box = key.currentContext?.findRenderObject();
    return box is RenderBox && box.attached && box.hasSize ? box : null;
  }

  /// The list viewport in stack coordinates — clear of the scrollbar strips,
  /// starting under the header — with the stack and list boxes, or null
  /// before layout.
  ({Rect region, RenderBox stack, RenderBox list})? _bandGeometry() {
    final stack = _laid(_listStackKey), list = _laid(_listKey);
    if (stack == null || list == null) return null;
    final top = stack.globalToLocal(list.localToGlobal(Offset.zero)).dy;
    final region = Rect.fromLTWH(
      0,
      top,
      stack.size.width - _scrollbarChrome,
      stack.size.height - _scrollbarChrome - top,
    );
    if (region.width <= 0 || region.height <= 0) return null;
    return (region: region, stack: stack, list: list);
  }

  double get _scrollY => _vertical.hasClients ? _vertical.position.pixels : 0.0;

  /// The list slot (0 = the parent entry, 1..n the visible files) at
  /// content height [y]; below the list it is `visible.length + 1`, above
  /// it -1. Every row is exactly [_rowHeight] high.
  int _rowAt(double y) => (y / _rowHeight).floor();

  /// The list slots crossing the content span [top, bottom) (inclusive), or
  /// null when the span lies beside the rows.
  (int, int)? _rowsIn(double top, double bottom) {
    if (bottom <= top) return null;
    final count = visible.length + 1;
    var first = _rowAt(top), last = _rowAt(bottom);
    if (last > first && last * _rowHeight >= bottom) last--;
    if (first > last || first >= count || last < 0) return null;
    return (first < 0 ? 0 : first, last >= count ? count - 1 : last);
  }

  void _bandDown(PointerDownEvent event) {
    if (_touch ||
        _picker ||
        _band != null ||
        _fileMenu.isOpen ||
        event.kind != PointerDeviceKind.mouse ||
        event.buttons != kPrimaryMouseButton) {
      return;
    }
    final geometry = _bandGeometry();
    if (geometry == null) return;
    final at = geometry.stack.globalToLocal(event.position);
    if (!geometry.region.contains(at)) return;
    // On a row (inside the columns, on a row's vertical span, the parent
    // entry included) the row keeps the press: its press-select is
    // untouched. Only blank space bands.
    final inList = geometry.list.globalToLocal(event.position);
    final slot = _rowAt(inList.dy + _scrollY);
    final onRow =
        inList.dx >= 0 &&
        inList.dx < geometry.list.size.width &&
        slot >= 0 &&
        slot <= visible.length;
    if (onRow) return;
    _band = _RubberBand(event.pointer, at);
  }

  void _bandMove(PointerMoveEvent event) {
    final band = _band;
    if (band == null || event.pointer != band.pointer) return;
    if (event.buttons != kPrimaryMouseButton) {
      // Another button joined, or the primary one left while another was
      // held: the band is over and keeps what it swept.
      _bandEnd();
      return;
    }
    final geometry = _bandGeometry();
    if (geometry == null) return;
    final at = geometry.stack.globalToLocal(event.position);
    band.current = Offset(
      at.dx.clamp(geometry.region.left, geometry.region.right),
      at.dy.clamp(geometry.region.top, geometry.region.bottom),
    );
    if (!band.active) {
      if ((band.current - band.origin).distance < _rubberBandSlop) return;
      band.active = true;
      band
        ..additive = HardwareKeyboard.instance.isControlPressed
        ..spanning = HardwareKeyboard.instance.isShiftPressed
        ..base = Set.of(selected)
        ..baseAnchor = anchor;
      _focus.requestFocus();
      _vertical.addListener(_bandRecompute);
      _bandScroll = Timer.periodic(_bandScrollTick, (_) => _bandAutoScroll());
    }
    _bandApply(geometry);
    setState(() {});
  }

  void _bandUp(PointerEvent event) {
    final band = _band;
    if (band == null || event.pointer != band.pointer) return;
    if (event is PointerCancelEvent) {
      // A cancelled pointer (the system took it) undoes the sweep.
      if (band.active) {
        selected
          ..clear()
          ..addAll(band.base);
        anchor = band.baseAnchor;
      }
    } else if (event is PointerUpEvent && !band.active) {
      // A click on blank space (released before the slop, no rectangle)
      // clears the selection the way it does in every file manager; Ctrl or
      // Shift held keeps it, like a modified click on a row.
      final keyboard = HardwareKeyboard.instance;
      if (!keyboard.isControlPressed && !keyboard.isShiftPressed) {
        _focus.requestFocus();
        selected.clear();
        anchor = null;
      }
    }
    _bandEnd();
  }

  void _bandEnd() {
    _bandReset();
    if (mounted) setState(() {});
  }

  /// Drops the gesture without a rebuild (dispose).
  void _bandReset() {
    _bandScroll?.cancel();
    _bandScroll = null;
    _vertical.removeListener(_bandRecompute);
    _band = null;
  }

  /// Wheel scrolling under an active band moves rows through the rectangle.
  void _bandRecompute() {
    final band = _band;
    final geometry = _bandGeometry();
    if (band == null || !band.active || geometry == null) return;
    _bandApply(geometry);
    if (mounted) setState(() {});
  }

  /// Edge auto-scroll: the pointer parked in the top or bottom edge zone
  /// scrolls the list step by step; the scroll notification re-applies.
  void _bandAutoScroll() {
    final band = _band;
    final geometry = _bandGeometry();
    if (band == null || !band.active || geometry == null) return;
    if (!_vertical.hasClients) return;
    final position = _vertical.position;
    final double direction;
    if (band.current.dy <= geometry.region.top + _bandEdgeZone) {
      direction = -1;
    } else if (band.current.dy >= geometry.region.bottom - _bandEdgeZone) {
      direction = 1;
    } else {
      return;
    }
    final target = (position.pixels + direction * _bandScrollStep).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (target != position.pixels) position.jumpTo(target);
  }

  /// The rows crossing the rectangle join the selection by the band's mode.
  void _bandApply(({Rect region, RenderBox stack, RenderBox list}) geometry) {
    final band = _band;
    if (band == null) return;
    final scroll = _scrollY;
    final range = _rowsIn(
      band.rect.top - geometry.region.top + scroll,
      band.rect.bottom - geometry.region.top + scroll,
    );
    final rows = visible, count = rows.length + 1;
    String id(int slot) => rows[slot - 1].id;
    // The swept file slots, 1..n: the parent entry (slot 0) is never
    // selected, and an empty range (the band beside the rows) sweeps nothing.
    final first = range == null || range.$2 < 1
        ? count
        : (range.$1 < 1 ? 1 : range.$1);
    final last = range?.$2 ?? -1;
    final swept = <String>{for (var i = first; i <= last; i++) id(i)};
    if (band.spanning) {
      final anchorSlot = rows.indexWhere((f) => f.id == anchor) + 1;
      // Shift spans from the anchor row to the swept rows; without an anchor
      // (or nothing swept) it is a plain replace (or keeps the selection).
      if (anchorSlot <= 0 || range == null) {
        selected
          ..clear()
          ..addAll(range == null ? band.base : swept);
      } else {
        selected
          ..clear()
          ..addAll({
            for (
              var i = anchorSlot < first ? anchorSlot : first;
              i <= (anchorSlot > last ? anchorSlot : last);
              i++
            )
              id(i),
          });
      }
      return;
    }
    if (band.additive) {
      selected
        ..clear()
        ..addAll(band.base)
        ..addAll(swept);
      anchor ??= swept.firstOrNull;
      return;
    }
    selected
      ..clear()
      ..addAll(swept);
    anchor = swept.firstOrNull;
  }

  void _cancelSelection() => setState(() {
    _multiSelect = false;
    selected.clear();
    anchor = null;
  });

  void _selectionDone() {
    _multiSelect = false;
    anchor = null;
  }

  /// Drops ids that vanished from the listing (a refresh after a
  /// rename/delete) so actions never target stale entries.
  void _refreshSelection() {
    if (!mounted) return;
    final live = {for (final f in visible) f.id};
    if (selected.any((id) => !live.contains(id))) {
      setState(() => selected.removeWhere((id) => !live.contains(id)));
    }
  }

  /// Actions that need no selection (the blank-space menu's).
  static const _folderActions = {'new-file', 'new-folder', 'refresh', 'paste'};

  /// Runs a selection action (the touch bar's buttons): a failure reaches
  /// the user and the log, the selection closes afterwards (rename keeps
  /// its row).
  void _action(String action) => _runAction(action, cancelSelection: true);

  /// Runs one action against the selection read now; an action that needs
  /// entries has none to run on without them. A failure (a file held by
  /// another program, a permission problem, a partially failed delete) must
  /// reach the user and the run log — it used to escape this closure as an
  /// unhandled async error from the menu: nothing shown, nothing recorded.
  void _runAction(String action, {required bool cancelSelection}) {
    final entries = _selectedEntries, row = _singleSelected;
    if (selected.isEmpty && !_folderActions.contains(action)) return;
    unawaited(() async {
      try {
        await dispatch(action, entries, row);
      } catch (error, stack) {
        AppRunLog.instance.event(
          AppLogEvent.operationFailed,
          error: error,
          stack: stack,
          fields: {'kind': 'local', 'reason': action},
        );
        if (mounted) {
          notice(
            context,
            '操作未完成：${LocalFilesController.describe(error)}',
            level: AppNoticeLevel.error,
          );
        }
      } finally {
        if (cancelSelection && action != 'rename' && mounted) {
          _cancelSelection();
        }
      }
    }());
  }

  // --- actions -------------------------------------------------------------

  Future<void> dispatch(
    String action,
    List<LocalEntry> entries,
    DemoFile? row,
  ) async {
    final single = entries.length == 1 ? entries.first : null;
    switch (action) {
      case 'open':
        if (single != null) {
          await store.openEntry(single);
          _refreshSelection();
        }
      case 'reveal':
        if (single != null) await store.revealEntry(single);
      case 'send':
        await _sendToSftp(entries);
      case 'send-to':
        await _sendToSftpChooser(entries);
      case 'rename':
        if (single != null) await _rename(single);
      case 'delete':
        await _delete(entries);
      case 'copy':
      case 'cut':
        _copyOrCut(entries, cut: action == 'cut');
      case 'paste':
        await _paste();
      case 'new-file':
        await _newFile();
      case 'new-folder':
        await _newFolder();
      case 'refresh':
        await store.refresh();
        _refreshSelection();
      case 'properties':
        if (single != null) await _properties(single);
      case 'name':
        await Clipboard.setData(
          ClipboardData(text: entries.map((e) => e.name).join('\n')),
        );
      case 'path':
        await Clipboard.setData(
          ClipboardData(
            text: entries.map((e) => e.path ?? e.uri ?? e.name).join('\n'),
          ),
        );
      case 'save-as':
        for (final entry in entries.where((e) => !e.directory)) {
          final saved = await store.backend.saveAs(entry);
          if (saved && mounted) notice(context, '已保存 ${entry.name}');
        }
      default:
        if (action.startsWith('open-as:')) {
          final mimes = row == null
              ? const <String>[]
              : openAsMimes(action.substring('open-as:'.length), row);
          for (final entry in entries.where((e) => !e.directory)) {
            await store.openEntry(entry, mimes: mimes);
          }
          _refreshSelection();
        }
    }
  }

  /// "发送到 SFTP" / "上传到当前 SFTP 目录": the focused, connected
  /// session's current directory receives the selection through the
  /// transfer queue (see [uploadLocalEntries], shared with the icon rail's
  /// drop target and the SFTP panel's 粘贴 of a local copy). Documents only
  /// reachable by URI are copied to the cache first; the copy goes once the
  /// task finished.
  Future<void> _sendToSftp(List<LocalEntry> entries) async {
    if (entries.isEmpty || _busy) return;
    setState(() => _busy = true);
    try {
      await uploadLocalEntries(context, m, store, entries, touch: _touch);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// "发送到 SFTP…" (desktop): pick the remote directory on the focused,
  /// connected session — a folder walker the same-host move uses — and
  /// upload there. The picker opens at the directory chosen last on that
  /// host (device-local memory, see `LocalSendTargetMemory`).
  Future<void> _sendToSftpChooser(List<LocalEntry> entries) async {
    if (entries.isEmpty || _busy || _touch) return;
    final target = m.focus;
    if (target == null || !sftpSessionReady(target)) {
      notice(
        context,
        '没有已连接且已打开 SFTP 的会话；不会自动连接',
        level: AppNoticeLevel.warning,
      );
      return;
    }
    final liveModel = m;
    final live =
        liveModel is LiveWorkbenchModel && target is LiveTerminalSession;
    final generation = target.connectionGeneration;
    final remembered = await store.rememberedSendTarget(target.host.id);
    if (!mounted) return;
    final chosen = await showRemoteMoveTarget(
      context,
      hostLabel: target.host.name,
      count: entries.length,
      initialPath: remembered,
      title: '发送 ${entries.length} 项到…',
      note: '上传到 ${target.host.name} 的所选目录；同名目标不覆盖。',
      confirmLabel: '上传到此目录',
      listFolders: live
          ? (path) => liveModel.peekDirectory(target, path)
          : (path) async => target.directories.putIfAbsent(
              path,
              () => [
                for (final name in ['documents', 'tmp', 'backup'])
                  DemoFile('$path/$name', name, folder: true, kind: '文件夹'),
              ],
            ),
    );
    if (chosen == null || !mounted) return;
    if (!identical(m.focus, target) ||
        generation != target.connectionGeneration) {
      notice(context, '目标会话已改变，未上传', level: AppNoticeLevel.warning);
      return;
    }
    store.rememberSendTarget(target.host.id, chosen);
    setState(() => _busy = true);
    try {
      await uploadLocalEntries(
        context,
        m,
        store,
        entries,
        session: target,
        remoteDirectory: chosen,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _rename(LocalEntry entry) async {
    final name = await _askName(
      title: entry.directory ? '重命名文件夹' : '重命名文件',
      initial: entry.name,
      key: const ValueKey('local-rename-field'),
    );
    if (name == null || name == entry.name || !mounted) return;
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains('/') ||
        name.contains('\\u0000') ||
        store.entries.any((e) => e.name == name)) {
      notice(context, '名称无效或已存在', level: AppNoticeLevel.warning);
      return;
    }
    await store.rename(entry, name);
    _refreshSelection();
  }

  Future<void> _delete(List<LocalEntry> entries) async {
    if (entries.isEmpty) return;
    final recursive = entries.any((e) => e.directory);
    if (!await confirm(
          context,
          recursive || entries.length > 1
              ? '删除 ${entries.length} 个项目？'
              : '删除“${entries.first.name}”？',
          '本地目录：${store.directory?.displayPath ?? '—'}\n'
          '${entries.map((e) => e.name).join('、')}\n'
          '${recursive ? '包含文件夹及内部内容。' : ''}此操作不可撤销，不会移入回收站。',
          accept: '删除',
          danger: true,
          autofocusAccept: true,
        ) ||
        !mounted) {
      return;
    }
    final count = entries.length;
    await store.delete(entries);
    if (!mounted) return;
    _refreshSelection();
    // The outcome is visible: a partial failure already threw (and is
    // reported by the dispatch), so reaching here means every entry went.
    if (_touch) {
      showTouchNotice(context, '已删除 $count 项');
    } else {
      notice(
        context,
        '已删除 $count 项',
        level: AppNoticeLevel.success,
        popup: true,
      );
    }
  }

  /// 复制 / 剪切: the selection goes to the panel's clipboard. On the touch
  /// shell the selection closes at once and the toolbar's 粘贴 lights up;
  /// a desktop keeps its rows selected (the context menu is its way to the
  /// actions) and says so in the quiet notice.
  void _copyOrCut(List<LocalEntry> entries, {required bool cut}) {
    if (entries.isEmpty) return;
    store.copyEntries(entries, cut: cut);
    if (touchShell) _cancelSelection();
    final text = '${cut ? '已剪切' : '已复制'} ${entries.length} 项，可粘贴';
    if (touchShell) {
      showTouchNotice(context, text);
    } else {
      notice(context, text, level: AppNoticeLevel.success);
    }
  }

  /// 粘贴 into the directory shown: a cut moves, a copy copies; names the
  /// directory already has are skipped, never overwritten. With what the
  /// SFTP list copied last (no local entries on the clipboard), the remote
  /// files download here instead — the panel's 粘贴 of a remote copy.
  Future<void> _paste() async {
    if (_busy) return;
    if (!store.hasClipboard && store.hasRemoteClipboard) {
      await _pasteRemoteDownload();
      return;
    }
    if (!store.hasClipboard) return;
    final cutting = store.clipboardIsCut;
    setState(() => _busy = true);
    try {
      final result = await store.paste();
      if (mounted) _reportPaste(result, cutting: cutting);
    } on LocalPasteFailure catch (error) {
      if (mounted) {
        _reportPaste(error.result, cutting: cutting, error: error.message);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 粘贴 of the SFTP list's copy (desktop): the remote files download
  /// into the directory shown through the queue — the panel's answer to the
  /// SFTP list's 复制 (a cut there downloads a copy too; the server keeps
  /// its files). The session behind the copy must still be the one the
  /// files were read from.
  Future<void> _pasteRemoteDownload() async {
    final clipboard = store.remoteClipboard;
    if (clipboard == null || _picker) return;
    TerminalSession? session;
    for (final candidate in m.sessions) {
      if (candidate.id == clipboard.sessionId) session = candidate;
    }
    if (session == null || !sftpSessionReady(session)) {
      notice(
        context,
        '没有已连接且已打开 SFTP 的会话；不会自动连接',
        level: AppNoticeLevel.warning,
      );
      return;
    }
    setState(() => _busy = true);
    try {
      await downloadToLocalPanel(
        context,
        m,
        session,
        clipboard.files,
        generation: clipboard.generation,
        touch: _touch,
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _reportPaste(
    LocalPasteResult result, {
    required bool cutting,
    String? error,
  }) {
    final parts = <String>[];
    if (result.pasted > 0) {
      parts.add('已${cutting ? '移动' : '粘贴'} ${result.pasted} 项');
    }
    if (result.skipped.isNotEmpty) {
      parts.add('${result.skipped.length} 项同名已跳过（${result.skipped.join('、')}）');
    }
    if (result.failed.isNotEmpty) {
      parts.add(
        '${result.failed.length} 项未${cutting ? '移动' : '粘贴'}（${result.failed.join('、')}）',
      );
    }
    final text = parts.isEmpty
        ? '没有可粘贴的项目'
        : '${parts.join('；')}${error == null ? '' : '：$error'}';
    if (result.failed.isNotEmpty) {
      notice(context, text, level: AppNoticeLevel.warning);
    } else if (touchShell) {
      showTouchNotice(context, text);
    } else {
      notice(context, text, level: AppNoticeLevel.success);
    }
  }

  /// The location menu: the app's storage, the phone's storage, the
  /// removable volumes and every authorized folder. "手机内部存储" and a
  /// U 盘 without the grant are the way to the authorization, not a listing.
  Future<void> _selectLocation(LocalRoot root) async {
    if (store.needsStorageAccess(root)) {
      await _requestStorageAccess();
      return;
    }
    await store.navigate(LocalDirectory(root, ''));
  }

  /// A directory from the 最近打开 list (desktop): opened where it was;
  /// a place whose root is gone (a U 盘 pulled out) is told, not silent.
  Future<void> _openRecent(RememberedLocalLocation recent) async {
    if (await store.openRecent(recent) || !mounted) return;
    notice(
      context,
      '「${recent.relative}」所在的位置已不可用',
      level: AppNoticeLevel.warning,
    );
  }

  /// "手机内部存储" without access: Android 11+ explains the "所有文件访问权限"
  /// and 去设置 opens this app's own switch page; Android 10 and below have
  /// no such setting, so the button opens the directory picker instead.
  Future<void> _requestStorageAccess() async {
    final supported = store.access.supported;
    final go = await showAppDialog<bool>(
      context: context,
      builder: (_) => _StorageAccessDialog(supported: supported),
    );
    if (go != true || !mounted) return;
    if (supported) {
      await store.requestAllFilesAccess();
    } else {
      await store.addRoot();
    }
  }

  Future<void> _newFile() async {
    final name = await _askName(
      title: '新建文件',
      key: const ValueKey('local-new-file-field'),
    );
    if (name == null || name.isEmpty || !mounted) return;
    if (_invalidName(name) || store.entries.any((e) => e.name == name)) {
      notice(context, '名称无效或已存在', level: AppNoticeLevel.warning);
      return;
    }
    await store.createFile(name);
  }

  static bool _invalidName(String name) =>
      name == '.' ||
      name == '..' ||
      name.contains('/') ||
      name.contains('\\u0000');

  Future<String?> _askName({
    required String title,
    String initial = '',
    required Key key,
  }) => showAppDialog<String>(
    context: context,
    builder: (_) => _NameDialog(title: title, initial: initial, fieldKey: key),
  );

  // --- menu ----------------------------------------------------------------

  /// The single selected row, read when the menu is built; the items only
  /// depend on the selection, so an action can decide on the entry at
  /// dispatch time.
  DemoFile? get _singleSelected {
    if (selected.length != 1) return null;
    for (final file in visible) {
      if (selected.contains(file.id)) return file;
    }
    return null;
  }

  /// The file menu. The touch shell's list is as it was (打开, 打开为,
  /// 发送到 SFTP, 重命名, 删除, the two copy-to-clipboard entries and the
  /// system 保存到…). The desktop menu follows the SFTP list's: 打开, 打开
  /// 所在位置, 复制 / 剪切 / 粘贴, 重命名, 删除, 新建文件 / 新建文件夹 /
  /// 刷新目录, 属性, then 发送到 SFTP and the two copy-to-clipboard entries.
  /// Enablement follows the selection read when the menu is built; each
  /// action decides on the entry at dispatch time.
  List<Widget> _menuChildren() {
    final row = _singleSelected;
    final single = row != null;
    final entries = _selectedEntries;
    final idle = store.loading || store.directory == null;
    final entry = single ? _entryOf(row) : null;
    // Local entries on the clipboard, or the SFTP list's copy (desktop):
    // both paste here.
    final canPaste =
        store.hasClipboard || (!_touch && store.hasRemoteClipboard);
    final style = panelMenuItemStyle(context);
    if (!_touch) {
      MenuItemButton item(
        String action,
        String label, {
        bool enabled = true,
        Key? key,
      }) => MenuItemButton(
        key: key ?? ValueKey('local-menu-$action'),
        style: style,
        onPressed: enabled ? () => _dispatchMenu(action) : null,
        child: Text(label),
      );
      return [
        item('open', '打开', enabled: single),
        item(
          'reveal',
          '打开所在位置',
          enabled: entry != null && (entry.path ?? entry.uri) != null,
        ),
        const Divider(height: 8),
        item('copy', '复制', enabled: entries.isNotEmpty && !_busy),
        item('cut', '剪切', enabled: entries.isNotEmpty && !_busy),
        item('paste', '粘贴', enabled: canPaste && !_busy && !idle),
        const Divider(height: 8),
        item('rename', '重命名', enabled: single && !_busy),
        item('delete', '删除', enabled: entries.isNotEmpty && !_busy),
        const Divider(height: 8),
        item('new-file', '新建文件', enabled: !idle),
        item('new-folder', '新建文件夹', enabled: !idle),
        item('refresh', '刷新目录', enabled: !store.loading),
        const Divider(height: 8),
        item('properties', '属性', enabled: single),
        item('send', '发送到 SFTP', enabled: entries.isNotEmpty),
        item(
          'send-to',
          '发送到 SFTP…',
          enabled: entries.isNotEmpty && !_busy,
          key: const ValueKey('local-menu-send-to'),
        ),
        item('name', '复制文件/文件夹名', enabled: entries.isNotEmpty),
        item('path', '复制路径', enabled: entries.isNotEmpty),
      ];
    }
    return [
      MenuItemButton(
        style: panelMenuItemStyle(context),
        key: const ValueKey('local-menu-open'),
        onPressed: single ? () => _dispatchMenu('open') : null,
        child: const Text('打开'),
      ),
      SubmenuButton(
        style: panelMenuItemStyle(context),
        key: const ValueKey('local-menu-open-as'),
        menuChildren: [
          for (final (value, label) in const [
            ('text', '文本文件'),
            ('media', '音视频文件'),
            ('package', '安装包'),
            ('other', '其他'),
          ])
            MenuItemButton(
              key: ValueKey('local-open-as-$value'),
              style: panelMenuItemStyle(context),
              onPressed: row != null && !row.folder
                  ? () => _dispatchMenu('open-as:$value')
                  : null,
              child: Text(label),
            ),
        ],
        child: const Text('打开为'),
      ),
      MenuItemButton(
        style: panelMenuItemStyle(context),
        onPressed: entries.isEmpty ? null : () => _dispatchMenu('send'),
        child: const Text('发送到 SFTP'),
      ),
      MenuItemButton(
        style: panelMenuItemStyle(context),
        onPressed: single ? () => _dispatchMenu('rename') : null,
        child: const Text('重命名'),
      ),
      MenuItemButton(
        style: panelMenuItemStyle(context),
        onPressed: entries.isEmpty || _busy
            ? null
            : () => _dispatchMenu('delete'),
        child: const Text('删除'),
      ),
      MenuItemButton(
        style: panelMenuItemStyle(context),
        onPressed: entries.isEmpty ? null : () => _dispatchMenu('name'),
        child: const Text('复制文件/文件夹名'),
      ),
      MenuItemButton(
        style: panelMenuItemStyle(context),
        onPressed: entries.isEmpty ? null : () => _dispatchMenu('path'),
        child: const Text('复制路径'),
      ),
      if (androidSafSupported)
        MenuItemButton(
          style: panelMenuItemStyle(context),
          key: const ValueKey('local-menu-save-as'),
          onPressed: entries.any((e) => !e.directory)
              ? () => _dispatchMenu('save-as')
              : null,
          child: const Text('保存到…（系统选择位置）'),
        ),
    ];
  }

  /// Right click on a row: the row joins a selection it is part of, or
  /// replaces it; then the menu opens there.
  void _openMenu(Offset position, DemoFile file) {
    if (!selected.contains(file.id)) {
      selected
        ..clear()
        ..add(file.id);
      anchor = file.id;
      setState(() {});
    }
    final box = _fileMenuAnchor.currentContext?.findRenderObject();
    if (box is RenderBox && mounted) {
      _fileMenu.open(position: box.globalToLocal(position));
    }
  }

  /// One file-menu entry: the menu closes and the action runs against the
  /// selection read now. The touch shell leaves multi-select afterwards
  /// (rename keeps its row); a desktop keeps its selection, as the SFTP
  /// list's menu does.
  void _dispatchMenu(String action) {
    _fileMenu.close();
    _runAction(action, cancelSelection: _touch);
  }

  // --- widgets -------------------------------------------------------------

  /// The one toolbar row. Nothing selected: 新建文件 / 新建文件夹 / 粘贴 (only
  /// with something on the clipboard) / 更多 (view options). A selection
  /// switches the same row, at the same height, to 已选 N 项 + 复制 / 剪切 /
  /// 粘贴 / 重命名 / 删除 / 更多 (the file menu) / 取消 — the list below
  /// never moves down for a separate selection bar.
  Widget _toolbar(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final files = visible.where((f) => selected.contains(f.id)).toList();
    final single = files.length == 1 ? files.first : null;
    final selecting = !_picker && _multiSelect && selected.isNotEmpty;
    final idle = store.loading || store.directory == null;
    return Container(
      key: selecting
          ? const ValueKey('local-selection-bar')
          : const ValueKey('local-toolbar'),
      height: TouchToolbarRow.height,
      padding: const EdgeInsets.symmetric(horizontal: 5),
      color: selecting ? scheme.primary.withValues(alpha: .10) : null,
      child: TouchToolbarRow(
        slots: selecting ? 6 : 4,
        // The selection bar's 取消 is pinned at the right end (it never
        // scrolls away).
        pinned: selecting
            ? Tool(
                Icons.close,
                '取消选择',
                _cancelSelection,
                key: const ValueKey('local-action-cancel'),
                size: 16,
              )
            : null,
        children: [
          if (selecting) ...[
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: Text(
                '已选 ${files.length}',
                key: const ValueKey('local-selection-count'),
                style: TextStyle(fontSize: 10, color: scheme.primary),
              ),
            ),
            Tool(
              Icons.content_copy_outlined,
              '复制',
              files.isEmpty || _busy
                  ? null
                  : () => _copyOrCut(_selectedEntries, cut: false),
              key: const ValueKey('local-action-copy'),
              size: 17,
            ),
            Tool(
              Icons.content_cut,
              '剪切',
              files.isEmpty || _busy
                  ? null
                  : () => _copyOrCut(_selectedEntries, cut: true),
              key: const ValueKey('local-action-cut'),
              size: 17,
            ),
            if (store.hasClipboard)
              Tool(
                Icons.content_paste,
                '粘贴',
                _busy ? null : _paste,
                key: const ValueKey('local-action-paste'),
                size: 17,
              ),
            Tool(
              Icons.drive_file_rename_outline,
              '重命名',
              single == null || _busy
                  ? null
                  : () {
                      _selectionDone();
                      final entry = _entryOf(single);
                      if (entry != null) run(_rename(entry));
                    },
              key: const ValueKey('local-action-rename'),
              size: 17,
            ),
            Tool(
              Icons.delete_outline,
              '删除',
              files.isEmpty || _busy ? null : () => _action('delete'),
              key: const ValueKey('local-action-delete'),
              size: 17,
            ),
            Builder(
              builder: (context) => Tool(
                Icons.more_horiz,
                '更多',
                files.isEmpty ? null : () => _openMenuFrom(context, files),
                key: const ValueKey('local-action-more'),
                size: 17,
              ),
            ),
          ] else ...[
            if (!_picker) ...[
              Tool(
                Icons.note_add_outlined,
                '新建文件',
                idle ? null : () => run(_newFile()),
                key: const ValueKey('local-new-file'),
              ),
            ],
            Tool(
              Icons.create_new_folder_outlined,
              '新建文件夹',
              idle ? null : () => run(_newFolder()),
              key: const ValueKey('local-new-folder'),
            ),
            if (!_picker && (store.hasClipboard || store.hasRemoteClipboard))
              Tool(
                Icons.content_paste,
                '粘贴',
                idle || _busy ? null : _paste,
                key: const ValueKey('local-action-paste'),
              ),
            const Spacer(),
            _viewOptions(),
          ],
        ],
      ),
    );
  }

  /// 更多 of the unselected row: the view options, plus the entries that
  /// need no selection — the folder authorization (Android 10 and below's
  /// way in) and the filter.
  Widget _viewOptions() => PopupMenuButton<String>(
    key: const ValueKey('local-view-options'),
    tooltip: '文件视图选项',
    icon: const Icon(Icons.more_horiz, size: 17),
    onSelected: (s) {
      final directory = store.directory;
      if (s == 'release' && directory != null) {
        run(_releaseRoot(directory.root));
        return;
      }
      if (s == 'column-widths') {
        unawaited(_touchColumnSettings());
        return;
      }
      if (s == 'all-files-access') {
        run(store.requestAllFilesAccess());
        return;
      }
      if (s == 'add-root') {
        run(store.addRoot());
        return;
      }
      setState(() {
        if (s == 'hidden') hidden = !hidden;
        if (s == 'compact') compact = !compact;
        if (s == 'folders-first') foldersFirst = !foldersFirst;
        if (s == 'filter') filtering = !filtering;
      });
    },
    itemBuilder: (_) => [
      // Touch shell: the car-friendly fallback for the column widths.
      if (_touch)
        const DeskMenuItem(
          value: 'column-widths',
          key: ValueKey('local-menu-column-widths'),
          child: Text('列设置…'),
        ),
      if (androidSafSupported)
        DeskMenuItem(
          value: 'add-root',
          key: const ValueKey('local-add-root'),
          child: const Text('添加授权目录…'),
        ),
      // Android 11+ without the grant: the way back to the settings page,
      // which the panel re-checks on resume.
      if (androidSafSupported &&
          store.access.supported &&
          !store.access.granted)
        DeskMenuItem(
          value: 'all-files-access',
          key: const ValueKey('local-all-files-access'),
          child: const Text('开启"所有文件访问权限"…'),
        ),
      if (androidSafSupported &&
          store.directory != null &&
          store.directory!.root.kind == LocalRootKind.tree)
        DeskMenuItem(
          value: 'release',
          key: const ValueKey('local-release-root'),
          child: Text('取消授权"${store.directory!.root.name}"'),
        ),
      DeskCheckedMenuItem(
        value: 'filter',
        key: const ValueKey('local-filter'),
        checked: filtering,
        child: const Text('筛选当前目录'),
      ),
      // Every toggle binds its own state: the menu is rebuilt on each open
      // from the current flags, so the check marks follow the clicks.
      DeskCheckedMenuItem(
        value: 'folders-first',
        key: const ValueKey('local-menu-folders-first'),
        checked: foldersFirst,
        child: const Text('目录优先'),
      ),
      DeskCheckedMenuItem(
        value: 'hidden',
        key: const ValueKey('local-menu-hidden'),
        checked: hidden,
        child: const Text('显示隐藏文件'),
      ),
      DeskCheckedMenuItem(
        value: 'compact',
        key: const ValueKey('local-menu-compact'),
        checked: compact,
        child: const Text('紧凑列表'),
      ),
    ],
  );

  /// The location menu, visibly a dropdown: the current name on a tinted
  /// pill with a caret. It always offers 应用内部存储 and 手机内部存储
  /// (Android), then the removable volumes (USB / OTG drives, SD cards) the
  /// device has mounted, then every authorized folder. On a desktop: the
  /// well-known folders (主目录, 下载, 桌面, 文档), the drive letters (a U
  /// 盘 among them), the app's data directory — then the directories opened
  /// lately, newest first.
  Widget _locationsMenu(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final directory = store.directory;
    final recent = _touch
        ? const <RememberedLocalLocation>[]
        : store.recentLocations;
    return PopupMenuButton<Object>(
      key: const ValueKey('local-roots'),
      tooltip: '存储位置',
      // The pill below is its own chrome; the button adds no padding.
      padding: EdgeInsets.zero,
      onSelected: (value) => run(
        value is RememberedLocalLocation
            ? _openRecent(value)
            : _selectLocation(value as LocalRoot),
      ),
      itemBuilder: (_) => [
        for (final root in store.locations)
          DeskMenuItem(
            value: root,
            key: ValueKey('local-location-${root.id}'),
            enabled: root.id != directory?.root.id,
            child: Row(
              children: [
                Icon(localRootIcon(root), size: 15),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    root.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (store.needsStorageAccess(root))
                  Text(
                    '未授权',
                    key: ValueKey('local-location-unauthorized-${root.id}'),
                    style: TextStyle(
                      fontSize: 10,
                      color: Theme.of(context).hintColor,
                    ),
                  ),
                if (root.id == directory?.root.id)
                  const Icon(Icons.check, size: 15),
              ],
            ),
          ),
        if (recent.isNotEmpty) ...[
          const DeskMenuDivider(),
          for (final entry in recent)
            DeskMenuItem(
              value: entry,
              key: ValueKey('local-recent-${entry.rootId}/${entry.relative}'),
              enabled:
                  directory?.root.id != entry.rootId ||
                  directory?.relative != entry.relative,
              child: Row(
                children: [
                  const Icon(Icons.history, size: 15),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      entry.relative,
                      key: ValueKey(
                        'local-recent-name-${entry.rootId}/${entry.relative}',
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    entry.name,
                    style: TextStyle(
                      fontSize: 10,
                      color: Theme.of(context).hintColor,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ],
      child: Container(
        key: const ValueKey('local-roots-trigger'),
        padding: const EdgeInsets.fromLTRB(6, 2, 3, 2),
        decoration: BoxDecoration(
          color: scheme.onSurfaceVariant.withValues(alpha: .10),
          borderRadius: BorderRadius.circular(5),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 112),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  directory?.root.name ?? '',
                  key: const ValueKey('local-current-root'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: 1),
              Icon(
                Icons.arrow_drop_down,
                key: const ValueKey('local-roots-caret'),
                size: 14,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _openMenuFrom(BuildContext context, List<DemoFile> files) {
    final box = context.findRenderObject();
    if (box is RenderBox && mounted) {
      _openMenu(box.localToGlobal(Offset.zero), files.first);
    }
  }

  Widget _nameCell(BuildContext context, DemoFile f, double width) => SizedBox(
    width: width,
    child: Row(
      children: [
        const SizedBox(width: 10),
        fileKindIconWidget(context, f),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            f.name,
            style: TextStyle(fontSize: _nameSize),
            overflow: TextOverflow.ellipsis,
          ),
        ),
        const SizedBox(width: 7),
      ],
    ),
  );

  /// What follows the pointer while local rows are dragged (desktop): a
  /// small chip naming the count and where a drop on the rail takes them.
  Widget _dragFeedback(BuildContext context, int count) => Material(
    key: const ValueKey('local-drag-feedback'),
    color: Theme.of(context).colorScheme.primaryContainer,
    borderRadius: BorderRadius.circular(5),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      child: Text(
        '$count 项 → SFTP',
        style: TextStyle(
          fontSize: 11,
          color: Theme.of(context).colorScheme.onPrimaryContainer,
        ),
      ),
    ),
  );

  Widget _metaCell(BuildContext context, DemoFile f, String id, double width) {
    final text = switch (id) {
      'modified' => f.modified,
      'size' => f.folder ? '—' : f.size,
      'kind' => f.kind,
      _ => '',
    };
    return SizedBox(
      width: width,
      child: Padding(
        padding: const EdgeInsets.only(left: 10),
        child: Text(
          text,
          style: TextStyle(
            fontSize: _metaSize,
            color: Theme.of(context).hintColor,
          ),
          overflow: TextOverflow.ellipsis,
        ),
      ),
    );
  }

  Widget _headerCell(BuildContext context, String id) {
    if (_touch) return _touchHeaderCell(context, id);
    final index = fileColumnIds.indexOf(id);
    return InkWell(
      key: ValueKey('local-column-$id'),
      onTap: () => _sort(index),
      child: Padding(
        padding: const EdgeInsets.only(left: 10),
        child: Text(
          '${fileColumnLabels[id] ?? id}${sortColumn == index ? (ascending ? '  ↑' : '  ↓') : ''}',
          style: TextStyle(
            fontSize: _metaSize,
            color: Theme.of(context).hintColor,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: Listenable.merge([m, store]),
    builder: (context, _) => _build(context),
  );

  Widget _build(BuildContext context) {
    // Selection, sort and filter settings define the visible list; the
    // listing itself changes only through the controller's notification.
    final visibleKey = (
      store.directory?.displayPath,
      store.entries.length,
      store.entries.isEmpty ? null : store.entries.last.name,
      hidden,
      foldersFirst,
      sortColumn,
      ascending,
      _filter.text,
    );
    if (_visibleKey != visibleKey) _visible = null;
    _visibleKey = visibleKey;
    m.sftpContentBound =
        _localColumnIds.fold<double>(0, (sum, i) => sum + (widths[i] ?? 90)) +
        24;
    final directory = store.directory;
    final parts =
        directory?.relative.split('/').where((s) => s.isNotEmpty).toList() ??
        const <String>[];
    Widget panel = Listener(
      // Touch shell: a press outside the header leaves the adjust mode.
      onPointerDown: _touch ? _touchOutsideHeader : null,
      child: LayoutBuilder(
        builder: (context, box) {
          // Touch shell: a short panel (landscape at a large interface
          // scale) drops its title row — the rail beside it has the
          // queue and the way to collapse — so the list keeps a usable
          // height instead of a few pixels under the path and tool rows.
          final bounded = _touch && box.hasBoundedHeight;
          final showHeader =
              !bounded || box.maxHeight >= touchPanelCompactHeight;
          // Desktop: the location menu with a single location (the app's
          // data directory) is a dropdown with nothing to pick; the
          // breadcrumb's root segment names it and goes there.
          final locations = store.locations;
          final showLocations = locations.length > 1;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Compact tools like the SFTP header: the row must fit a 360dp phone.
              if (showHeader)
                Theme(
                  data: Theme.of(context).copyWith(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: SizedBox(
                    height: 33,
                    child: LayoutBuilder(
                      builder: (context, box) => Row(
                        children: [
                          const SizedBox(width: 10),
                          // The phone's storage on the touch shell, the
                          // computer's own disk on a desktop.
                          Icon(
                            _touch
                                ? Icons.phone_android_outlined
                                : Icons.computer_outlined,
                            key: const ValueKey('local-header-icon'),
                            size: 16,
                          ),
                          const SizedBox(width: 7),
                          // The title goes once the tools and the location pill
                          // need the room (an interface scale above 1.0× on a
                          // phone); the pill itself shrinks and ellipsizes.
                          if (box.maxWidth >= 300 || !showLocations) ...[
                            Text(
                              _picker ? '保存位置' : '本地文件',
                              key: const ValueKey('local-header-title'),
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(width: 7),
                          ],
                          // Locations: the app's storage, the phone's storage (the
                          // way to its authorization where not granted) and every
                          // authorized folder — visibly a dropdown, at the left of
                          // the room the tools leave; it shrinks and ellipsizes
                          // before anything overflows.
                          Expanded(
                            child: showLocations
                                ? Align(
                                    alignment: Alignment.centerLeft,
                                    child: _locationsMenu(context),
                                  )
                                : const SizedBox.shrink(),
                          ),
                          const SizedBox(width: 6),
                          Tool(
                            Icons.arrow_upward,
                            '上级目录',
                            directory == null ||
                                    directory.relative.isEmpty ||
                                    store.loading
                                ? null
                                : () => run(store.up()),
                            key: const ValueKey('local-up'),
                            size: 16,
                          ),
                          Tool(
                            Icons.refresh,
                            '刷新目录',
                            store.loading ? null : () => run(store.refresh()),
                            key: const ValueKey('local-refresh'),
                            size: 16,
                          ),
                          if (touchShell && !_picker)
                            Tool(
                              Icons.swap_vert,
                              '传输队列',
                              m.queueToggle,
                              key: const ValueKey('local-queue'),
                              size: 17,
                            ),
                          if (!_picker)
                            Tool(
                              Icons.chevron_left,
                              '收起本地文件',
                              m.toggleSidebar,
                              key: const ValueKey('collapse-local-files'),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              if (store.loading) const LinearProgressIndicator(minHeight: 2),
              if (store.error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          store.error!,
                          key: const ValueKey('local-files-error'),
                          style: const TextStyle(
                            fontSize: 11,
                            color: Desk.warning,
                          ),
                        ),
                      ),
                      TextButton(
                        key: const ValueKey('local-files-retry'),
                        onPressed: store.loading
                            ? null
                            : () => run(store.refresh()),
                        child: const Text('重试', style: TextStyle(fontSize: 11)),
                      ),
                    ],
                  ),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5),
                child: Row(
                  children: [
                    Expanded(
                      child: SizedBox(
                        height: 36,
                        child: SingleChildScrollView(
                          key: ValueKey(
                            'local-breadcrumbs-${directory?.displayPath}',
                          ),
                          reverse: true,
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              InkWell(
                                key: const ValueKey('local-breadcrumb-root'),
                                onTap: directory == null || store.loading
                                    ? null
                                    : () => run(
                                        store.navigate(
                                          LocalDirectory(directory.root, ''),
                                        ),
                                      ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 7,
                                    vertical: 8,
                                  ),
                                  child: Text(
                                    directory == null
                                        ? ''
                                        : '/${directory.root.name}',
                                    key: const ValueKey(
                                      'local-breadcrumb-root-name',
                                    ),
                                  ),
                                ),
                              ),
                              for (var i = 0; i < parts.length; i++) ...[
                                const Icon(Icons.chevron_right, size: 13),
                                InkWell(
                                  onTap: store.loading
                                      ? null
                                      : () => run(
                                          store.navigate(
                                            LocalDirectory(
                                              directory!.root,
                                              parts.take(i + 1).join('/'),
                                            ),
                                          ),
                                        ),
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 5,
                                      vertical: 8,
                                    ),
                                    child: Text(parts[i]),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              _toolbar(context),
              if (filtering)
                Padding(
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
                  child: SizedBox(
                    height: 30,
                    child: TextField(
                      key: const ValueKey('local-filter-field'),
                      controller: _filter,
                      onChanged: (_) => setState(() {}),
                      decoration: const InputDecoration(
                        hintText: '筛选当前目录',
                        prefixIcon: Icon(Icons.search, size: 15),
                      ),
                    ),
                  ),
                ),
              Expanded(
                // Desktop: the rubber band on the blank list space (see
                // _bandDown) and the blank-space menu. Raw pointer events
                // only, so every child gesture — rows, header, grips,
                // scrollbars, the menu — keeps its arena exactly as before.
                child: Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: _bandDown,
                  onPointerMove: _bandMove,
                  onPointerUp: _bandUp,
                  onPointerCancel: _bandUp,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onSecondaryTapUp: _touch || _picker
                        ? null
                        : (event) =>
                              unawaited(_blankMenu(event.globalPosition)),
                    child: Stack(
                      key: _listStackKey,
                      children: [
                        // Touch shell: the reference line of a column resize runs
                        // through the whole list at the dragged boundary; the adjust
                        // mode has its explicit way out at the top right.
                        if (_touchGuideX case final guideX?)
                          TouchColumnGuide(x: guideX),
                        if (_touchColumns)
                          Positioned(
                            top: 6,
                            right: 18,
                            child: FilledButton.tonal(
                              key: const ValueKey('local-column-done'),
                              onPressed: () =>
                                  setState(() => _touchColumns = false),
                              child: const Text('完成'),
                            ),
                          ),
                        Positioned(
                          left: 0,
                          top: 0,
                          child: MenuAnchor(
                            key: _fileMenuAnchor,
                            controller: _fileMenu,
                            style: panelMenuStyle(context),
                            menuChildren: _menuChildren(),
                            consumeOutsideTap: true,
                            child: const SizedBox(width: 0, height: 0),
                          ),
                        ),
                        Positioned.fill(
                          child: FileViewportScrollbar(
                            axis: Axis.vertical,
                            viewportChrome: 27 + 15,
                            controller: _vertical,
                            thumbVisibility: true,
                            scrollbarOrientation: ScrollbarOrientation.right,
                            notificationPredicate: (n) =>
                                n.metrics.axis == Axis.vertical,
                            padding: const EdgeInsets.only(top: 28, bottom: 14),
                            child: FileViewportScrollbar(
                              axis: Axis.horizontal,
                              viewportChrome: 14,
                              controller: _horizontal,
                              thumbVisibility: true,
                              scrollbarOrientation: ScrollbarOrientation.bottom,
                              notificationPredicate: (n) =>
                                  n.metrics.axis == Axis.horizontal,
                              padding: const EdgeInsets.only(right: 14),
                              child: Padding(
                                padding: const EdgeInsets.only(
                                  right: 14,
                                  bottom: 14,
                                ),
                                child: ScrollConfiguration(
                                  behavior: ScrollConfiguration.of(context)
                                      .copyWith(scrollbars: false),
                                  child: SingleChildScrollView(
                                    controller: _horizontal,
                                    scrollDirection: Axis.horizontal,
                                    child: SizedBox(
                                      width: _localColumnIds.fold<double>(
                                        0,
                                        (sum, i) => sum + (widths[i] ?? 90),
                                      ),
                                      child: LayoutBuilder(
                                        builder: (context, box) => Column(
                                          children: [
                                            // A short list area (landscape at a large interface
                                            // scale, under the path and tool rows) has no room
                                            // has no room for the column header above
                                            // the list: the list keeps what there is,
                                            // header or not.
                                            if (!_touch ||
                                                box.maxHeight >=
                                                    touchListHeaderMinHeight)
                                              SizedBox(
                                                key: _headerKey,
                                                height: 27,
                                                child: DecoratedBox(
                                                  decoration: BoxDecoration(
                                                    color: _touchColumns
                                                        ? Theme.of(context)
                                                              .colorScheme
                                                              .primary
                                                              .withValues(
                                                                alpha: .06,
                                                              )
                                                        : null,
                                                  ),
                                                  // Touch shell: the adjust mode draws a
                                                  // handle on every column boundary over
                                                  // the row, above the dividers between
                                                  // the cells; no 7px grips there.
                                                  child: Stack(
                                                    children: [
                                                      Row(
                                                        children: [
                                                          for (final id
                                                              in _localColumnIds)
                                                            SizedBox(
                                                              width:
                                                                  widths[id] ??
                                                                  fileColumnDefaultWidths[id]!,
                                                              child: Row(
                                                                children: [
                                                                  Expanded(
                                                                    child:
                                                                        _headerCell(
                                                                          context,
                                                                          id,
                                                                        ),
                                                                  ),
                                                                  if (!_touch)
                                                                    ResizeGrip(
                                                                      key: ValueKey(
                                                                        'local-column-grip-$id',
                                                                      ),
                                                                      horizontal:
                                                                          true,
                                                                      onEnd: () =>
                                                                          _rememberWidths(),
                                                                      onDelta: (d) => setState(
                                                                        () => widths[id] = clampFileColumnWidth(
                                                                          (widths[id] ?? 90) +
                                                                              d,
                                                                        ),
                                                                      ),
                                                                    ),
                                                                ],
                                                              ),
                                                            ),
                                                        ],
                                                      ),
                                                      if (_touch)
                                                        ..._touchDividers(),
                                                      if (_touchColumns)
                                                        ..._touchHandles(),
                                                    ],
                                                  ),
                                                ),
                                              ),
                                            if (!_touch ||
                                                box.maxHeight >=
                                                    touchListHeaderMinHeight)
                                              Divider(
                                                height: 1,
                                                color: Theme.of(context)
                                                    .dividerColor,
                                              ),
                                            Expanded(
                                              child: ScrollConfiguration(
                                                behavior:
                                                    ScrollConfiguration.of(
                                                      context,
                                                    ).copyWith(
                                                      scrollbars: false,
                                                    ),
                                                child: ListView.builder(
                                                  key: _listKey,
                                                  controller: _vertical,
                                                  padding: EdgeInsets.zero,
                                                  itemCount: visible.length + 1,
                                                  itemBuilder: (c, index) {
                                                    if (index == 0) {
                                                      return InkWell(
                                                        key: const ValueKey(
                                                          'local-parent-directory',
                                                        ),
                                                        onTap:
                                                            directory == null ||
                                                                directory
                                                                    .relative
                                                                    .isEmpty ||
                                                                store.loading
                                                            ? null
                                                            : () => run(
                                                                store.up(),
                                                              ),
                                                        child: SizedBox(
                                                          height: _rowHeight,
                                                          child: const Row(
                                                            children: [
                                                              SizedBox(
                                                                width: 10,
                                                              ),
                                                              Icon(
                                                                Icons
                                                                    .drive_folder_upload_outlined,
                                                                size: 16,
                                                              ),
                                                              SizedBox(
                                                                width: 8,
                                                              ),
                                                              Text('..'),
                                                            ],
                                                          ),
                                                        ),
                                                      );
                                                    }
                                                    final f =
                                                        visible[index - 1];
                                                    final content = Container(
                                                      key: ValueKey(
                                                        'local-file-${f.name}',
                                                      ),
                                                      height: _rowHeight,
                                                      color:
                                                          selected.contains(
                                                            f.id,
                                                          )
                                                          ? Theme.of(c)
                                                                .colorScheme
                                                                .primary
                                                                .withValues(
                                                                  alpha: .12,
                                                                )
                                                          : null,
                                                      child: Row(
                                                        children: [
                                                          for (final id
                                                              in _localColumnIds)
                                                            if (id == 'name')
                                                              _nameCell(
                                                                c,
                                                                f,
                                                                widths[id] ??
                                                                    fileColumnDefaultWidths[id]!,
                                                              )
                                                            else
                                                              _metaCell(
                                                                c,
                                                                f,
                                                                id,
                                                                widths[id] ??
                                                                    fileColumnDefaultWidths[id]!,
                                                              ),
                                                        ],
                                                      ),
                                                    );
                                                    // Touch shell (and the picker, wherever it runs):
                                                    // a tap opens, a long press multi-selects, as
                                                    // before. The desktop takes the SFTP list's row: a
                                                    // press selects (Ctrl toggles, Shift spans), a
                                                    // double click opens with the system default
                                                    // program, a right click opens the menu.
                                                    // Desktop: the row is also
                                                    // a drag source for the
                                                    // icon rail's SFTP entry (a
                                                    // drop uploads into the
                                                    // current remote directory):
                                                    // a plain drag inside the
                                                    // window, the primary
                                                    // button only. The OLE
                                                    // hand-off to Explorer is
                                                    // the SFTP list's, not here.
                                                    Widget row =
                                                        _touch || _picker
                                                        ? GestureDetector(
                                                            behavior:
                                                                HitTestBehavior
                                                                    .opaque,
                                                            onTap: () =>
                                                                _tap(f),
                                                            onLongPress: _picker
                                                                ? null
                                                                : () =>
                                                                      _longPress(
                                                                        f,
                                                                      ),
                                                            onSecondaryTapUp:
                                                                _picker
                                                                ? null
                                                                : (
                                                                    d,
                                                                  ) => _openMenu(
                                                                    d.globalPosition,
                                                                    f,
                                                                  ),
                                                            child: content,
                                                          )
                                                        : SelectionTarget(
                                                            behavior:
                                                                HitTestBehavior
                                                                    .opaque,
                                                            onTapDown: (_) =>
                                                                _select(f),
                                                            onDoubleTap: () =>
                                                                _open(f),
                                                            onSecondaryTapUp:
                                                                (
                                                                  d,
                                                                ) => _openMenu(
                                                                  d.globalPosition,
                                                                  f,
                                                                ),
                                                            child: content,
                                                          );
                                                    if (!_touch &&
                                                        !_picker &&
                                                        store.directory !=
                                                            null) {
                                                      final entry = _entryOf(f);
                                                      if (entry != null) {
                                                        final dragged =
                                                            selected.contains(
                                                              f.id,
                                                            )
                                                            ? _selectedEntries
                                                            : [entry];
                                                        row = Draggable<LocalDrag>(
                                                          key: ValueKey(
                                                            'local-drag-${f.name}',
                                                          ),
                                                          allowedButtonsFilter:
                                                              (buttons) =>
                                                                  buttons ==
                                                                  kPrimaryMouseButton,
                                                          data: LocalDrag(
                                                            store.directory!,
                                                            dragged,
                                                          ),
                                                          feedback:
                                                              _dragFeedback(
                                                                context,
                                                                dragged.length,
                                                              ),
                                                          dragAnchorStrategy:
                                                              pointerDragAnchorStrategy,
                                                          child: row,
                                                        );
                                                      }
                                                    }
                                                    return row;
                                                  },
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                        // Rubber band (desktop mouse on blank space): the rows'
                        // own selection highlight, over the rows, never
                        // hit-tested.
                        if (_band case final band? when band.active)
                          Positioned.fromRect(
                            rect: band.rect,
                            child: IgnorePointer(
                              child: DecoratedBox(
                                key: const ValueKey('local-rubber-band'),
                                decoration: BoxDecoration(
                                  color: Theme.of(context).colorScheme.primary
                                      .withValues(alpha: .12),
                                  border: Border.all(
                                    color: Theme.of(context).colorScheme.primary
                                        .withValues(alpha: .55),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
    // Desktop: the list's own focus for Delete / F2 / Enter / Ctrl+A. The
    // touch shell gets the tree it had.
    return _touch
        ? panel
        : Focus(focusNode: _focus, onKeyEvent: _onListKey, child: panel);
  }

  Future<void> _newFolder() async {
    final name = await _askName(
      title: '新建文件夹',
      key: const ValueKey('local-new-folder-field'),
    );
    if (name == null || name.isEmpty || !mounted) return;
    if (_invalidName(name) || store.entries.any((e) => e.name == name)) {
      notice(context, '名称无效或已存在', level: AppNoticeLevel.warning);
      return;
    }
    await store.createFolder(name);
  }

  Future<void> _releaseRoot(LocalRoot root) async {
    if (!await confirm(
          context,
          '取消授权“${root.name}”？',
          '文件仍在手机上；此应用不再列出该目录，重新授权后恢复。',
          accept: '取消授权',
        ) ||
        !mounted) {
      return;
    }
    await store.removeRoot(root);
    _refreshSelection();
  }

  /// 属性 (desktop, one entry): what the listing knows — type, location,
  /// size and modification time.
  Future<void> _properties(LocalEntry entry) {
    final file = entry.toDemoFile();
    return showAppDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        key: const ValueKey('local-properties-dialog'),
        scrollable: true,
        title: Text('${entry.name} 的属性', style: const TextStyle(fontSize: 17)),
        content: SizedBox(
          width: 380,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _propertyLine('类型', file.kind),
              _propertyLine('位置', entry.path ?? entry.uri ?? '—'),
              _propertyLine('大小', entry.directory ? '—' : file.size),
              _propertyLine('修改时间', file.modified),
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('local-properties-close'),
            onPressed: () => Navigator.pop(c),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Widget _propertyLine(String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 72,
          child: Text(
            label,
            style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
          ),
        ),
        Expanded(
          child: SelectableText(value, style: const TextStyle(fontSize: 12)),
        ),
      ],
    ),
  );

  /// Right click on the list's blank space (desktop): the actions that need
  /// no row — 新建文件 / 新建文件夹 / 刷新目录, and 粘贴 with something on
  /// the clipboard — plus 复制 / 剪切 while rows are selected. Runs through
  /// the same dispatch as the file menu and keeps the selection.
  Future<void> _blankMenu(Offset position) async {
    if (_touch || _picker) return;
    final idle = store.loading || store.directory == null;
    final chosen = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx,
        position.dy,
      ),
      items: [
        if (selected.isNotEmpty) ...[
          DeskMenuItem(
            value: 'copy',
            key: const ValueKey('local-blank-copy'),
            enabled: !_busy,
            child: const Text('复制'),
          ),
          DeskMenuItem(
            value: 'cut',
            key: const ValueKey('local-blank-cut'),
            enabled: !_busy,
            child: const Text('剪切'),
          ),
          const DeskMenuDivider(),
        ],
        DeskMenuItem(
          value: 'paste',
          key: const ValueKey('local-blank-paste'),
          enabled:
              (store.hasClipboard || store.hasRemoteClipboard) &&
              !_busy &&
              !idle,
          child: const Text('粘贴'),
        ),
        DeskMenuItem(
          value: 'new-file',
          key: const ValueKey('local-blank-new-file'),
          enabled: !idle,
          child: const Text('新建文件'),
        ),
        DeskMenuItem(
          value: 'new-folder',
          key: const ValueKey('local-blank-new-folder'),
          enabled: !idle,
          child: const Text('新建文件夹'),
        ),
        DeskMenuItem(
          value: 'refresh',
          key: const ValueKey('local-blank-refresh'),
          enabled: !store.loading,
          child: const Text('刷新目录'),
        ),
      ],
    );
    if (chosen == null || !mounted) return;
    _runAction(chosen, cancelSelection: false);
  }
}

/// One rubber-band gesture on the local list (desktop): the primary mouse
/// button held on the list's blank space. Coordinates are those of the list
/// stack; the rectangle grows from [origin] to [current] once the pointer
/// passed the slop ([active]); until then nothing is drawn and nothing
/// changes. The SFTP list's own `_RubberBand`, kept apart so neither list's
/// gesture depends on the other.
class _RubberBand {
  _RubberBand(this.pointer, this.origin) : current = origin;
  final int pointer;
  final Offset origin;
  Offset current;
  bool active = false;

  /// How the swept rows join the selection, fixed when the band appeared:
  /// Ctrl keeps what was selected ([additive]), Shift spans from the anchor
  /// ([spanning]), otherwise the band replaces the selection.
  bool additive = false, spanning = false;
  Set<String> base = <String>{};
  String? baseAnchor;
  Rect get rect => Rect.fromPoints(origin, current);
}

/// Rename / new-folder prompt; owns its text controller until the route is
/// gone (disposing it on pop would race the exit animation).
class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.title,
    required this.initial,
    required this.fieldKey,
  });
  final String title, initial;
  final Key fieldKey;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _controller = TextEditingController(text: widget.initial);

  @override
  void initState() {
    super.initState();
    _controller.selection = TextSelection(
      baseOffset: 0,
      extentOffset: widget.initial.length,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: Text(widget.title, style: const TextStyle(fontSize: 17)),
    content: SizedBox(
      width: 360,
      child: TextField(
        key: widget.fieldKey,
        controller: _controller,
        autofocus: true,
        maxLines: 1,
        onSubmitted: (value) => Navigator.pop(context, value),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _controller.text),
        child: const Text('确定'),
      ),
    ],
  );
}

/// "手机内部存储" tapped without access. Android 11+ ([supported]): the
/// user must turn on "所有文件访问权限"; 去设置 opens this app's own switch
/// page and the panel picks the grant up on resume. Android 10 and below:
/// the setting does not exist, so the button opens the system directory
/// picker for a folder to authorize instead.
class _StorageAccessDialog extends StatelessWidget {
  const _StorageAccessDialog({required this.supported});
  final bool supported;

  @override
  Widget build(BuildContext context) => AlertDialog(
    key: const ValueKey('local-storage-access-dialog'),
    scrollable: true,
    title: Text(
      supported ? '需要"所有文件访问权限"' : '需要授权目录',
      style: const TextStyle(fontSize: 17),
    ),
    content: Text(
      supported
          ? '浏览"手机内部存储"的根目录和 Download 等一级目录，以及插上的 U 盘等可移动存储，需要在系统设置中为本应用开启"所有文件访问权限"。\n\n'
                '点"去设置"打开本应用的开关页，打开后返回本应用即可浏览。未开启时也可以在"更多"里逐个授权目录。'
          : '此 Android 版本不能一次授权整个手机存储，需要逐个授权要浏览的目录。\n\n'
                '点"去授权"打开系统的目录选择器，选择一个文件夹（例如 Download，或 U 盘的根目录）。授权长期有效，可随时在"更多"里取消。',
      key: const ValueKey('local-storage-access-text'),
      style: TextStyle(
        fontSize: 13,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
    actions: [
      TextButton(
        key: const ValueKey('local-storage-access-cancel'),
        onPressed: () => Navigator.pop(context, false),
        child: const Text('取消'),
      ),
      FilledButton(
        key: const ValueKey('local-storage-access-go'),
        onPressed: () => Navigator.pop(context, true),
        child: Text(supported ? '去设置' : '去授权'),
      ),
    ],
  );
}
