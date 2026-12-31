import '../workbench/file_properties.dart';
import '../workbench/explorer_export.dart';
import '../workbench/model.dart'
    show LiveTerminalSession, LiveWorkbenchModel, RemoteFileSubmissionFailure;
import '../workbench/terminal_paths.dart';
import '../workbench/remote_destination.dart';
import '../workbench/remote_move_target.dart';

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:file_selector/file_selector.dart' as picker;

import 'dart:io';

import 'design.dart';
import '../workbench/file_kinds.dart';
import '../workbench/file_preview.dart' show openAsMimes;
import '../workbench/local_files_model.dart';
import '../workbench/panel_transfer.dart';
import '../src/rust/api.dart' as rust;
import '../run_log.dart';
import 'model.dart';
import 'file_scrollbar.dart';
import 'cached_path_field.dart';
import 'queue.dart';
import 'bookmarks.dart';
import 'local_directory_picker.dart';
import 'file_columns_touch.dart';
import 'touch_downloads.dart';
import '../platform/explorer_drop.dart';
import '../platform/local_storage.dart' show LocalEntry;
import '../platform/touch_shell.dart';
import '../app_notice.dart';

class RemoteDrag {
  RemoteDrag(
    this.sessionId,
    this.sourcePath,
    List<DemoFile> files, {
    this.generation,
  }) : files = List.unmodifiable(
         files.map(
           (file) => DemoFile(
             file.id,
             file.name,
             folder: file.folder,
             size: file.size,
             kind: file.kind,
             modified: file.modified,
             byteSize: file.byteSize,
             modifiedEpoch: file.modifiedEpoch,
             symlink: file.symlink,
           ),
         ),
       );
  final String sessionId, sourcePath;
  final List<DemoFile> files;
  final int? generation;
}

String quotePath(String path) => "'${path.replaceAll("'", "'\\''")}'";
typedef RemoteFileOpener = Future<void> Function(
  BuildContext,
  TerminalSession,
  DemoFile,
);

typedef RemoteBatchDestination = Future<void> Function(
  BuildContext,
  TerminalSession,
  List<DemoFile>,
  bool move,
);

/// "打开为": open a remote file with the system's handlers for the given
/// MIME candidates (see `openAsMimes`), through the preview download.
typedef RemoteFileOpenerAs = Future<void> Function(
  BuildContext,
  TerminalSession,
  DemoFile,
  List<String> mimes,
);

class SftpSidebar extends StatelessWidget {
  const SftpSidebar({
    super.key,
    required this.model,
    this.queueBuilder,
    this.onOpenFile,
    this.onEditFile,
    this.onEditFileWithEncoding,
    this.onSearchFiles,
    this.onTransferTo,
    this.onEditorDrafts,
    this.onOpenFileAs,
  });
  final WorkbenchModel model;
  final WidgetBuilder? queueBuilder;
  final RemoteFileOpener? onOpenFile;
  final RemoteFileOpener? onEditFile;
  final RemoteFileOpener? onEditFileWithEncoding;
  final RemoteBatchDestination? onTransferTo;
  final Future<DemoFile?> Function(BuildContext, TerminalSession)?
  onSearchFiles;
  final Future<void> Function(BuildContext)? onEditorDrafts;
  final RemoteFileOpenerAs? onOpenFileAs;
  @override
  Widget build(BuildContext context) {
    // Touch shell: the queue is a page of its own behind the SFTP header
    // button (sftp-queue → queueMaximized), never a strip under the file
    // list — the list keeps the whole height and its own restore button in
    // the queue returns to it.
    if (touchShell) {
      final files = model.focus == null
          ? const Center(child: Text('选择 SSH 会话后打开 SFTP'))
          : FilesPanel(
              key: ValueKey(model.focus!.id),
              model: model,
              pane: model.focus!,
              onOpenFile: onOpenFile,
              onEditFile: onEditFile,
              onEditFileWithEncoding: onEditFileWithEncoding,
              onSearchFiles: onSearchFiles,
              onTransferTo: onTransferTo,
              onEditorDrafts: onEditorDrafts,
              onOpenFileAs: onOpenFileAs,
            );
      // The list keeps its element while the queue page is up (the rail's
      // 传输队列 entry, the header's sftp-queue): zero flex and offstage,
      // back with its scroll offset after. The queue page replaces it.
      final queue = model.queueMaximized;
      return Material(
        color: Theme.of(context).colorScheme.surface,
        child: Column(
          children: [
            Expanded(
              flex: queue ? 0 : 1,
              child: Offstage(
                offstage: queue,
                child: ExcludeFocus(excluding: queue, child: files),
              ),
            ),
            // Under the file list alone: a footer naming the downloads in
            // progress with their speed and the way to the queue.
            if (queue)
              Expanded(
                child:
                    queueBuilder?.call(context) ?? TransferQueue(model: model),
              )
            else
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
              // The list keeps its element while the queue page is maximized
              // (the rail's 传输队列 entry): zero flex and offstage, back
              // with its scroll offset after.
              Expanded(
                flex: model.queueMaximized ? 0 : 1,
                child: Offstage(
                  offstage: model.queueMaximized,
                  child: ExcludeFocus(
                    excluding: model.queueMaximized,
                    child: model.focus == null
                        ? const Center(child: Text('选择 SSH 会话后打开 SFTP'))
                        : FilesPanel(
                            key: ValueKey(model.focus!.id),
                            model: model,
                            pane: model.focus!,
                            onOpenFile: onOpenFile,
                            onEditFile: onEditFile,
                            onEditFileWithEncoding: onEditFileWithEncoding,
                            onSearchFiles: onSearchFiles,
                            onTransferTo: onTransferTo,
                            onEditorDrafts: onEditorDrafts,
                            onOpenFileAs: onOpenFileAs,
                          ),
                  ),
                ),
              ),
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

class FilesPanel extends StatefulWidget {
  const FilesPanel({
    super.key,
    required this.model,
    required this.pane,
    this.onOpenFile,
    this.onEditFile,
    this.onEditFileWithEncoding,
    this.onSearchFiles,
    this.onTransferTo,
    this.onEditorDrafts,
    this.onOpenFileAs,
  });
  final WorkbenchModel model;
  final TerminalSession pane;
  final RemoteFileOpener? onOpenFile;
  final RemoteFileOpener? onEditFile;
  final RemoteFileOpener? onEditFileWithEncoding;
  final RemoteBatchDestination? onTransferTo;
  final Future<DemoFile?> Function(BuildContext, TerminalSession)?
  onSearchFiles;
  final Future<void> Function(BuildContext)? onEditorDrafts;
  final RemoteFileOpenerAs? onOpenFileAs;
  @override
  State<FilesPanel> createState() => _FilesPanelState();
}

/// Case-insensitive compare with the raw spelling as a stable tie-breaker:
/// mixed-case listings must not bucket uppercase first. Shared by the SFTP
/// and 本地文件 lists.
int compareFileText(String a, String b) {
  final x = a.toLowerCase().compareTo(b.toLowerCase());
  return x != 0 ? x : a.compareTo(b);
}

/// Column vocabulary of the file lists (SFTP and 本地文件): stable
/// identifiers (persisted per host for SFTP), their labels and default
/// widths. The canonical order doubles as the sort-column index mapping.
const fileColumnIds = [
  'name',
  'size',
  'modified',
  'kind',
  'permissions',
  'owner',
];
const fileColumnLabels = {
  'name': '名称',
  'size': '大小',
  'modified': '修改时间',
  'kind': '类型',
  'permissions': '权限',
  'owner': '所有者',
};
const fileColumnDefaultWidths = {
  'name': 210.0,
  'size': 90.0,
  'modified': 155.0,
  'kind': 105.0,
  'permissions': 108.0,
  'owner': 96.0,
};

/// Memory key of the 本地文件 list's column widths: SFTP remembers its
/// layout per host, the local list under this one reserved key of the same
/// device-local record ("本地"), so the two never share a width.
const localFilesColumnKey = 'local';

/// Glyph of a non-folder entry from its kind label (see `sftpFileKind` for
/// the classification source); folders use [Icons.folder_outlined].
IconData fileKindIcon(String kind) => switch (kind) {
  'JSON' || 'YAML' || 'XML' || 'CSV' => Icons.data_object,
  'Markdown' => Icons.article_outlined,
  '日志' || '文本' => Icons.description_outlined,
  'Python' ||
  'JavaScript' ||
  'TypeScript' ||
  'Rust' ||
  'Go' ||
  'Java' ||
  'C' ||
  'C++' ||
  '.NET' ||
  'Kotlin' ||
  'Swift/Objective-C' ||
  '源代码' ||
  'CSS' ||
  'HTML' => Icons.code,
  'SQL' || '数据库' => Icons.storage_outlined,
  '配置文件' => Icons.tune,
  'Word' || 'Excel' || 'PowerPoint' || 'Notebook' => Icons.article_outlined,
  '安装包' => Icons.inventory_2_outlined,
  '字体' => Icons.font_download_outlined,
  '磁盘映像' => Icons.disc_full_outlined,
  '密钥' => Icons.key_outlined,
  '二进制' => Icons.memory_outlined,
  'Shell' => Icons.terminal,
  '图片' => Icons.image_outlined,
  '视频' => Icons.movie_outlined,
  '音频' => Icons.audio_file_outlined,
  'PDF' => Icons.picture_as_pdf_outlined,
  '压缩包' => Icons.folder_zip_outlined,
  '可执行' || '动态库' => Icons.settings_applications_outlined,
  _ => Icons.description_outlined,
};

/// Desk-themed panel style shared by the file menus (SFTP and 本地文件)
/// and their cascades.
MenuStyle panelMenuStyle(BuildContext context) {
  final scheme = Theme.of(context).colorScheme;
  return MenuStyle(
    backgroundColor: WidgetStatePropertyAll(scheme.surface),
    surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
    elevation: const WidgetStatePropertyAll(8),
    padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(vertical: 4)),
    shape: WidgetStatePropertyAll(
      RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: scheme.outlineVariant),
      ),
    ),
    minimumSize: const WidgetStatePropertyAll(Size(264, 0)),
    maximumSize: const WidgetStatePropertyAll(Size(560, 560)),
  );
}

/// Compact menu item: 34px rows, subtle hover, dimmed disabled.
ButtonStyle panelMenuItemStyle(BuildContext context) {
  final scheme = Theme.of(context).colorScheme;
  return ButtonStyle(
    foregroundColor: WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.disabled)
          ? scheme.onSurfaceVariant.withValues(alpha: 0.45)
          : scheme.onSurface,
    ),
    backgroundColor: WidgetStateProperty.resolveWith(
      (states) => states.contains(WidgetState.hovered)
          ? scheme.primary.withValues(alpha: 0.10)
          : Colors.transparent,
    ),
    overlayColor: WidgetStatePropertyAll(
      scheme.primary.withValues(alpha: 0.08),
    ),
    textStyle: WidgetStatePropertyAll(
      TextStyle(fontSize: 13, color: scheme.onSurface),
    ),
    padding: const WidgetStatePropertyAll(EdgeInsets.symmetric(horizontal: 12)),
    minimumSize: const WidgetStatePropertyAll(Size.fromHeight(34)),
    maximumSize: const WidgetStatePropertyAll(Size.fromWidth(double.infinity)),
  );
}

/// Static-file icon of a row (folder/kind precedence follows metadata) with
/// the symlink badge; shared by the name cell so the edit swap keeps the
/// glyph position identical.
Widget fileKindIconWidget(BuildContext context, DemoFile f) => SizedBox(
  width: 18,
  height: 18,
  child: Stack(
    children: [
      Icon(
        f.folder ? Icons.folder_outlined : fileKindIcon(f.kind),
        size: 16,
        color: f.folder ? Desk.warning : Theme.of(context).hintColor,
      ),
      if (f.symlink)
        Positioned(
          right: 0,
          bottom: 0,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surface,
              shape: BoxShape.circle,
            ),
            child: Icon(
              Icons.subdirectory_arrow_right,
              size: 10,
              color: Theme.of(context).colorScheme.primary,
            ),
          ),
        ),
    ],
  ),
);

/// One rubber-band gesture on the file list: the primary mouse button held
/// on the list's blank space. Coordinates are those of the list stack; the
/// rectangle grows from [origin] to [current] once the pointer passed the
/// slop ([active]); until then nothing is drawn and nothing changes.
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

class _FilesPanelState extends State<FilesPanel> with WidgetsBindingObserver {
  final _fileMenu = MenuController();
  final _fileMenuAnchor = GlobalKey();
  DemoFile? _menuFile;
  int _menuRequest = 0;
  int _navigationRequest = 0;
  final selected = <String>{};
  final _focus = FocusNode();
  final _renameFocus = FocusNode();

  /// Name cell of the row being renamed. The touch shell keeps it inside
  /// the viewport for as long as the editor is open (see _revealRenameRow).
  final _renameEditorKey = GlobalKey();

  /// Keyboard inset seen by the last build; a change re-reveals the row.
  double? _seenKeyboardInset;
  final _rename = TextEditingController(), _filter = TextEditingController();
  late final TextEditingController _path;
  final _horizontal = ScrollController();
  final _vertical = ScrollController();
  String? editing, renameError, anchor, hoverTarget, _newEntryTail;
  bool _renameBusy = false, _pathEditing = false;

  /// Set while a batched remote delete is in flight; the delete entry points
  /// (toolbar, menu, Delete key) refuse re-entry and the retry button waits.
  bool _deleteBusy = false;

  /// Failures of the latest delete cycle, backing the 查看明细 dialog and its
  /// retry button; cleared when the list is consumed or the view is gone.
  List<RemoteDeleteFailure> _deleteFailures = const [];

  /// Android touch shell: a long press enters multi-select (selection action
  /// bar), a tap opens or toggles. The desktop press-to-select and immediate
  /// drag never run there, so the list scrolls with the finger.
  bool get _touch => touchShell;
  bool _touchMultiSelect = false;

  /// The session's SSH connection is gone. Live sessions publish it through
  /// [TerminalSession.disconnected] from the controller listener; the
  /// controller itself is the fresher source while that is still pending.
  bool get _disconnected {
    final session = p;
    return session.disconnected ||
        (session is LiveTerminalSession && !session.controller.connected);
  }

  /// Manual reconnect of the same tab, the entry the terminal surface offers;
  /// nothing here reconnects on its own.
  void _reconnect() {
    if (m.isClosing) return;
    final session = p;
    if (session is LiveTerminalSession) {
      unawaited(session.controller.reconnect());
      return;
    }
    // Mock sessions have no controller: flip the tab's flag like the tab menu.
    final tab = m.tabs
        .where((t) => identical(m.session(t), session))
        .firstOrNull;
    if (tab != null) m.setDisconnected(tab.id, false);
  }

  void _touchToggle(DemoFile f) {
    _focus.requestFocus();
    if (!selected.add(f.id)) selected.remove(f.id);
    anchor = f.id;
    setState(() {});
  }

  /// Long press: the first one starts multi-select with this entry, later
  /// ones toggle. Nothing is opened, moved or dragged.
  void _touchLongPress(DemoFile f) {
    if (editing == f.id || _renameBusy) return;
    if (!_touchMultiSelect) {
      _touchMultiSelect = true;
      selected
        ..clear()
        ..add(f.id);
    } else {
      _touchToggle(f);
    }
    anchor = f.id;
    setState(() {});
    unawaited(HapticFeedback.selectionClick());
  }

  /// Tap: outside multi-select it enters the folder or opens the file exactly
  /// like the desktop double click; inside it toggles the selection.
  void _touchTap(DemoFile f) {
    if (editing == f.id) return;
    if (_touchMultiSelect) {
      _touchToggle(f);
      return;
    }
    open(f);
  }

  /// Leaves multi-select without touching the selection itself (a
  /// navigation that clears the selection calls this too).
  void _touchSelectionDone() {
    _touchMultiSelect = false;
    anchor = null;
  }

  /// Closes the selection action bar and drops the selection.
  void _touchCancelSelection() => setState(() {
    _touchMultiSelect = false;
    selected.clear();
    anchor = null;
  });

  /// Runs one action-bar entry against the frozen selection, exactly like the
  /// context menu does, then leaves multi-select. Rename keeps the single
  /// selected row for the inline editor.
  void _touchAction(String action) {
    if (selected.isEmpty) return;
    unawaited(() async {
      try {
        await menuDispatch(action);
      } finally {
        if (action != 'rename' && mounted) _touchCancelSelection();
      }
    }());
  }

  /// Desktop rubber-band selection. A primary mouse press on the list's
  /// blank space — below the last row or right of the columns — that moves
  /// past [_rubberBandSlop] draws a translucent rectangle in the selection
  /// highlight colour; every row it crosses joins the selection: Ctrl adds
  /// to the selection held when the band appeared, Shift spans from the
  /// anchor, otherwise the band replaces it. A press on a row never starts
  /// one (the row's press-select and drag-out keep that pointer), and the
  /// header, column grips, both scrollbar strips, an open file menu and the
  /// touch shell are left alone. A press released before the slop is a
  /// click on blank space: it clears the selection, with Ctrl or Shift
  /// held it keeps it. The rectangle lives in viewport
  /// coordinates; rows are matched against the live scroll offset, so a
  /// wheel or the edge auto-scroll never misaligns the two.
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

  /// The validation error under the row being renamed: the only row taller
  /// than [_rowHeight], so the row geometry needs its height.
  final _renameErrorKey = GlobalKey();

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

  double _scrollY() => _vertical.hasClients ? _vertical.position.pixels : 0.0;

  /// Extra height of the renamed row while its error shows below it.
  double _renameExtra() {
    if (editing == null || renameError == null) return 0;
    return _laid(_renameErrorKey)?.size.height ?? 0;
  }

  /// List slot (0 = the parent entry, 1..n the visible files) of the renamed
  /// row, or -1.
  int get _editingSlot =>
      editing == null ? -1 : visible.indexWhere((f) => f.id == editing) + 1;

  /// Top of list slot [slot] in list content coordinates.
  double _rowTop(int slot) {
    final editingSlot = _editingSlot;
    return slot * _rowHeight +
        (editingSlot >= 0 && slot > editingSlot ? _renameExtra() : 0);
  }

  /// The list slot at content height [y]: below the list it is
  /// `visible.length + 1`, above it -1.
  int _rowAt(double y) {
    final editingSlot = _editingSlot, extra = _renameExtra();
    if (editingSlot >= 0 && extra > 0) {
      final bottom = (editingSlot + 1) * _rowHeight + extra;
      if (y >= editingSlot * _rowHeight && y < bottom) return editingSlot;
      if (y >= bottom) return ((y - extra) / _rowHeight).floor();
    }
    return (y / _rowHeight).floor();
  }

  /// The list slots crossing the content span [top, bottom) (inclusive), or
  /// null when the span lies beside the rows.
  (int, int)? _rowsIn(double top, double bottom) {
    if (bottom <= top) return null;
    final count = visible.length + 1;
    var first = _rowAt(top), last = _rowAt(bottom);
    if (last > first && _rowTop(last) >= bottom) last--;
    if (first > last || first >= count || last < 0) return null;
    return (first < 0 ? 0 : first, last >= count ? count - 1 : last);
  }

  void _bandDown(PointerDownEvent event) {
    if (_touch ||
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
    // entry included) the row keeps the press: its press-select on pointer
    // down and its drag-out are untouched. Only blank space bands.
    final inList = geometry.list.globalToLocal(event.position);
    final slot = _rowAt(inList.dy + _scrollY());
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
      // Shift held keeps it, like a modified click on a row. Right clicks
      // never reach here (no primary button, the menu keeps them) and the
      // touch shell is filtered in _bandDown.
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

  /// Drops the gesture without a rebuild (dispose, pane change).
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
    final scroll = _scrollY();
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

  /// Ctrl+wheel list font scale, session-only like the terminal zoom.
  static const _fontScaleMin = 0.8, _fontScaleMax = 1.6;
  double _fontScale = 1.0;
  double get _rowHeight => (compact ? 28 : 33) * _fontScale;
  double get _nameSize => 11 * _fontScale;
  double get _metaSize => 10 * _fontScale;
  late String _shownPath;
  late int _shownGeneration;
  bool hidden = false, compact = false, filtering = false, foldersFirst = true;
  Object? _defaultsRevision;
  int sortColumn = 0;
  bool ascending = true;
  List<DemoFile>? _visible;
  Object? _listingKey, _visibleKey;

  Object? _currentListingKey() => p.fileListRevision == null
      ? null
      : (
          p,
          p.path,
          p.connectionGeneration,
          p.fileListRevision,
          p.files,
          p.files.length,
        );
  // Stable column identifiers (persisted per host); the canonical order
  // doubles as the sort-column index mapping. Default layout leads with
  // 名称-大小-修改时间. The vocabulary is shared with 本地文件.
  static const _columnIds = fileColumnIds;
  static const _columnLabels = fileColumnLabels;
  static const _columnDefaultWidths = fileColumnDefaultWidths;
  List<String> _columnOrder = List.of(_columnIds);
  Set<String> _hiddenColumns = {};
  final widths = <String, double>{..._columnDefaultWidths};
  Iterable<String> get _columns =>
      _columnOrder.where((id) => !_hiddenColumns.contains(id));
  int _sortIndexOf(String id) => _columnIds.indexOf(id);
  Timer? _columnSave;
  VoidCallback? _flushColumns;

  /// Touch shell column resizing. Three ways to the same widths: the ±12dp
  /// zones at every column boundary (with a guide line through the list and
  /// a haptic tick), the handles of the adjust mode a long press on the
  /// header enters, and the 列设置 dialog under 更多. The drag state lives
  /// here: the resized column's width when the drag began and the
  /// boundary's x in list coordinates, so the guide line follows the width.
  bool _touchColumns = false;
  double? _touchGuideX, _touchGuideOrigin, _touchDragBase;
  final _listStackKey = GlobalKey();
  final _headerKey = GlobalKey();

  /// The column an edge of [cell]'s header adjusts and the drag bookkeeping
  /// for it; null when nothing is to the left of that edge.
  TouchColumnResizeCallbacks _touchResize(String cell, TouchColumnEdge edge) =>
      (
        start: (strip) {
          final target = touchResizeTargetColumn(_columns.toList(), cell, edge);
          if (target == null) return;
          final base = widths[target] ?? _columnDefaultWidths[target]!;
          final stripBox = strip.findRenderObject();
          final stack = _listStackKey.currentContext?.findRenderObject();
          if (stripBox is! RenderBox || stack is! RenderBox) return;
          // The boundary this zone belongs to: the zone's inner edge.
          final boundary = stripBox.localToGlobal(
            Offset(
              edge == TouchColumnEdge.trailing ? touchColumnResizeZone : 0,
              0,
            ),
          );
          _touchDragBase = base;
          _touchGuideOrigin = stack.globalToLocal(boundary).dx;
          setState(() => _touchGuideX = _touchGuideOrigin);
          unawaited(touchColumnHaptic());
        },
        delta: (dx) {
          final target = touchResizeTargetColumn(_columns.toList(), cell, edge);
          final base = _touchDragBase;
          final origin = _touchGuideOrigin;
          if (target == null || base == null || origin == null) return;
          setState(() {
            // Pan updates carry increments: accumulate on the live width.
            final next = clampFileColumnWidth((widths[target] ?? base) + dx);
            widths[target] = next;
            _touchGuideX = origin + (next - base);
          });
        },
        end: () {
          if (_touchDragBase == null) return;
          _touchDragBase = null;
          setState(() => _touchGuideX = null);
          // Settled: saved at once (per host for SFTP).
          _rememberColumns();
        },
      );

  /// 更多 → 列设置 (touch shell): the width of every visible column with
  /// − / + and a slider; 应用 saves them like a settled drag.
  Future<void> touchColumnSettings() async {
    final columns = _columns.toList();
    final result = await showFileColumnWidthsDialog(
      context,
      columns: columns,
      labels: _columnLabels,
      widths: widths,
      defaults: _columnDefaultWidths,
    );
    if (result == null || !mounted) return;
    setState(() {
      for (final entry in result.entries) {
        if (_columnDefaultWidths.containsKey(entry.key)) {
          widths[entry.key] = clampFileColumnWidth(entry.value);
        }
      }
    });
    _rememberColumns();
  }

  /// A pointer down outside the header row leaves the adjust mode; the
  /// press itself goes on to whatever it hit.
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

  /// Header cell of the touch shell: the sorting tap in the middle, the
  /// ±12dp resize zones at both edges, and a long press that enters the
  /// adjust mode. While that mode is on a tap sorts nothing (the fingers
  /// are busy with the handles); tapping outside the header leaves it.
  Widget _touchHeaderCell(BuildContext context, String id, int index) => Stack(
    children: [
      Positioned.fill(
        key: ValueKey('sftp-column-$id'),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onLongPress: _touchColumns
              ? null
              : () {
                  setState(() => _touchColumns = true);
                  unawaited(touchColumnHaptic());
                },
          child: InkWell(
            onTap: _touchColumns
                ? null
                : () {
                    setState(() {
                      ascending = sortColumn == index ? !ascending : true;
                      sortColumn = index;
                      _newEntryTail = null;
                    });
                    if (!m.isMock) m.rememberSort(p.host.id, index, ascending);
                  },
            child: Padding(
              padding: const EdgeInsets.only(left: 10, right: 10),
              child: Text(
                '${_columnLabels[id] ?? id}${sortColumn == index ? (ascending ? '  ↑' : '  ↓') : ''}',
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

  /// The column header row. Desktop keeps the 7px resize grips between the
  /// cells (their line is the divider); the touch shell has no grips (its
  /// zones and handles live in the cells), so every cell spans its whole
  /// column and the dividers between them come from [_touchDividers].
  Widget _headerRow(BuildContext context) => Row(
    children: [
      for (final id in _columns)
        SizedBox(
          width: widths[id] ?? _columnDefaultWidths[id]!,
          child: Row(
            children: [
              Expanded(child: _headerCell(context, id)),
              if (!_touch)
                ResizeGrip(
                  key: ValueKey('file-column-$id'),
                  horizontal: true,
                  onEnd: () => _rememberColumns(),
                  onDelta: (d) {
                    setState(
                      () => widths[id] = clampFileColumnWidth(
                        (widths[id] ?? _columnDefaultWidths[id]!) + d,
                      ),
                    );
                    _rememberColumns(debounce: true);
                  },
                ),
            ],
          ),
        ),
    ],
  );

  /// The dividers of the touch header: a vertical line on every boundary
  /// between two columns (none after the last), following the widths. They
  /// paint only, under the handles of the adjust mode.
  List<Widget> _touchDividers() {
    final dividers = <Widget>[];
    var x = 0.0;
    final columns = _columns.toList();
    for (final id in columns.take(columns.length - 1)) {
      x += widths[id] ?? _columnDefaultWidths[id]!;
      dividers.add(
        TouchColumnDivider(key: ValueKey('sftp-column-divider-$id'), left: x),
      );
    }
    return dividers;
  }

  /// The handles of the adjust mode: one on every column's right boundary,
  /// resizing that column.
  List<Widget> _touchHandles() {
    final handles = <Widget>[];
    var x = 0.0;
    for (final id in _columns) {
      x += widths[id] ?? _columnDefaultWidths[id]!;
      handles.add(
        TouchColumnHandle(
          key: ValueKey('touch-column-handle-$id'),
          left: x,
          callbacks: _touchResize(id, TouchColumnEdge.trailing),
        ),
      );
    }
    return handles;
  }

  /// Only width-drag updates are debounced. Reorder/show-hide writes enter the
  /// model's pending-operation registry before a window can be closed.
  void _rememberColumns({bool debounce = false}) {
    _columnSave?.cancel();
    final model = m, host = p.host.id;
    final layout = SftpColumnLayout(
      order: List.of(_columnOrder),
      hidden: Set.of(_hiddenColumns),
      widths: Map.of(widths),
    );
    void save() {
      _flushColumns = null;
      model.rememberColumns(host, layout);
    }

    _flushColumns = save;
    if (debounce) {
      _columnSave = Timer(const Duration(milliseconds: 800), save);
    } else {
      save();
    }
  }

  Future<void> configureColumns() async {
    final order = List<String>.of(_columnOrder),
        hidden = Set<String>.of(_hiddenColumns);
    final result = await showAppDialog<bool>(
      context: context,
      builder: (dialog) => StatefulBuilder(
        builder: (dialog, update) => AlertDialog(
          scrollable: true,
          title: const Text('文件列表列'),
          content: SizedBox(
            width: 320,
            height: 240,
            child: ReorderableListView(
              onReorderItem: (oldIndex, newIndex) => update(() {
                final item = order.removeAt(oldIndex);
                order.insert(newIndex, item);
              }),
              children: [
                for (final id in order)
                  CheckboxListTile(
                    key: ValueKey('configure-file-column-$id'),
                    title: Text(_columnLabels[id] ?? id),
                    subtitle: id == 'name'
                        ? const Text('名称列保持可见，支持移动位置')
                        : null,
                    value: !hidden.contains(id),
                    onChanged: id == 'name'
                        ? null
                        : (value) => update(() {
                            if (value == true) {
                              hidden.remove(id);
                            } else {
                              hidden.add(id);
                            }
                          }),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('应用'),
            ),
          ],
        ),
      ),
    );
    if (result == true && mounted) {
      setState(() {
        _columnOrder = order;
        _hiddenColumns = hidden;
      });
      _rememberColumns();
    }
  }

  Timer? _hoverTimer;
  final _folderBounds = <String, GlobalKey>{};
  final _folderObjects = <String, DemoFile>{};
  bool _explorerOver = false;

  /// True while an Explorer drag hovers the right-edge hot strip: dropping
  /// there targets the current directory instead of the row under it.
  bool _explorerHotZone = false;
  static const _explorerHotZoneWidth = 72.0;
  List<DemoFile> clipboard = [];
  bool cut = false;
  WorkbenchModel get m => widget.model;
  TerminalSession get p => widget.pane;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _path = TextEditingController(text: p.path);
    _shownPath = p.path;
    _shownGeneration = p.connectionGeneration;
    // Clicking outside the inline rename editor cancels it; only Enter in the
    // field applies the new name (Escape also cancels via the key handler).
    _renameFocus.addListener(_renameFocusChanged);
    _applyBrowserDefaults();
    _applyPendingLocation();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // The keyboard inset also arrives through MediaQuery alone (an embedding
    // that only resizes, the widget tests): the same reveal as below.
    final inset = MediaQuery.maybeViewInsetsOf(context)?.bottom ?? 0;
    if (_seenKeyboardInset != null && _seenKeyboardInset != inset) {
      _revealRenameRow();
    }
    _seenKeyboardInset = inset;
  }

  @override
  void didChangeMetrics() {
    // The soft keyboard (adjustResize) changes viewInsets.bottom and the
    // shell shrinks this list with it: the row being renamed could end up
    // under the keyboard, so it is brought back once that frame is laid out.
    _revealRenameRow();
  }

  /// Touch shell: the row being renamed must stay inside the viewport. It
  /// runs when the editor opened and again after every window metrics
  /// change (the soft keyboard shrinking the list), after the frame that
  /// laid the new size out. The name cell is centred vertically and its
  /// start kept visible horizontally, so the editor is never clipped by
  /// the column viewport or hidden under the keyboard. Desktop is unchanged.
  void _revealRenameRow([int attempt = 0]) {
    final id = editing;
    if (!_touch || !mounted || id == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || editing != id) return;
      final target = _renameEditorKey.currentContext;
      if (target == null) {
        // A lazily built row outside the list's cache window (its selection
        // survived a scroll): bring it in by index, then align next frame.
        final index = visible.indexWhere((f) => f.id == id);
        final position = _vertical.hasClients ? _vertical.position : null;
        if (index < 0 || position == null || attempt >= 3) return;
        _vertical.jumpTo(
          ((index + 1) * _rowHeight).clamp(0.0, position.maxScrollExtent),
        );
        _revealRenameRow(attempt + 1);
        return;
      }
      Scrollable.ensureVisible(target, alignment: 0.5, duration: Duration.zero);
      Scrollable.ensureVisible(
        target,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        duration: Duration.zero,
      );
    });
  }

  void _renameFocusChanged() {
    if (_renameFocus.hasFocus || _renameBusy || editing == null) return;
    if (mounted) {
      setState(() {
        editing = null;
        renameError = null;
      });
    }
  }

  @override
  void didUpdateWidget(FilesPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _applyBrowserDefaults();
    if (!identical(oldWidget.pane, p) ||
        _shownPath != p.path ||
        _shownGeneration != p.connectionGeneration) {
      _hoverTimer?.cancel();
      hoverTarget = null;
      _bandReset();
      _explorerOver = false;
      _folderBounds.clear();
      _folderObjects.clear();
      _newEntryTail = null;
      _shownPath = p.path;
      _shownGeneration = p.connectionGeneration;
      _path.text = p.path;
      selected.clear();
      anchor = null;
      editing = null;
      renameError = null;
    } else if (_currentListingKey() == null ||
        _currentListingKey() != _listingKey) {
      // An explicit refresh may replace/remove rows in the same directory.
      // Keep valid selections, but never route keys through missing objects.
      final ids = p.files.map((file) => file.id).toSet();
      selected.removeWhere((id) => !ids.contains(id));
      if (anchor != null && !ids.contains(anchor)) anchor = null;
      if (editing != null && !ids.contains(editing)) {
        editing = null;
        renameError = null;
      }
    }
    _applyPendingLocation();
  }

  void _trimFolderRegistries() {
    _folderBounds.removeWhere((_, key) => key.currentContext == null);
    _folderObjects.removeWhere((id, _) => !_folderBounds.containsKey(id));
  }

  void _applyBrowserDefaults() {
    final revision = (m, m.fileDefaultsRevision, p.host.id);
    if (_defaultsRevision == revision) return;
    _columnSave?.cancel();
    _flushColumns?.call();
    _defaultsRevision = revision;
    foldersFirst = m.fileFoldersFirst;
    hidden = m.fileShowHidden;
    compact = m.fileCompact;
    sortColumn = 0;
    ascending = true;
    _columnOrder = List.of(_columnIds);
    _hiddenColumns = {};
    widths
      ..clear()
      ..addAll(_columnDefaultWidths);
    final remembered = m.rememberedSort(p.host.id);
    if (remembered case final pref?) {
      sortColumn = pref.$1;
      ascending = pref.$2;
    }
    final layout = m.rememberedColumns(p.host.id);
    if (layout != null) {
      // Only stable ids this build understands survive; anything else keeps
      // the default layout instead of corrupting order or widths.
      final known = layout.order
          .where(_columnDefaultWidths.containsKey)
          .toList();
      for (final id in _columnIds) {
        if (!known.contains(id)) known.add(id);
      }
      _columnOrder = known;
      _hiddenColumns = layout.hidden
          .where((id) => id != 'name' && _columnDefaultWidths.containsKey(id))
          .toSet();
      for (final entry in layout.widths.entries) {
        final width = entry.value;
        if (_columnDefaultWidths.containsKey(entry.key) &&
            width.isFinite &&
            width >= 60 &&
            width <= 500) {
          widths[entry.key] = width;
        }
      }
    }
    _visible = null;
  }

  void _applyPendingLocation() {
    final location = p.pendingFileLocation;
    if (location == null) return;
    p.pendingFileLocation = null;
    if (location.generation != p.connectionGeneration ||
        location.directory != p.path) {
      return;
    }
    _filter.clear();
    _visible = null;
    selected.clear();
    anchor = editing = renameError = null;
    final file = location.file;
    if (file != null && p.files.any((f) => f.id == file)) {
      selected.add(file);
      anchor = file;
      hidden = hidden || file.split('/').last.startsWith('.');
      _scrollToFile(file, p, location.generation);
    }
  }

  void _scrollToFile(
    String file,
    TerminalSession source,
    int generation, {
    bool bottom = false,
  }) {
    void reveal(int retries) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !identical(source, p) ||
            source.connectionGeneration != generation ||
            !selected.contains(file) ||
            !_vertical.hasClients) {
          return;
        }
        final index = visible.indexWhere((f) => f.id == file);
        if (index < 0) return;
        final rowHeight = compact ? 28.0 : 33.0;
        final target =
            (index + 1) * rowHeight -
            (bottom ? _vertical.position.viewportDimension - rowHeight : 0);
        final maximum = _vertical.position.maxScrollExtent;
        _vertical.jumpTo(target.clamp(0, maximum));
        if (_horizontal.hasClients) _horizontal.jumpTo(0);
        // A lazy list can still estimate its old extent immediately after an
        // insertion. The jump lays out its tail; use the corrected next frame.
        if (target > maximum && retries > 0) {
          reveal(retries - 1);
          WidgetsBinding.instance.scheduleFrame();
        }
      });
    }

    reveal(2);
  }

  void run(Future<void> work) => unawaited(
    work.catchError((Object error) {
      if (mounted) notice(context, '操作失败：$error', level: AppNoticeLevel.error);
    }),
  );
  String pathOf(String directory, String name) =>
      '${directory == '/' ? '' : directory}/$name';
  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _hoverTimer?.cancel();
    _bandReset();
    _focus.dispose();
    _renameFocus.dispose();
    _path.dispose();
    _rename.dispose();
    _filter.dispose();
    _horizontal.dispose();
    _columnSave?.cancel();
    _flushColumns?.call();
    _vertical.dispose();
    super.dispose();
  }

  List<DemoFile> get visible {
    final cached = _visible;
    if (cached != null) return cached;
    final query = _filter.text.toLowerCase();
    final list = p.files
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
        // Case-insensitive compare with the raw spelling as a stable
        // tie-breaker: mixed-case listings must not bucket uppercase first.
        3 => compareFileText(a.kind, b.kind),
        4 => (a.permissions ?? -1).compareTo(b.permissions ?? -1),
        5 => compareFileText(a.owner ?? '', b.owner ?? ''),
        _ => compareFileText(a.name, b.name),
      };
      return ascending ? x : -x;
    });
    final tail = list.where((file) => file.id == _newEntryTail).firstOrNull;
    if (tail != null) {
      list.remove(tail);
      list.add(tail);
    }
    return _visible = list;
  }

  bool _sameSource(
    WorkbenchModel model,
    TerminalSession source,
    int generation,
    int? native,
  ) =>
      mounted &&
      identical(m, model) &&
      identical(p, source) &&
      !model.isClosing &&
      model.sessions.contains(source) &&
      source.connectionGeneration == generation &&
      (source is! LiveTerminalSession ||
          (source.controller.id == native && source.controller.connected));

  Future<bool> _navigateDirectory(
    String path, {
    bool back = false,
    bool ahead = false,
  }) async {
    final model = m, source = p;
    final generation = source.connectionGeneration;
    final native = source is LiveTerminalSession ? source.controller.id : null;
    final originPath = source.path;
    final history = List<String>.of(source.back);
    final forward = List<String>.of(source.forward);
    final request = ++_navigationRequest;
    final operation = model.loadDirectory(
      source,
      path,
      remember: !back && !ahead,
    );
    // Live loadDirectory allocates its epoch synchronously before its first await.
    final epoch = source is LiveTerminalSession ? source.directoryEpoch : null;
    await operation;
    if (!_sameSource(model, source, generation, native) ||
        request != _navigationRequest ||
        (source is LiveTerminalSession && source.directoryEpoch != epoch) ||
        source.path != path ||
        source.loadingDirectory ||
        source.sftpError != null) {
      return false;
    }
    if (back) {
      if (!listEquals(source.back, history) ||
          !listEquals(source.forward, forward) ||
          history.isEmpty ||
          history.last != path) {
        return false;
      }
      source.back.removeLast();
      source.forward.add(originPath);
    }
    if (ahead) {
      if (!listEquals(source.back, history) ||
          !listEquals(source.forward, forward) ||
          forward.isEmpty ||
          forward.last != path) {
        return false;
      }
      source.forward.removeLast();
      source.back.add(originPath);
    }
    _path.text = source.path;
    _shownPath = source.path;
    setState(() {
      selected.clear();
      editing = null;
      _touchSelectionDone();
    });
    return true;
  }

  void _editPath() {
    _path.text = p.path;
    _path.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _path.text.length,
    );
    setState(() => _pathEditing = true);
  }

  void navigate(String path) =>
      run(_navigateDirectory(path).then<void>((_) {}));

  /// Address-bar submission. A directory path navigates exactly as before;
  /// a failed read is retried through the terminal locate flow — the target
  /// may be a file, which opens its parent directory and highlights it there
  /// (remote stat or a same-name listing entry decides).
  void _submitAddress(String value) => run(() async {
    try {
      await _navigateDirectory(value);
    } on Object {
      // The failed read left the panel in its error state; the locate
      // retry republishes the listing (and clears it on success).
      p.sftpError = null;
      await m.locateTerminalPath(p, value);
    }
  }());

  void select(DemoFile f) {
    _focus.requestFocus();

    final rows = visible,
        shift = HardwareKeyboard.instance.isShiftPressed,
        ctrl = HardwareKeyboard.instance.isControlPressed;
    if (shift && anchor != null && rows.any((f) => f.id == anchor)) {
      final a = rows.indexWhere((f) => f.id == anchor), b = rows.indexOf(f);
      selected.addAll(
        rows.sublist(a < b ? a : b, (a > b ? a : b) + 1).map((f) => f.id),
      );
    } else if (ctrl) {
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

  Future<void> _openSymlink(DemoFile file) async {
    final source = p as LiveTerminalSession;
    final generation = source.controller.generation,
        epoch = source.directoryEpoch;
    final id = source.controller.id;
    if (id == null || !source.controller.connected) {
      throw StateError('关联SSH已断开');
    }
    final target = await rust.sftpResolveEntry(
      id: id,
      generation: generation,
      path: file.id,
    );
    if (!mounted ||
        !identical(p, source) ||
        source.controller.id != id ||
        source.controller.generation != generation ||
        !source.controller.connected ||
        source.directoryEpoch != epoch) {
      return;
    }
    if (target.directory) {
      await _navigateDirectory(target.path);
    } else {
      final opener = widget.onOpenFile;
      if (opener != null) await opener(context, source, file);
    }
  }

  void open(DemoFile f) {
    if (f.symlink && p is LiveTerminalSession) {
      run(_openSymlink(f));
      return;
    }
    if (f.folder) {
      navigate('${p.path == '/' ? '' : p.path}/${f.name}');
    } else {
      if (!m.isMock) {
        final opener = widget.onOpenFile;
        if (opener != null) {
          run(opener(context, p, f));
        } else {
          notice(context, '当前入口未配置文件打开处理器');
        }
        return;
      }
      showAppDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          scrollable: true,
          title: Text(f.name),
          content: const SizedBox(
            width: 380,
            child: SelectableText(
              '模拟文件预览\n\n本阶段不下载或打开真实文件。\n正式远端编辑与系统关联程序将在业务集成阶段接入。',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    }
  }

  Future<void> searchFiles() async {
    final action = widget.onSearchFiles;
    if (action == null) return;
    final source = p, generation = p.connectionGeneration;
    final result = await action(context, source);
    if (result == null ||
        !mounted ||
        !identical(source, p) ||
        source.connectionGeneration != generation) {
      return;
    }
    final directory = result.folder
        ? result.id
        : result.id.substring(0, result.id.lastIndexOf('/'));
    if (!await _navigateDirectory(directory.isEmpty ? '/' : directory)) return;
    if (!mounted ||
        !identical(source, p) ||
        source.connectionGeneration != generation) {
      return;
    }
    _shownPath = source.path;
    _shownGeneration = generation;
    _path.text = source.path;
    setState(() {
      _filter.clear();
      selected.clear();
      editing = null;
      if (!result.folder) {
        hidden = hidden || result.name.startsWith('.');
        if (source.files.any((f) => f.id == result.id)) {
          selected.add(result.id);
          anchor = result.id;
        }
      }
    });
    _focus.requestFocus();
    if (!result.folder) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !identical(source, p) ||
            source.connectionGeneration != generation ||
            !selected.contains(result.id) ||
            !_vertical.hasClients) {
          return;
        }
        final index = visible.indexWhere((f) => f.id == result.id);
        if (index < 0) return;
        _vertical.jumpTo(
          ((index + 1) * (compact ? 28.0 : 33.0)).clamp(
            0,
            _vertical.position.maxScrollExtent,
          ),
        );
        if (_horizontal.hasClients) _horizontal.jumpTo(0);
      });
    }
  }

  Future<void> upload() async {
    final target = p;
    final generation = p.connectionGeneration;
    final directory = target.path;
    final folder = await showAppDialog<bool>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('上传到当前 SFTP 目录'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('选择文件（可多选）'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('选择文件夹（一个顶层任务）'),
          ),
        ],
      ),
    );
    if (folder == null || !mounted) return;
    final paths = folder
        ? [if (await picker.getDirectoryPath() case final String path) path]
        : (await picker.openFiles()).map((f) => f.path).toList();
    final requests = paths
        .map((local) {
          final name = File(local).uri.pathSegments
              .where((s) => s.isNotEmpty)
              .last;
          return LocalTransferRequest(local, pathOf(directory, name));
        })
        .toList(growable: false);
    await m.submitFileTransfers(
      target,
      requests,
      generation: generation,
      upload: true,
    );
  }

  /// Whether a remote file clipboard exists (live: the model's; mock: this
  /// panel's). Drives the action bar's 粘贴 button.
  bool get _hasFileClipboard => m.isMock
      ? clipboard.isNotEmpty
      : m.remoteFileClipboardDescription != null;

  /// Same-host move (the action bar's 移动): pick a folder of the connected
  /// host — the picker starts at its root — and rename/copy+delete there
  /// through the remote file clipboard, which is what 粘贴 into another
  /// directory of the same host does. Nothing crosses hosts.
  Future<void> _moveWithinHost(List<DemoFile> files) async {
    if (files.isEmpty || _disconnected) return;
    final origin = p;
    final request = _menuRequest;
    final liveModel = m;
    final liveSource = origin;
    final live =
        liveModel is LiveWorkbenchModel && liveSource is LiveTerminalSession;
    final target = await showRemoteMoveTarget(
      context,
      hostLabel: origin.host.name,
      count: files.length,
      listFolders: live
          ? (path) => liveModel.peekDirectory(liveSource, path)
          : (path) async => origin.directories.putIfAbsent(
              path,
              () => [
                for (final name in ['documents', 'tmp', 'backup'])
                  DemoFile('$path/$name', name, folder: true, kind: '文件夹'),
              ],
            ),
    );
    if (target == null || !mounted) return;
    if (target == origin.path) {
      notice(context, '目标与当前目录相同，未移动');
      return;
    }
    if (request != _menuRequest ||
        !identical(p, origin) ||
        _disconnected ||
        !p.files.toSet().containsAll(files)) {
      notice(context, '目录或会话已切换，请重新选择；未执行移动', level: AppNoticeLevel.warning);
      return;
    }
    if (live) {
      final model = liveModel, source = liveSource;
      model.copyRemoteFileClipboard(source, files, cut: true);
      try {
        final ids = await model.pasteRemoteFileClipboard(
          source,
          target,
          source.connectionGeneration,
          allowMemoryRelay: true,
          allowDirect: true,
          expectedClipboardRevision: model.remoteFileClipboardRevision,
        );
        if (mounted) {
          notice(
            context,
            ids.isEmpty
                ? '远端移动已完成：${origin.host.name} › $target'
                : '已加入 ${ids.length} 个移动任务 → ${origin.host.name} › $target',
            level: AppNoticeLevel.success,
          );
        }
      } catch (error) {
        if (mounted) {
          notice(context, '移动未全部入队：$error', level: AppNoticeLevel.warning);
        }
      }
      return;
    }
    final destination = origin.directories.putIfAbsent(target, () => []);
    for (final f in files) {
      destination.add(
        DemoFile(
          m.nextId(),
          f.name,
          folder: f.folder,
          kind: f.kind,
          size: f.size,
        ),
      );
    }
    origin.files.removeWhere(files.contains);
    m.changed();
    notice(context, '模拟移动到 $target；没有真实文件操作');
  }

  /// "下载到本地文件" / "发送到本地文件": the selection downloads into the
  /// app's own storage (本地文件 › 应用内部存储) through the usual transfer
  /// queue — no folder picker, nothing shared-storage related to grant.
  Future<void> _downloadToLocalFiles(List<DemoFile> files) async {
    if (files.isEmpty || _disconnected) return;
    final target = p;
    final generation = p.connectionGeneration;
    final directory = await m.localStore.downloadDirectory();
    for (final file in files) {
      if (file.name.isEmpty ||
          file.name == '.' ||
          file.name == '..' ||
          file.name.contains('/') ||
          file.name.contains('\u0000')) {
        throw StateError('远端文件名不能安全映射到本地，请先在远端重命名');
      }
    }
    final requests = files
        .map(
          (file) => LocalTransferRequest(
            '$directory${Platform.pathSeparator}${file.name}',
            file.id,
          ),
        )
        .toList(growable: false);
    await m.submitFileTransfers(
      target,
      requests,
      generation: generation,
      upload: false,
    );
    if (mounted) {
      notice(context, '已加入 ${requests.length} 个下载任务 → 本地文件 › 应用内部存储');
    }
  }

  /// "下载至本地面板当前目录" (desktop context menu): the selection downloads
  /// into the directory the 本地文件 panel shows now through the usual
  /// transfer queue (see [downloadToLocalPanel], which the icon rail's drop
  /// target and the local panel's 粘贴 share).
  Future<void> _downloadToLocalPanel(List<DemoFile> files) =>
      downloadToLocalPanel(context, m, p, files, touch: _touch);

  Future<void> download(List<DemoFile> files) async {
    if (files.isEmpty) return;
    final target = p;
    final generation = p.connectionGeneration;
    final selected = List<DemoFile>.unmodifiable(files);
    final String? directory;
    if (_touch) {
      // Android: the system picker has no directory chooser, so the
      // built-in 本地文件 list picks the save location.
      final chosen = await showLocalDirectoryPicker(context, model: m);
      if (chosen == null || !mounted) return;
      directory = chosen.path;
      if (directory == null) {
        notice(context, '所选位置无法直接保存文件', level: AppNoticeLevel.warning);
        return;
      }
    } else {
      directory = await picker.getDirectoryPath();
      if (directory == null || !mounted) return;
    }
    for (final file in selected) {
      if (file.name.isEmpty ||
          file.name == '.' ||
          file.name == '..' ||
          file.name.contains('/') ||
          file.name.contains('\u0000') ||
          (Platform.isWindows &&
              (RegExp(r'[\\<>:"|?*]').hasMatch(file.name) ||
                  file.name.endsWith('.') ||
                  file.name.endsWith(' ')))) {
        throw StateError('远端文件名不能安全映射到本地，请先在远端重命名');
      }
    }
    if (m.isMock) {
      for (final file in selected) {
        m.addTransfer(file.name, upload: false, folder: file.folder);
      }
      if (_touch) {
        showTouchNotice(context, '已加入模拟下载队列 → $directory');
      } else {
        notice(context, '已加入模拟下载队列 → $directory');
      }
      return;
    }
    await m.submitFileTransfers(
      target,
      selected
          .map(
            (file) => LocalTransferRequest(
              '$directory${Platform.pathSeparator}${file.name}',
              file.id,
            ),
          )
          .toList(growable: false),
      generation: generation,
      upload: false,
    );
  }

  /// Desk-themed panel style shared by the file menu and its cascades.
  MenuStyle _panelMenuStyle(BuildContext context) => panelMenuStyle(context);

  /// Compact desktop-menu item: 34px rows, subtle hover, dimmed disabled.
  ButtonStyle _menuItemStyle(BuildContext context) =>
      panelMenuItemStyle(context);

  /// Non-editing name cell: gutter, icon, ellipsized name.
  Widget _nameCell(BuildContext context, DemoFile f, double width) => SizedBox(
    width: width,
    child: Row(
      children: [
        const SizedBox(width: 10),
        _fileIcon(context, f),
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

  /// Editing name cell: the bordered editor starts exactly where the name
  /// text began (after the icon gutter) and fills the rest of the name
  /// column, so no other column moves and the horizontal scroll offset is
  /// untouched. The border is never clipped by the viewport because it
  /// lives inside the scrolled cell; overflowing text scrolls inside the
  /// field itself, like Windows Explorer.
  Widget _nameEditorCell(BuildContext context, DemoFile f, double width) =>
      SizedBox(
        key: ValueKey('name-editor-cell-${f.id}'),
        width: width,
        child: Row(
          children: [
            const SizedBox(width: 10),
            _fileIcon(context, f),
            const SizedBox(width: 8),
            Expanded(
              child: Focus(
                onKeyEvent: (_, e) {
                  if (e is KeyDownEvent &&
                      e.logicalKey == LogicalKeyboardKey.escape) {
                    setState(() {
                      editing = null;
                      renameError = null;
                    });
                    _focus.requestFocus();
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  // Clicking anywhere inside the box keeps editing.
                  onTap: () => _renameFocus.requestFocus(),
                  child: DecoratedBox(
                    key: const ValueKey('inline-rename'),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.surface,
                      border: Border.all(
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      borderRadius: BorderRadius.circular(4),
                    ),
                    // A true SINGLE-LINE field (round-11): maxLines/minLines
                    // pinned to 1 — with expands the null maxLines wrapped
                    // long names to a second line that overflowed the
                    // border and pushed the visible line off-center. The
                    // field now sizes itself to one line and Center aligns
                    // it on the row midline; long input scrolls inside the
                    // field (RenderEditable keeps the caret visible) instead
                    // of wrapping. A translucent selection color replaces
                    // the opaque default that read as a stray dark
                    // rectangle behind the name.
                    child: DefaultSelectionStyle(
                      selectionColor: Theme.of(context).colorScheme.primary
                          .withValues(alpha: 0.35),
                      cursorColor: Theme.of(context).colorScheme.primary,
                      child: Center(
                        child: TextField(
                          key: const ValueKey('inline-rename-field'),
                          controller: _rename,
                          focusNode: _renameFocus,
                          autofocus: true,
                          maxLines: 1,
                          minLines: 1,
                          // No forced line height: the CJK fallback metrics
                          // on Windows differ from the test fonts; natural
                          // metrics keep the glyphs optically centered
                          // across DPI and font fallbacks.
                          style: TextStyle(fontSize: _nameSize),
                          decoration: const InputDecoration(
                            isDense: true,
                            isCollapsed: true,
                            contentPadding: EdgeInsets.symmetric(horizontal: 8),
                            border: InputBorder.none,
                            focusedBorder: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            filled: false,
                          ),
                          onEditingComplete: () {},
                          onSubmitted: (_) => commitRename(),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 7),
          ],
        ),
      );

  /// Metadata cell shared by both row states, dispatched by stable id.
  Widget _metaCell(BuildContext context, DemoFile f, String id, double width) {
    final text = switch (id) {
      'modified' => f.modified,
      'size' => f.folder ? '—' : f.size,
      'kind' => f.kind,
      'permissions' => permissionString(
        f.permissions,
        folder: f.folder,
        symlink: f.symlink,
      ),
      'owner' => f.owner ?? '—',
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

  /// Header cell: click sorts by the column's canonical index; dragging the
  /// label reorders columns (the resize grip stays a separate target). The
  /// touch shell has its own cell (see _touchHeaderCell): the drag-to-reorder
  /// of the desktop stays off that path — the 显示与排列列 dialog reorders.
  Widget _headerCell(BuildContext context, String id) {
    final index = _sortIndexOf(id);
    if (_touch) return _touchHeaderCell(context, id, index);
    return DragTarget<String>(
      onWillAcceptWithDetails: (details) => details.data != id,
      onAcceptWithDetails: (details) {
        setState(() {
          final from = _columnOrder.indexOf(details.data);
          final to = _columnOrder.indexOf(id);
          if (from >= 0 && to >= 0) {
            _columnOrder.removeAt(from);
            _columnOrder.insert(to, details.data);
          }
        });
        _rememberColumns();
      },
      builder: (context, candidate, _) => Draggable<String>(
        data: id,
        feedback: Text(
          _columnLabels[id] ?? id,
          style: TextStyle(
            fontSize: _metaSize,
            color: Theme.of(context).colorScheme.primary,
          ),
        ),
        dragAnchorStrategy: pointerDragAnchorStrategy,
        child: InkWell(
          onTap: () {
            setState(() {
              ascending = sortColumn == index ? !ascending : true;
              sortColumn = index;
              _newEntryTail = null;
            });
            if (!m.isMock) m.rememberSort(p.host.id, index, ascending);
          },
          child: Padding(
            padding: const EdgeInsets.only(left: 10),
            child: Text(
              '${_columnLabels[id] ?? id}${sortColumn == index ? (ascending ? '  ↑' : '  ↓') : ''}',
              style: TextStyle(
                fontSize: _metaSize,
                color: Theme.of(context).hintColor,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Static-file icon shared by the name cell so the edit swap keeps the
  /// glyph position identical (folder/kind precedence follows metadata).
  Widget _fileIcon(BuildContext context, DemoFile f) =>
      fileKindIconWidget(context, f);

  void beginRename() {
    if (selected.length != 1) return;
    final f = p.files.firstWhere((f) => f.id == selected.first);
    _rename.text = f.name;
    final dot = f.name.lastIndexOf('.');
    _rename.selection = TextSelection(
      baseOffset: 0,
      extentOffset: !f.folder && dot > 0 ? dot : f.name.length,
    );
    setState(() {
      editing = f.id;
      renameError = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && editing == f.id) {
        // Touch shell: the row may be partly outside the viewport once the
        // selection bar above the list goes away; keep it in view before
        // the keyboard takes the lower part.
        _revealRenameRow();
        _renameFocus.requestFocus();
      }
    });
  }

  Future<void> commitRename() async {
    if (_renameBusy) return;
    final name = _rename.text;
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.contains('/') ||
        name.contains('\u0000') ||
        p.files.any((f) => f.id != editing && f.name == name)) {
      setState(() => renameError = '名称无效或已存在');
      return;
    }
    final model = m, source = p;
    final generation = source.connectionGeneration;
    final native = source is LiveTerminalSession ? source.controller.id : null;
    final directory = source.path, originalEditing = editing;
    final file = source.files.firstWhere((f) => f.id == originalEditing);
    bool current() =>
        _sameSource(model, source, generation, native) &&
        source.path == directory &&
        editing == originalEditing;
    setState(() => _renameBusy = true);
    try {
      await model.renameRemote(source, file, name);
      if (!current()) return;
      setState(() {
        editing = null;
        renameError = null;
        selected.clear();
      });
      _focus.requestFocus();
    } catch (error) {
      if (current()) setState(() => renameError = '重命名失败：$error');
    } finally {
      if (mounted) setState(() => _renameBusy = false);
    }
  }

  Future<void> delete() async {
    if (_deleteBusy) {
      // Never a silent no-op on a destructive entry: the previous batch is
      // still running and this one was not started.
      notice(context, '上一批删除仍在进行，请稍候', level: AppNoticeLevel.warning);
      return;
    }
    final files = p.files.where((f) => selected.contains(f.id)).toList();
    if (files.isEmpty) {
      notice(context, '没有可删除的选中项', level: AppNoticeLevel.warning);
      return;
    }
    final recursive = files.any((f) => f.folder);
    // Enter confirms: the accept button owns the focus. Escape and 取消 still
    // decline, so nothing is deleted by a key the user did not mean.
    final confirmed =
        await confirm(
          context,
          recursive || files.length > 1
              ? '确认永久删除 ${files.length} 个项目？'
              : '删除“${files.first.name}”？',
          m.isMock
              ? '模拟目录：${p.path}\n${files.map((f) => f.name).join('、')}\n${recursive ? '包含文件夹及内部内容；正式操作不会移入回收站。' : '正式操作不会移入回收站。'}\n本次只删除模拟数据。'
              : '远端目录：${p.path}\n${files.map((f) => f.name).join('、')}\n${recursive ? '将递归删除所选目录内的内容，不跟随符号链接。' : ''}此操作不可撤销，不会移入回收站。部分文件可能因权限或名称无法删除，完成后会列出明细。',
          accept: '删除',
          danger: true,
          autofocusAccept: true,
        ) &&
        mounted;
    if (!confirmed) return;
    setState(() => _deleteBusy = true);
    try {
      await _deleteCycle(files.map((f) => f.id).toList());
    } catch (error) {
      _reportDeleteFailure(error);
    } finally {
      // Always released: a refused, failed, superseded or finished batch must
      // never leave the delete entry points disabled for the next selection.
      if (mounted) setState(() => _deleteBusy = false);
    }
  }

  /// One delete cycle: one batched attempt, selection cleanup, outcome
  /// notices and the on-demand failure dialog. Retry re-enters with exactly
  /// the failed paths. A session/directory change before the first attempt is
  /// the "nothing executed" state; after that, outcomes still surface.
  Future<void> _deleteCycle(List<String> paths) async {
    final model = m, source = p;
    final generation = source.connectionGeneration;
    final native = source is LiveTerminalSession ? source.controller.id : null;
    final directory = source.path;
    if (!_sameSource(model, source, generation, native) ||
        source.path != directory) {
      // Confirmed but nothing ran: that must be visible, not a quiet line.
      _reportDeleteNotice('会话已变化，未删除任何文件', AppNoticeLevel.warning);
      return;
    }
    RemoteDeleteResult result;
    try {
      result = await model.deleteRemotePaths(source, paths);
    } catch (error, stack) {
      AppRunLog.instance.event(
        AppLogEvent.fileDeleteFailed,
        terminal: native,
        generation: generation,
        count: paths.length,
        error: error,
        stack: stack,
        fields: {'kind': 'remote', 'result': 'refused'},
      );
      _reportDeleteFailure(error);
      return;
    }
    // Count the user's selection, not the flattened entries: a folder that
    // went with everything below it is one item, exactly as the dialog
    // offered it. Its root RMDIR only succeeds once the tree is gone, so a
    // root missing from `succeeded` is an item that did not go.
    final deleted = paths.where(result.succeeded.contains).toList();
    final failedItems = paths.length - deleted.length;
    // A delete that fell back to the per-entry SFTP walk is a visible
    // notice, not silence: it is the slow path the user just waited on.
    final fallback = result.notice;
    AppRunLog.instance.event(
      AppLogEvent.fileDelete,
      terminal: native,
      generation: generation,
      count: paths.length,
      fields: {
        'kind': 'remote',
        'succeeded': deleted.length,
        'failed': paths.length - deleted.length,
        'result': failedItems == 0 ? 'ok' : 'partial',
        'reason': result.failed.isEmpty ? '' : _failureClasses(result.failed),
        'method': result.method,
      },
    );
    if (!_sameSource(model, source, generation, native) ||
        source.path != directory) {
      // The batch ran but this view moved on, so its listing is not the one
      // that changed; the outcome must still reach the user, on the channel
      // the new view shows as well. Never a silent "nothing happened".
      if (failedItems == 0) {
        _reportDeleteNotice(
          fallback == null
              ? '已删除 ${deleted.length} 项'
              : '已删除 ${deleted.length} 项（$fallback）',
          fallback == null ? AppNoticeLevel.success : AppNoticeLevel.warning,
          popup: true,
        );
      } else {
        _reportDeleteNotice(
          '删除了 ${deleted.length} 项，$failedItems 项失败',
          AppNoticeLevel.warning,
        );
      }
      return;
    }
    if (mounted) {
      setState(() => selected.removeAll(result.succeeded.toSet()));
    }
    if (failedItems == 0) {
      _reportDeleteNotice(
        fallback == null
            ? '已删除 ${deleted.length} 项'
            : '已删除 ${deleted.length} 项（$fallback）',
        fallback == null ? AppNoticeLevel.success : AppNoticeLevel.warning,
        popup: true,
      );
      return;
    }
    _reportPartialDelete(deleted.length, failedItems, result.failed, fallback);
  }

  /// Fixed failure classes and their counts (never paths or server text).
  static String _failureClasses(List<RemoteDeleteFailure> failures) {
    final counts = <String, int>{};
    for (final failure in failures) {
      // The native reason codes are fixed words; anything else collapses
      // to one class rather than reaching the log.
      final code = RegExp(r'^[A-Za-z]{1,32}$').hasMatch(failure.reasonCode)
          ? failure.reasonCode
          : 'Other';
      counts.update(code, (n) => n + 1, ifAbsent: () => 1);
    }
    final classes = counts.keys.toList()..sort();
    return classes.map((code) => '$code:${counts[code]}').join(',');
  }

  /// Outcome feedback must survive the panel being unmounted mid-delete; the
  /// process-wide quiet channel is the only sink that needs no context.
  void _reportDeleteNotice(
    String message,
    AppNoticeLevel level, {
    bool popup = false,
  }) {
    if (mounted) {
      notice(context, message, level: level, popup: popup);
    } else {
      quietNoticeNotifier.value = QuietNotice(
        message,
        level,
        DateTime.now(),
        null,
      );
    }
  }

  void _reportDeleteFailure(Object error) {
    final text = appMessage(error);
    if (text.contains('未执行')) {
      // Generation drift means nothing was deleted; that must be visible, not
      // a quiet status-bar line the user reads as "the delete just did
      // nothing" after confirming the dialog.
      _reportDeleteNotice('会话已变化，未删除任何文件', AppNoticeLevel.warning);
    } else {
      _reportDeleteNotice('删除未全部完成：$text', AppNoticeLevel.warning);
    }
  }

  /// Partial completion: one warning notice plus a 查看明细 action opening the
  /// per-path failure dialog with its retry button. Counts are the selected
  /// items; the dialog lists every refused path below them. A slow-path
  /// fallback is appended so the user knows why the batch took long.
  void _reportPartialDelete(
    int deleted,
    int failedItems,
    List<RemoteDeleteFailure> failures, [
    String? fallback,
  ]) {
    _deleteFailures = List.unmodifiable(failures);
    final message =
        '删除了 $deleted 项，$failedItems 项失败${fallback == null ? '' : '（$fallback）'}';
    if (mounted) {
      showAppNotice(
        context,
        message,
        level: AppNoticeLevel.warning,
        action: SnackBarAction(
          label: '查看明细',
          onPressed: _openDeleteFailuresDialog,
        ),
      );
    } else {
      quietNoticeNotifier.value = QuietNotice(
        message,
        AppNoticeLevel.warning,
        DateTime.now(),
        null,
      );
    }
  }

  Future<void> _retryDeleteFailures() async {
    if (_deleteBusy) return;
    final paths = _deleteFailures.map((failure) => failure.path).toList();
    _deleteFailures = const [];
    if (paths.isEmpty) return;
    setState(() => _deleteBusy = true);
    try {
      await _deleteCycle(paths);
    } finally {
      if (mounted) setState(() => _deleteBusy = false);
    }
  }

  /// Opens the per-path failure list; 重试失败项 reruns the batch for exactly
  /// the listed paths (they keep their selection highlight in the meantime).
  Future<void> _openDeleteFailuresDialog() async {
    if (_deleteBusy) return;
    final failures = _deleteFailures;
    if (failures.isEmpty) return;
    await showAppDialog<void>(
      context: context,
      builder: (dialogContext) => RemoteDeleteFailuresDialog(
        failures: failures,
        onRetry: () {
          Navigator.of(dialogContext).pop();
          unawaited(_retryDeleteFailures());
        },
      ),
    );
    if (!mounted) _deleteFailures = const [];
  }

  void _openFileMenuAt(Offset globalPosition, DemoFile file) {
    _menuFile = file;
    final box = _fileMenuAnchor.currentContext?.findRenderObject();
    if (box is RenderBox && mounted) {
      _fileMenu.open(position: box.globalToLocal(globalPosition));
    }
  }

  /// The one selected row when exactly one is selected (the menu's
  /// single-entry items follow it), else null.
  DemoFile? get _singleSelectedFile {
    final chosen = p.files.where((f) => selected.contains(f.id)).toList();
    return chosen.length == 1 ? chosen.first : null;
  }

  List<Widget> _buildFileMenuChildren() => [
    // Compact icon toolbar (the pre-round-7 layout): copy/cut/paste/rename/
    // delete as one horizontal row, restored on top of the MenuAnchor menu.
    Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Tool(Icons.copy, '复制', () => _dispatchFileAction('copy')),
          Tool(Icons.content_cut, '剪切', () => _dispatchFileAction('cut')),
          Tool(Icons.content_paste, '粘贴', () => _dispatchFileAction('paste')),
          Tool(
            Icons.drive_file_rename_outline,
            '重命名',
            () => _dispatchFileAction('rename'),
          ),
          Tool(
            Icons.delete_outline,
            _deleteBusy ? '正在删除…' : '删除',
            _deleteBusy ? null : () => _dispatchFileAction('delete'),
          ),
        ],
      ),
    ),
    const Divider(height: 8),
    MenuItemButton(
      style: _menuItemStyle(context),
      onPressed: () => _dispatchFileAction('open'),
      child: const Text('打开'),
    ),
    // Touch shell: pick the system "打开方式" by type. The file downloads
    // like a preview and opens with the handlers of the chosen MIME group.
    // Enablement follows the single selected row (read when the menu is
    // built); the entry itself is resolved again at dispatch time.
    if (_touch)
      SubmenuButton(
        style: _menuItemStyle(context),
        key: const ValueKey('file-menu-open-as'),
        menuChildren: [
          for (final (value, label) in const [
            ('text', '文本文件'),
            ('media', '音视频文件'),
            ('package', '安装包'),
            ('other', '其他'),
          ])
            MenuItemButton(
              key: ValueKey('open-as-$value'),
              style: _menuItemStyle(context),
              onPressed: switch (_singleSelectedFile) {
                final DemoFile single when !single.folder && !single.symlink =>
                  () => _dispatchFileAction('open-as:$value'),
                _ => null,
              },
              child: Text(label),
            ),
        ],
        child: const Text('打开为'),
      ),
    MenuItemButton(
      style: _menuItemStyle(context),
      onPressed: () => _dispatchFileAction('download'),
      child: const Text('下载'),
    ),
    // Desktop: into the directory the 本地文件 panel shows, no picker (see
    // _downloadToLocalPanel). The touch shell keeps 发送到本地文件 below.
    if (!_touch)
      MenuItemButton(
        style: _menuItemStyle(context),
        key: const ValueKey('file-menu-download-local-current'),
        onPressed: () => _dispatchFileAction('download-local-current'),
        child: const Text('下载至本地面板当前目录'),
      ),
    if (_touch)
      MenuItemButton(
        style: _menuItemStyle(context),
        key: const ValueKey('file-menu-send-local'),
        onPressed: () => _dispatchFileAction('download-local'),
        child: const Text('发送到本地文件'),
      ),
    // Touch shell: the same-host move (a folder picker) lives here; the
    // toolbar row keeps the quick actions only.
    if (_touch)
      MenuItemButton(
        style: _menuItemStyle(context),
        key: const ValueKey('file-menu-move-local'),
        onPressed: () => _dispatchFileAction('move-local'),
        child: const Text('移动到本主机的其他目录…'),
      ),
    if (widget.onEditFile != null)
      MenuItemButton(
        style: _menuItemStyle(context),
        onPressed: () => _dispatchFileAction('edit'),
        child: const Text('使用内置编辑器编辑'),
      ),
    if (widget.onEditFileWithEncoding != null)
      MenuItemButton(
        style: _menuItemStyle(context),
        onPressed: () => _dispatchFileAction('edit-encoding'),
        child: const Text('按指定编码编辑…'),
      ),
    for (final move in [false, true])
      SubmenuButton(
        style: _menuItemStyle(context),
        menuChildren: [
          for (final target in _remoteCopyTargets())
            MenuItemButton(
              onPressed: () => _dispatchFileAction(
                '${move ? 'move' : 'copy'}-target:${target.$4}',
              ),
              child: Text('${target.$1.host.name} · ${target.$3}'),
            ),
          if (_remoteCopyTargets().isEmpty)
            MenuItemButton(
              style: _menuItemStyle(context),
              onPressed: null,
              child: const Text('没有其他已连接主机'),
            ),
        ],
        child: Text(move ? '移动到' : '复制到'),
      ),
    MenuItemButton(
      style: _menuItemStyle(context),
      onPressed: () => _dispatchFileAction('name'),
      child: const Text('复制文件/文件夹名'),
    ),
    MenuItemButton(
      style: _menuItemStyle(context),
      onPressed: () => _dispatchFileAction('path'),
      child: const Text('复制路径'),
    ),
    MenuItemButton(
      style: _menuItemStyle(context),
      onPressed: () => _dispatchFileAction('send-name'),
      child: const Text('发送文件/文件夹名至终端'),
    ),
    MenuItemButton(
      style: _menuItemStyle(context),
      onPressed: () => _dispatchFileAction('send'),
      child: const Text('发送路径至终端'),
    ),
    MenuItemButton(
      style: _menuItemStyle(context),
      onPressed: () => _dispatchFileAction('properties'),
      child: const Text('属性'),
    ),
  ];

  /// (session, generation, path, index) of other connected sessions.
  List<(TerminalSession, int, String, int)> _remoteCopyTargets() {
    final origin = p;
    final result = <(TerminalSession, int, String, int)>[];
    for (final item in m.sessions) {
      if (identical(item, origin) ||
          item.disconnected ||
          (item is LiveTerminalSession && !item.controller.connected)) {
        continue;
      }
      result.add((item, item.connectionGeneration, item.path, result.length));
    }
    return result;
  }

  Future<void> _dispatchFileAction(String action) async {
    _fileMenu.close();
    // Re-validate freshness at dispatch time, exactly like the old
    // post-showMenu guard.
    try {
      await menuDispatch(action, file: _menuFile);
    } finally {
      // The 更多 bar menu: an action closes multi-select like the bar's own
      // buttons do (rename keeps the row for the inline editor).
      if (_touch && _touchMultiSelect && action != 'rename' && mounted) {
        _touchCancelSelection();
      }
    }
  }

  /// Opens the shared MenuAnchor file menu at [position] for [file]; the
  /// cascade (复制到/移动到) uses the framework's own menu machinery, so the
  /// parent stays open, the child flips by screen space, and hover works.
  Future<void> _openFileMenu(Offset position, DemoFile file) async {
    final request = ++_menuRequest;
    final origin = p;
    final generation = origin.connectionGeneration;
    final directory = origin.path;
    if (!selected.contains(file.id)) {
      selected
        ..clear()
        ..add(file.id);
      setState(() {});
    }
    final frozenSelection = Set<String>.of(selected);
    final files = origin.files
        .where((f) => frozenSelection.contains(f.id))
        .toList(growable: false);
    final paths = List<String>.unmodifiable(
      files.map((f) => pathOf(directory, f.name)),
    );
    if (files.isEmpty || files.length != frozenSelection.length) {
      notice(context, '文件列表已改变，请重新选择', level: AppNoticeLevel.warning);
      return;
    }
    bool current() =>
        mounted &&
        !m.isClosing &&
        request == _menuRequest &&
        identical(p, origin) &&
        p.connectionGeneration == generation &&
        p.path == directory &&
        selected.length == frozenSelection.length &&
        selected.every(frozenSelection.contains) &&
        files.asMap().entries.every(
          (entry) => pathOf(directory, entry.value.name) == paths[entry.key],
        );
    if (!mounted || !current()) return;
    _openFileMenuAt(position, file);
  }

  /// Executes one menu action against the live state; every entry re-validates
  /// freshness exactly like the old post-showMenu guard did.
  Future<void> menuDispatch(String action, {DemoFile? file}) async {
    final request = _menuRequest;
    final origin = p;
    final generation = origin.connectionGeneration;
    final directory = origin.path;
    final frozenSelection = Set<String>.of(selected);
    final files = origin.files
        .where((f) => frozenSelection.contains(f.id))
        .toList(growable: false);
    final paths = List<String>.unmodifiable(
      files.map((f) => pathOf(directory, f.name)),
    );
    file ??= files.isNotEmpty ? files.first : null;
    final targets = [
      for (final target in _remoteCopyTargets())
        (target.$1, target.$2, target.$3),
    ];
    bool current() =>
        mounted &&
        !m.isClosing &&
        request == _menuRequest &&
        identical(p, origin) &&
        p.connectionGeneration == generation &&
        p.path == directory &&
        selected.length == frozenSelection.length &&
        selected.every(frozenSelection.contains) &&
        files.asMap().entries.every(
          (entry) => pathOf(directory, entry.value.name) == paths[entry.key],
        );
    if (!current()) {
      notice(
        context,
        '目录或会话已切换，请重新打开菜单；未执行文件操作',
        level: AppNoticeLevel.warning,
      );
      return;
    }
    if ((action.startsWith('copy-target:') ||
        action.startsWith('move-target:'))) {
      final target = targets[int.parse(action.split(':').last)];
      if (target.$1.connectionGeneration != target.$2 ||
          target.$1.path != target.$3 ||
          target.$1.disconnected) {
        notice(context, '目标会话或目录已改变，请重新选择', level: AppNoticeLevel.warning);
        return;
      }
      final moving = action.startsWith('move-');
      if (m is LiveWorkbenchModel &&
          origin is LiveTerminalSession &&
          target.$1 is LiveTerminalSession) {
        if (moving &&
            !await confirm(
              context,
              '移动到 ${target.$1.host.name}？',
              '目标：${target.$3}\n复制确认后才删除来源；失败可能保留部分副本。',
              accept: '确认移动',
              danger: true,
            )) {
          return;
        }
        if (!current()) return;
        final live = m as LiveWorkbenchModel;
        final selection = live.prepareRemoteFileSelection(
          origin,
          files,
          cut: moving,
        );
        final fixedTarget = RemoteDestinationTarget(
          target.$1 as LiveTerminalSession,
          directory: target.$3,
        );
        try {
          final ids = await live.enqueueRemoteFileSelection(
            selection,
            target.$1,
            target.$3,
            target.$2,
            allowMemoryRelay: false,
            allowDirect: true,
          );
          if (mounted) {
            notice(
              context,
              moving || ids.length > 1
                  ? '已加入 ${ids.length} 个${moving ? '移动' : '复制'}任务'
                  : '已加入 1 个复制任务（合并 ${files.length} 项）',
              level: AppNoticeLevel.success,
            );
          }
        } on RemoteFileSubmissionFailure catch (error) {
          if (!mounted) return;
          // A batch copy is all-or-nothing, so its failure keeps the whole
          // frozen selection here; per-file moves may leave a true remainder.
          await showAppDialog<void>(
            context: context,
            barrierDismissible: false,
            builder: (_) => RemoteDestinationDialog(
              model: live,
              selection: error.remaining,
              targets: [fixedTarget],
              initialError: appMessage(error.cause),
              alreadyAccepted: error.acceptedIds.length,
            ),
          );
        }
      } else {
        for (final f in files) {
          target.$1.files.add(
            DemoFile(
              m.nextId(),
              f.name,
              folder: f.folder,
              kind: f.kind,
              size: f.size,
            ),
          );
        }
        if (moving) origin.files.removeWhere(files.contains);
        m.changed();
        notice(context, '模拟操作；没有执行真实文件传输');
      }
      return;
    }
    final row = file;
    if (action.startsWith('open-as:')) {
      // "打开为": the preview download, then the system handlers of the
      // chosen MIME group (never the built-in editor).
      final openerAs = widget.onOpenFileAs;
      final choice = action.substring('open-as:'.length);
      final mimes = row == null ? const <String>[] : openAsMimes(choice, row);
      if (openerAs != null && row != null && !row.folder) {
        run(openerAs(context, origin, row, mimes));
      } else {
        notice(context, '模拟：将 ${row?.name ?? ''} 作为 $mimes 打开；未下载');
      }
      return;
    }
    switch (action) {
      case 'open':
        if (row != null) open(row);
      case 'move-local':
        await _moveWithinHost(files);
      case 'download-local':
        await _downloadToLocalFiles(files);
      case 'download-local-current':
        await _downloadToLocalPanel(files);
      case 'edit':
        final editor = widget.onEditFile;
        if (editor != null && row != null) run(editor(context, p, row));
      case 'edit-encoding':
        final editor = widget.onEditFileWithEncoding;
        if (editor != null && row != null) run(editor(context, p, row));
      case 'copy-to':
      case 'move-to':
        final transfer = widget.onTransferTo;
        if (transfer != null) {
          run(transfer(context, origin, files, action == 'move-to'));
        }
      case 'rename':
        beginRename();
      case 'delete':
        await delete();
      case 'copy':
      case 'cut':
        final copied =
            '已${action == 'cut' ? '剪切' : '复制'} ${files.length} 项，可粘贴';
        // The 本地文件 panel's 粘贴 takes these as a download (desktop): the
        // row model frozen with the session, so the two panels share one
        // clipboard — the last copy wins.
        if (!_touch) {
          m.localStore.setRemoteClipboard(
            RemotePanelClipboard(
              sessionId: p.id,
              sourcePath: p.path,
              generation: p.connectionGeneration,
              files: files,
            ),
          );
        }
        if (!m.isMock) {
          try {
            m.copyRemoteFileClipboard(p, files, cut: action == 'cut');
            if (_touch) {
              showTouchNotice(context, copied);
            } else {
              notice(
                context,
                '文件剪贴板：${m.remoteFileClipboardDescription}；粘贴前不会读取正文',
              );
            }
          } catch (error) {
            notice(context, '文件选择失败：$error', level: AppNoticeLevel.error);
          }
          break;
        }
        clipboard = List.of(files);
        cut = action == 'cut';
        if (_touch) {
          showTouchNotice(context, '$copied（模拟剪贴板）');
        } else {
          notice(context, '模拟文件剪贴板：${files.length} 项；未使用系统文件剪贴板');
        }
      case 'paste':
        await pasteClipboard();
      case 'download':
        // Desktop: the system folder picker. Android: the built-in
        // 本地文件 list picks the save location (see download).
        await download(files);
      case 'name':
        await Clipboard.setData(
          ClipboardData(text: files.map((f) => f.name).join('\n')),
        );
      case 'path':
        await Clipboard.setData(ClipboardData(text: paths.join('\n')));
      case 'send-name':
        sendPaths(paths, namesOnly: true);
      case 'send':
        sendPaths(paths);
      case 'terminal-cd':
        sendPaths([paths.first], enterDirectory: true);
      case 'properties':
        if (row != null &&
            m is LiveWorkbenchModel &&
            origin is LiveTerminalSession) {
          await showFileProperties(
            context,
            m as LiveWorkbenchModel,
            origin,
            row,
          );
        } else if (row != null) {
          await showAppDialog<void>(
            context: context,
            builder: (c) => AlertDialog(
              scrollable: true,
              title: const Text('模拟文件属性'),
              content: Text(
                '${row.name}\n${p.path}\n${row.kind} · ${row.folder ? '未计算' : row.size}',
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(c),
                  child: const Text('关闭'),
                ),
              ],
            ),
          );
        }
    }
  }

  /// 粘贴 with local entries on the clipboard (desktop): they upload into
  /// the current remote directory after a confirmation, the way a remote
  /// paste confirms — through the queue, so the task list shows them like
  /// any upload. A cut uploads a copy: the local sources stay (the queue
  /// runs on its own; nothing here deletes a file after the fact), which
  /// the confirmation says. The local clipboard keeps its entries.
  Future<void> _pasteLocalUpload() async {
    final store = m.localStore;
    final source = p, generation = p.connectionGeneration;
    final revision = store.clipboardRevision;
    final entries = List<LocalEntry>.unmodifiable(store.clipboard);
    final cutting = store.clipboardIsCut;
    if (_disconnected) {
      notice(
        context,
        '没有已连接且已打开 SFTP 的会话；不会自动连接',
        level: AppNoticeLevel.warning,
      );
      return;
    }
    final kind = cutting ? '剪切' : '复制';
    final where = store.directory?.displayPath ?? '—';
    final description = '$kind · ${entries.length} 项 · 本地文件 › $where';
    final accepted = await confirm(
      context,
      '上传到当前远端目录？',
      '$description\n目标：${source.host.name}\n${source.path}\n\n'
          '通过传输队列上传；同名目标不覆盖。'
          '${cutting ? '\n剪切的项目以复制方式上传，本地源文件保留。' : ''}',
      accept: '上传',
    );
    if (!accepted || !mounted) return;
    if (!identical(p, source) || generation != p.connectionGeneration) {
      notice(context, '目录或会话已改变，未上传', level: AppNoticeLevel.warning);
      return;
    }
    if (store.clipboardRevision != revision) {
      notice(context, '剪贴板已改变，未上传', level: AppNoticeLevel.warning);
      return;
    }
    await reportTransferSubmission(
      context,
      () => uploadLocalEntries(
        context,
        m,
        store,
        entries,
        session: p,
        touch: _touch,
      ),
      reason: '上传未全部入队',
    );
  }

  Future<void> pasteClipboard() async {
    // Desktop: local entries copied in the 本地文件 panel upload into the
    // current remote directory (a copy; a cut uploads a copy too — the
    // local sources stay, the queue runs on its own and nothing here
    // deletes a file after the fact). The most recent copy wins.
    if (!_touch && m.localStore.hasClipboard) {
      await _pasteLocalUpload();
      return;
    }
    if (!m.isMock) {
      final description = m.remoteFileClipboardDescription;
      if (description == null) {
        notice(context, '文件剪贴板为空', level: AppNoticeLevel.warning);
        return;
      }
      final clipboardRevision = m.remoteFileClipboardRevision;
      final cutting = m.remoteFileClipboardIsCut;
      final target = p,
          targetDirectory = p.path,
          targetGeneration = p.connectionGeneration;
      if (await confirm(
            context,
            cutting ? '移动到当前远端目录？' : '复制到当前远端目录？',
            '$description\n目标：${target.host.name}\n$targetDirectory\n\n'
            '${cutting ? '在当前服务器执行移动，同名目标不覆盖。请避免其他程序同时修改来源。' : '在当前服务器执行复制，正文不经过本机；需 SSH 与 SFTP 使用同一路径。已有同名目标不覆盖。'}',
            accept: cutting ? '确认移动' : '确认复制',
          ) &&
          mounted) {
        try {
          final ids = await m.pasteRemoteFileClipboard(
            target,
            targetDirectory,
            targetGeneration,
            allowMemoryRelay: true,
            allowDirect: true,
            expectedClipboardRevision: clipboardRevision,
          );
          if (mounted) {
            final done = ids.isEmpty
                ? '远端${cutting ? '移动' : '复制'}已完成'
                : '已加入 ${ids.length} 个${cutting ? '移动' : '复制'}任务';
            if (_touch) {
              showTouchNotice(context, done);
            } else {
              notice(context, done);
            }
          }
        } catch (error) {
          if (mounted) {
            notice(context, '粘贴未全部入队：$error', level: AppNoticeLevel.warning);
          }
        }
      }
      return;
    }
    if (clipboard.isEmpty) {
      notice(context, '模拟文件剪贴板为空', level: AppNoticeLevel.warning);
    } else {
      final count = clipboard.length;
      setState(() {
        for (final f in clipboard) {
          p.files.add(
            DemoFile(
              m.nextId(),
              '${f.name} 副本',
              folder: f.folder,
              size: f.size,
              kind: f.kind,
            ),
          );
        }
        if (cut) clipboard.clear();
      });
      if (_touch) {
        showTouchNotice(context, '已粘贴 $count 项（模拟；仅演示粘贴列表）');
      } else {
        notice(context, '仅演示粘贴列表；真实复制/移动尚未接入');
      }
    }
  }

  Future<void> blankMenu(Offset position) async {
    final source = p, generation = p.connectionGeneration, directory = p.path;
    final chosen = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx,
        position.dy,
      ),
      items: [
        DeskMenuItem(
          enabled: false,
          height: 36,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Tool(
                Icons.copy,
                '复制',
                selected.isEmpty ? null : () => Navigator.pop(context, 'copy'),
              ),
              Tool(
                Icons.content_cut,
                '剪切',
                selected.isEmpty ? null : () => Navigator.pop(context, 'cut'),
              ),
              Tool(
                Icons.content_paste,
                '粘贴',
                () => Navigator.pop(context, 'paste'),
              ),
            ],
          ),
        ),
        const DeskMenuDivider(),
        const DeskMenuItem(value: 'file', child: Text('新建文件')),
        const DeskMenuItem(value: 'folder', child: Text('新建文件夹')),
        const DeskMenuItem(value: 'refresh', child: Text('刷新目录')),
      ],
    );
    if (!mounted ||
        !identical(source, p) ||
        generation != p.connectionGeneration ||
        directory != p.path ||
        m.isClosing) {
      return;
    }
    switch (chosen) {
      case 'paste':
        await pasteClipboard();
      case 'file':
        await newFile();
      case 'folder':
        await newFolder();
      case 'refresh':
        await m.loadDirectory(p, p.path, remember: false);
      case 'copy':
      case 'cut':
        final files = p.files.where((f) => selected.contains(f.id)).toList();
        if (!_touch) {
          m.localStore.setRemoteClipboard(
            RemotePanelClipboard(
              sessionId: p.id,
              sourcePath: p.path,
              generation: p.connectionGeneration,
              files: files,
            ),
          );
        }
        if (!m.isMock) {
          m.copyRemoteFileClipboard(p, files, cut: chosen == 'cut');
        } else {
          clipboard = files;
          cut = chosen == 'cut';
        }
    }
  }

  List<ContextMenuButtonItem> pathMenu(EditableTextState field) {
    final source = p,
        model = m,
        directory = p.path,
        generation = p.connectionGeneration;
    void dispatch(bool cd) {
      field.hideToolbar();
      if (!mounted ||
          !identical(p, source) ||
          !identical(m, model) ||
          p.path != directory ||
          p.connectionGeneration != generation ||
          model.isClosing) {
        if (mounted) {
          notice(context, '目录或会话已改变，未发送路径', level: AppNoticeLevel.warning);
        }
        return;
      }
      sendPaths([directory], enterDirectory: cd);
    }

    return [
      ContextMenuButtonItem(
        label: '发送当前目录路径到终端',
        onPressed: () => dispatch(false),
      ),
      ContextMenuButtonItem(
        label: '在终端中进入当前目录',
        onPressed: () => dispatch(true),
      ),
    ];
  }

  void sendPaths(
    List<String> paths, {
    bool enterDirectory = false,
    bool namesOnly = false,
  }) {
    final model = m, source = p;
    if (model is LiveWorkbenchModel && source is LiveTerminalSession) {
      final generation = source.controller.generation;
      run(
        sendSessionPaths(
          context,
          model,
          source,
          paths,
          enterDirectory: enterDirectory,
          namesOnly: namesOnly,
          expectedGeneration: generation,
        ),
      );
      return;
    }
    if (source.disconnected) {
      notice(context, '关联模拟终端已断开；未插入路径');
      return;
    }
    final text = paths.map(quotePath).join(' ');
    source.draft += enterDirectory ? 'cd $text\n' : text;
    model.changed();
    notice(
      context,
      enterDirectory ? '仅模拟向关联终端执行cd；未进行文件传输' : '仅插入关联模拟终端；未执行、未上传下载',
    );
  }

  Future<void> newFolder() => _newEntry(true);
  Future<void> newFile() => _newEntry(false);
  Future<void> _newEntry(bool folder) async {
    final model = m, source = p;
    final generation = source.connectionGeneration;
    final native = source is LiveTerminalSession ? source.controller.id : null;
    final directory = source.path;
    final controller = TextEditingController();
    final name = await showAppDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        scrollable: true,
        title: Text('${m.isMock ? '模拟：' : ''}新建${folder ? '文件夹' : '文件'}'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: InputDecoration(labelText: folder ? '文件夹名称' : '文件名称'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              final n = controller.text;
              if (n.isNotEmpty &&
                  n != '.' &&
                  n != '..' &&
                  !n.contains('\u0000') &&
                  !n.contains('/') &&
                  !source.files.any((f) => f.name == n)) {
                Navigator.pop(c, n);
              }
            },
            child: const Text('创建'),
          ),
        ],
      ),
    );
    // The route must finish disposing its TextField before its controller.
    await Future<void>.delayed(const Duration(milliseconds: 250));
    controller.dispose();
    if (name != null && mounted) {
      try {
        if (!_sameSource(model, source, generation, native) ||
            source.path != directory) {
          throw StateError('原创建目录会话或目录已改变，请重新确认');
        }
        if (folder) {
          await model.createRemoteDirectory(source, name);
        } else {
          await model.createRemoteFile(source, name);
        }
        if (!_sameSource(model, source, generation, native) ||
            source.path != directory) {
          return;
        }
        final item = source.files
            .where((file) => file.name == name)
            .firstOrNull;
        if (item != null) {
          setState(() {
            selected
              ..clear()
              ..add(item.id);
            anchor = item.id;
            _newEntryTail = item.id;
            hidden = hidden || name.startsWith('.');
            _filter.clear();
            _visible = null;
          });
          _scrollToFile(item.id, source, generation, bottom: true);
        }
      } catch (error) {
        if (mounted) {
          notice(
            context,
            '创建${folder ? '目录' : '文件'}失败：$error',
            level: AppNoticeLevel.error,
          );
        }
      }
    }
  }

  /// The right-edge strip of the file list always targets the current
  /// directory; only pointers left of it can drop into a hovered folder.
  bool _inHotZone(Offset point) {
    final box = context.findRenderObject();
    return box is RenderBox &&
        box.hasSize &&
        point.dx >=
            box.localToGlobal(Offset.zero).dx +
                box.size.width -
                _explorerHotZoneWidth;
  }

  DemoFile? _explorerFolder(Offset point) {
    _folderBounds.removeWhere((_, key) => key.currentContext == null);
    _folderObjects.removeWhere((id, _) => !_folderBounds.containsKey(id));
    for (final entry in _folderBounds.entries) {
      final file = _folderObjects[entry.key];
      if (file == null) continue;
      final box = entry.value.currentContext?.findRenderObject();
      if (box is RenderBox &&
          box.attached &&
          box.hasSize &&
          (box.localToGlobal(Offset.zero) & box.size).contains(point)) {
        return file;
      }
    }
    return null;
  }

  void _explorerHover(Offset? point) {
    if (!mounted) return;
    final hot = point != null && _inHotZone(point);
    final folder = point == null || hot ? null : _explorerFolder(point);
    if (_explorerOver == (point != null) &&
        _explorerHotZone == hot &&
        hoverTarget == folder?.id) {
      return;
    }
    _hoverTimer?.cancel();
    setState(() {
      _explorerOver = point != null;
      _explorerHotZone = hot;
      hoverTarget = folder?.id;
    });
    if (folder == null) return;
    // Hovering during an Explorer upload never opens the folder: drops are
    // explicit, and an accidental navigate would retarget the upload.
  }

  Future<void> _explorerDrop(List<String> paths, Offset point) async {
    final model = m, source = p, generation = p.connectionGeneration;
    AppRunLog.instance.event(
      AppLogEvent.explorerDropAccepted,
      terminal: source is LiveTerminalSession ? source.controller.id : null,
      generation: generation,
      count: paths.length,
    );
    final hot = _inHotZone(point);
    final directory = p.path, folder = hot ? null : _explorerFolder(point);
    final destination = folder == null
        ? directory
        : pathOf(directory, folder.name);
    // Validate every basename before submitting the first member. Each local
    // directory remains one task; native only delivered path metadata.
    final names = paths.map(explorerFileName).toList(growable: false);
    try {
      await model.submitFileTransfers(
        source,
        [
          for (var i = 0; i < paths.length; i++)
            LocalTransferRequest(paths[i], pathOf(destination, names[i])),
        ],
        generation: generation,
        upload: true,
      );
    } on LocalTransferSubmissionFailure catch (failure) {
      if (mounted) {
        notice(context, failure.toString(), level: AppNoticeLevel.error);
      }
    }
  }

  Widget _explorerTarget(Widget child) => ExplorerFileDropRegion(
    owner: '${p.id}:${p.connectionGeneration}',
    view: (
      p.path,
      p.files,
      sortColumn,
      ascending,
      foldersFirst,
      hidden,
      compact,
      _filter.text,
      editing,
      _columnOrder,
      _hiddenColumns,
    ),
    enabled:
        !m.isMock &&
        !p.disconnected &&
        p.sftpEnabled &&
        !p.loadingDirectory &&
        p.sftpError == null &&
        editing == null &&
        !_renameBusy,
    onHover: _explorerHover,
    onDrop: _explorerDrop,
    onFailure: (message) {
      if (mounted) notice(context, message, level: AppNoticeLevel.error);
    },
    child: child,
  );

  Widget dropTarget({required Widget child, DemoFile? folder}) {
    final target = DragTarget<RemoteDrag>(
      key: ValueKey(
        folder == null ? 'drop-current' : 'drop-folder-${folder.name}',
      ),
      onWillAcceptWithDetails: (d) {
        if (d.data.sessionId != p.id ||
            (d.data.generation != null &&
                d.data.generation != p.connectionGeneration) ||
            (!m.isMock && d.data.generation == null) ||
            (folder != null && d.data.files.any((f) => f.id == folder.id))) {
          return false;
        }
        if (folder != null) {
          // No hover-navigation during drags: dropping onto a folder is the
          // only way to target it.
          setState(() => hoverTarget = folder.id);
        }
        return true;
      },
      onLeave: (_) {
        _hoverTimer?.cancel();
        if (mounted) setState(() => hoverTarget = null);
      },
      onAcceptWithDetails: (d) {
        _hoverTimer?.cancel();
        if (d.data.sessionId != p.id ||
            (d.data.generation != null &&
                d.data.generation != p.connectionGeneration) ||
            (!m.isMock && d.data.generation == null)) {
          return;
        }
        final destination = folder == null
            ? p.path
            : '${p.path}/${folder.name}';
        if (!m.isMock) {
          setState(() => hoverTarget = null);
          if (destination != d.data.sourcePath) {
            run(
              m.moveRemoteFiles(
                p,
                d.data.sourcePath,
                d.data.files,
                destination,
              ),
            );
          }
          return;
        }
        if (destination != d.data.sourcePath) {
          final source = p.directories[d.data.sourcePath];
          final movedIds = d.data.files.map((file) => file.id).toSet();
          source?.removeWhere((file) => movedIds.contains(file.id));
          final old = p.path;
          p.path = destination;
          p.files.addAll(d.data.files);
          p.path = old;
        }
        setState(() => hoverTarget = null);
        notice(context, '模拟移动到 $destination；没有真实文件操作');
      },
      builder: (c, candidates, rejected) => ColoredBox(
        color:
            candidates.isNotEmpty ||
                (_explorerOver && hoverTarget == folder?.id)
            ? Theme.of(c).colorScheme.primary.withValues(alpha: .12)
            : Colors.transparent,
        child: child,
      ),
    );
    return folder == null ? _explorerTarget(target) : target;
  }

  /// Banner over the panel while the SSH connection is down: SFTP is unusable
  /// until the same tab reconnects by hand (the terminal surface offers the
  /// same entry). Nothing reconnects on its own.
  Widget _disconnectBanner() {
    final session = p;
    final connecting =
        session is LiveTerminalSession &&
        session.controller.phase == 'Connecting';
    return Container(
      key: const ValueKey('sftp-disconnected-banner'),
      padding: const EdgeInsets.fromLTRB(10, 2, 4, 2),
      color: Desk.warning.withValues(alpha: .12),
      child: Row(
        children: [
          const Icon(Icons.link_off, size: 15, color: Desk.warning),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              connecting
                  ? '正在重新连接 SSH…'
                  : m.isMock
                  ? '模拟 SSH 连接已断开 · SFTP 暂不可用'
                  : 'SSH 连接已断开 · SFTP 暂不可用，重新连接后恢复',
              key: const ValueKey('sftp-disconnected-text'),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 11, color: Desk.warning),
            ),
          ),
          TextButton(
            key: const ValueKey('sftp-reconnect'),
            onPressed: connecting || m.isClosing ? null : _reconnect,
            child: Text(
              connecting ? '连接中…' : '重新连接',
              style: const TextStyle(fontSize: 11, color: Desk.warning),
            ),
          ),
        ],
      ),
    );
  }

  /// Android's one toolbar row (the quick bar above the list). Nothing
  /// selected: 新建文件 / 新建文件夹 / 上传 / 粘贴 (whenever the file clipboard has
  /// something — pasting needs no selection), then — on the right, directly
  /// left of 更多, where they were before — 书签 (this host's) / 全局书签,
  /// and 更多 (view options, 列设置 and the filter). The two 新建 entries
  /// are tools of the bar on every width (never demoted into 更多): on a
  /// narrow row every tool shrinks — down to 32dp — to keep them all, and
  /// a row not even that fits scrolls its tools. A long-press selection
  /// switches the same row, at the same height, to 已选 N 项 + 复制 / 剪切 /
  /// 粘贴 / 重命名 / 删除 / 下载 / 更多 (the file menu) / 取消, so the list
  /// never moves down for a separate selection bar. 复制 / 剪切 / 粘贴 go
  /// through the same dispatch as the context menu: 复制 puts the selection
  /// on the remote file clipboard, 粘贴 copies or moves it into the
  /// directory shown now; 下载 picks the save location in the built-in
  /// 本地文件 list (发送到本地文件 stays in 更多).
  Widget _touchToolbar(BuildContext context) {
    final files = p.files.where((f) => selected.contains(f.id)).toList();
    final single = files.length == 1 ? files.first : null;
    final selecting = _touchMultiSelect && selected.isNotEmpty;
    final busy = _disconnected || _renameBusy || _deleteBusy;
    final scheme = Theme.of(context).colorScheme;
    final paste = _hasFileClipboard;
    // Idle tools: 新建文件, 新建文件夹, 上传, the two bookmarks, 更多, plus
    // 粘贴 with something on the clipboard. The selection bar's 取消 is
    // pinned at the right end (it never scrolls away).
    final slots = selecting ? 7 : 6 + (paste ? 1 : 0);
    return Container(
      key: selecting
          ? const ValueKey('sftp-selection-bar')
          : const ValueKey('sftp-toolbar'),
      height: TouchToolbarRow.height,
      padding: const EdgeInsets.symmetric(horizontal: 5),
      color: selecting ? scheme.primary.withValues(alpha: .10) : null,
      child: TouchToolbarRow(
        slots: slots,
        pinned: selecting
            ? Tool(
                Icons.close,
                '取消选择',
                _touchCancelSelection,
                key: const ValueKey('sftp-action-cancel'),
                size: 16,
              )
            : null,
        children: [
          if (selecting) ...[
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: Text(
                '已选 ${files.length}',
                key: const ValueKey('sftp-selection-count'),
                style: TextStyle(fontSize: 10, color: scheme.primary),
              ),
            ),
            Tool(
              Icons.content_copy_outlined,
              '复制',
              files.isEmpty || busy ? null : () => _touchAction('copy'),
              key: const ValueKey('sftp-action-copy'),
              size: 17,
            ),
            Tool(
              Icons.content_cut,
              '剪切',
              files.isEmpty || busy ? null : () => _touchAction('cut'),
              key: const ValueKey('sftp-action-cut'),
              size: 17,
            ),
            if (_hasFileClipboard)
              Tool(
                Icons.content_paste,
                '粘贴',
                busy ? null : () => _touchAction('paste'),
                key: const ValueKey('sftp-action-paste'),
                size: 17,
              ),
            Tool(
              Icons.drive_file_rename_outline,
              '重命名',
              single == null || busy
                  ? null
                  : () {
                      _touchSelectionDone();
                      beginRename();
                    },
              key: const ValueKey('sftp-action-rename'),
              size: 17,
            ),
            Tool(
              Icons.delete_outline,
              '删除',
              files.isEmpty || busy ? null : () => _touchAction('delete'),
              key: const ValueKey('sftp-action-delete'),
              size: 17,
            ),
            Tool(
              Icons.download_for_offline_outlined,
              '下载',
              files.isEmpty || busy ? null : () => _touchAction('download'),
              key: const ValueKey('sftp-action-download'),
              size: 17,
            ),
            Builder(
              builder: (context) => Tool(
                Icons.more_horiz,
                '更多',
                files.isEmpty ? null : () => _openFileMenuFrom(context, files),
                key: const ValueKey('sftp-action-more'),
                size: 17,
              ),
            ),
          ] else ...[
            // The two 新建 entries lead the row like the desktop
            // toolbar's, whatever the width. 新建文件 creates an empty
            // remote file through the desktop's own entry
            // (_newEntry(false) → the model's createRemoteFile, the
            // SFTP open-with-CREATE|EXCLUDE of an empty file).
            Tool(
              Icons.note_add_outlined,
              '新建文件',
              busy ? null : newFile,
              key: const ValueKey('sftp-tool-new-file'),
            ),
            Tool(
              Icons.create_new_folder_outlined,
              '新建文件夹',
              busy ? null : newFolder,
              key: const ValueKey('sftp-tool-new-folder'),
            ),
            Tool(
              Icons.file_upload_outlined,
              m.isMock ? '模拟上传' : '上传',
              busy
                  ? null
                  : () {
                      if (m.isMock) {
                        m.addTransfer('example-upload.zip', upload: true);
                      } else {
                        run(upload());
                      }
                    },
              key: const ValueKey('sftp-tool-upload'),
            ),
            if (paste)
              Tool(
                Icons.content_paste,
                '粘贴',
                busy
                    ? null
                    : () => unawaited(
                        pasteClipboard().then((_) {
                          if (mounted) _touchCancelSelection();
                        }),
                      ),
                key: const ValueKey('sftp-action-paste'),
              ),
            const Spacer(),
            // The two bookmark entries sit at the right end, directly left
            // of 更多 (the layout before they were moved into the menu).
            Builder(
              builder: (c) => Tool(
                Icons.bookmark_border,
                '书签',
                () => run(showDirectoryBookmarkPopup(c, m, p, global: false)),
                key: const ValueKey('sftp-tool-bookmarks'),
              ),
            ),
            Builder(
              builder: (c) => Tool(
                Icons.public,
                '全局书签',
                () => run(showDirectoryBookmarkPopup(c, m, p, global: true)),
                key: const ValueKey('sftp-tool-global-bookmarks'),
              ),
            ),
            _viewOptions(),
          ],
        ],
      ),
    );
  }

  /// 更多 of the toolbar row: the view options. 新建文件 and 新建文件夹
  /// are tools of the bar itself on every width (see [_touchToolbar]), so
  /// the menu has no copy of them; 列设置 is the car-friendly fallback for
  /// the column widths. The row's own Builder gives the bookmark popup its
  /// anchor.
  Widget _viewOptions() => Builder(
    builder: (context) => PopupMenuButton<String>(
      key: const ValueKey('sftp-view-options'),
      tooltip: '文件视图选项',
      icon: const Icon(Icons.more_horiz, size: 17),
      onSelected: (s) {
        if (s == 'columns') {
          unawaited(configureColumns());
          return;
        }
        if (s == 'column-widths') {
          unawaited(touchColumnSettings());
          return;
        }
        if (s == 'search-files') {
          run(searchFiles());
          return;
        }
        if (s == 'editor-drafts') {
          final action = widget.onEditorDrafts;
          if (action != null) run(action(context));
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
        if (_touch)
          const DeskMenuItem(
            value: 'column-widths',
            key: ValueKey('sftp-menu-column-widths'),
            child: Text('列设置…'),
          ),
        if (_touch)
          DeskCheckedMenuItem(
            value: 'filter',
            key: const ValueKey('sftp-menu-filter'),
            checked: filtering,
            child: const Text('筛选当前目录'),
          ),
        const DeskMenuItem(value: 'columns', child: Text('显示与排列列…')),
        if (widget.onSearchFiles != null)
          const DeskMenuItem(value: 'search-files', child: Text('递归查找文件…')),
        if (widget.onEditorDrafts != null)
          const DeskMenuItem(value: 'editor-drafts', child: Text('本机编辑草稿…')),
        DeskCheckedMenuItem(
          value: 'folders-first',
          checked: foldersFirst,
          child: const Text('目录优先'),
        ),
        DeskCheckedMenuItem(
          value: 'hidden',
          checked: hidden,
          child: const Text('显示隐藏文件'),
        ),
        DeskCheckedMenuItem(
          value: 'compact',
          checked: compact,
          child: const Text('紧凑列表'),
        ),
      ],
    ),
  );

  /// Opens the shared file menu under [context]'s render box (the 更多
  /// button), for the current selection.
  void _openFileMenuFrom(BuildContext context, List<DemoFile> files) {
    final box = context.findRenderObject();
    if (box is RenderBox && mounted) {
      _openFileMenuAt(box.localToGlobal(Offset.zero), files.first);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (p.loadingDirectory ||
        p.disconnected ||
        !p.sftpEnabled ||
        p.sftpError != null) {
      _hoverTimer?.cancel();
      _explorerOver = false;
      hoverTarget = null;
    }
    // Transfer progress, resource samples and selection changes do not alter
    // directory content. Keep its sorted reference list until publication or
    // filter/sort settings change; never cache mutable Mock edits across builds.
    _listingKey = _currentListingKey();
    final visibleKey = (
      _listingKey,
      hidden,
      foldersFirst,
      sortColumn,
      ascending,
      _filter.text,
      _newEntryTail,
    );
    if (_listingKey == null || _visibleKey != visibleKey) _visible = null;
    _visibleKey = visibleKey;
    _trimFolderRegistries();
    // Publish the visible content width so the sidebar grip can cap the
    // panel at its real columns instead of a hardcoded 660px.
    m.sftpContentBound =
        _columns.fold<double>(0, (sum, i) => sum + (widths[i] ?? 90)) + 24;
    if (!p.sftpEnabled) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // The connection can drop before SFTP ever opened: say so and
              // offer the manual reconnect instead of a dead button.
              if (_disconnected)
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: _disconnectBanner(),
                ),
              if (p.loadingDirectory || p.sftpActivity != null)
                const Padding(
                  padding: EdgeInsets.all(12),
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              if (p.sftpActivity case final activity?)
                Text(activity, key: const ValueKey('sftp-activity')),
              if (p.sftpError != null)
                Text(
                  p.sftpError!,
                  style: const TextStyle(fontSize: 11, color: Desk.warning),
                ),
              OutlinedButton.icon(
                onPressed: p.loadingDirectory || (!m.isMock && _disconnected)
                    ? null
                    : () => run(m.loadDirectory(p, p.path, remember: false)),
                icon: const Icon(Icons.folder_open, size: 16),
                label: Text(
                  m.isMock
                      ? '打开模拟 SFTP'
                      : _disconnected
                      ? 'SSH 连接后可打开 SFTP'
                      : '打开 SFTP',
                ),
              ),
            ],
          ),
        ),
      );
    }
    return Listener(
      // Ctrl+wheel adjusts the SFTP list font scale for this session, like
      // the terminal zoom. Plain wheel scrolling stays with the list.
      onPointerSignal: (event) {
        if (event is PointerScrollEvent &&
            event.scrollDelta.dy != 0 &&
            HardwareKeyboard.instance.isControlPressed) {
          setState(
            () => _fontScale =
                (_fontScale + (event.scrollDelta.dy < 0 ? .1 : -.1)).clamp(
                  _fontScaleMin,
                  _fontScaleMax,
                ),
          );
        }
      },
      child: Focus(
        focusNode: _focus,
        onKeyEvent: (node, e) {
          // Descendant text fields own Delete/Enter/Ctrl+A while editing paths or
          // filters. File actions belong only to the list's primary focus.
          if (!node.hasPrimaryFocus || e is! KeyDownEvent || editing != null) {
            return KeyEventResult.ignored;
          }
          if (e.logicalKey == LogicalKeyboardKey.f2) {
            beginRename();
            return KeyEventResult.handled;
          }
          if (e.logicalKey == LogicalKeyboardKey.delete) {
            unawaited(delete());
            return KeyEventResult.handled;
          }
          if (e.logicalKey == LogicalKeyboardKey.enter && selected.isNotEmpty) {
            open(p.files.firstWhere((f) => f.id == selected.first));
            return KeyEventResult.handled;
          }
          if (HardwareKeyboard.instance.isControlPressed &&
              e.logicalKey == LogicalKeyboardKey.keyA) {
            setState(() => selected.addAll(visible.map((f) => f.id)));
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored; // No Ctrl+C/X/V file shortcuts.
        },
        child: Listener(
          // Touch shell: a press outside the header leaves the adjust mode.
          onPointerDown: _touch ? _touchOutsideHeader : null,
          child: LayoutBuilder(
            builder: (context, box) {
              // Touch shell: a short panel (landscape at a large interface
              // scale) drops its title row first — the rail beside it has
              // the queue and the way to collapse — and under
              // [touchPanelBareHeight] the bottom status row too, so the
              // list keeps a usable height instead of a few pixels under
              // the fixed rows. The desktop never gets that short.
              final bounded = _touch && box.hasBoundedHeight;
              final showHeader =
                  !bounded || box.maxHeight >= touchPanelCompactHeight;
              final showStatus =
                  !bounded || box.maxHeight >= touchPanelBareHeight;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Connection lost: SFTP stays unusable until this tab reconnects
                  // by hand (the banner's button); nothing reconnects on its own.
                  if (_disconnected) _disconnectBanner(),
                  if (showHeader)
                    SizedBox(
                      height: 33,
                      child: Row(
                        children: [
                          const SizedBox(width: 10),
                          const Icon(Icons.folder_open_outlined, size: 16),
                          const SizedBox(width: 7),
                          const Text(
                            'SFTP',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(width: 7),
                          Expanded(
                            child: Text(
                              p.host.name,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: Theme.of(context).hintColor,
                                fontSize: 10,
                              ),
                            ),
                          ),
                          // Touch shell: the bottom bar has no queue entry; the
                          // queue lives behind this button (its own button restores).
                          if (_touch)
                            Tool(
                              Icons.swap_vert,
                              '传输队列',
                              m.queueToggle,
                              key: const ValueKey('sftp-queue'),
                              size: 17,
                            ),
                          // Touch shell landscape keeps the terminal beside the
                          // panel ("终端始终占剩余区域"): no temporary maximize there.
                          if (!_touch)
                            Tool(
                              m.filesMaximized
                                  ? Icons.fullscreen_exit
                                  : Icons.fullscreen,
                              'SFTP 临时最大化',
                              () {
                                m.filesMaximized = !m.filesMaximized;
                                m.changed();
                              },
                              key: const ValueKey('maximize-files'),
                            ),
                          Tool(
                            Icons.chevron_left,
                            '收起 SFTP',
                            m.toggleSidebar,
                            key: const ValueKey('collapse-sftp'),
                          ),
                        ],
                      ),
                    ),
                  if (p.loadingDirectory || p.sftpActivity != null)
                    const LinearProgressIndicator(minHeight: 2),
                  if (p.sftpActivity case final activity?)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      child: Text(
                        activity,
                        key: const ValueKey('sftp-activity'),
                        style: TextStyle(
                          fontSize: 11,
                          color: Theme.of(context).hintColor,
                        ),
                      ),
                    ),

                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    child: Row(
                      children: [
                        Expanded(
                          child: SizedBox(
                            height: 36,
                            child: _pathEditing
                                ? CachedPathField(
                                    key: ValueKey(
                                      'cached-path-${p.id}-${p.connectionGeneration}',
                                    ),
                                    controller: _path,
                                    currentDirectory: p.path,
                                    cache: p.directories,
                                    contextMenuExtras: pathMenu,
                                    onFocusLost: () {
                                      _path.text = p.path;
                                      if (_pathEditing) {
                                        setState(() => _pathEditing = false);
                                      }
                                    },
                                    onSubmitted: (value) {
                                      _path.text = p.path;
                                      if (value.startsWith('/') &&
                                          !value.contains('\u0000')) {
                                        setState(() => _pathEditing = false);
                                        _submitAddress(value);
                                      } else {
                                        notice(
                                          context,
                                          '请输入绝对远端路径',
                                          level: AppNoticeLevel.warning,
                                        );
                                      }
                                    },
                                  )
                                : Row(
                                    children: [
                                      Expanded(
                                        child: GestureDetector(
                                          // The whole breadcrumb strip enters path editing;
                                          // breadcrumb segments still navigate themselves.
                                          key: const ValueKey('sftp-path-bar'),
                                          behavior: HitTestBehavior.opaque,
                                          onTap: _editPath,
                                          child: LayoutBuilder(
                                            builder: (context, box) => SingleChildScrollView(
                                              key: ValueKey(
                                                'sftp-breadcrumbs-${p.id}-${p.connectionGeneration}-${p.path}',
                                              ),
                                              reverse: true,
                                              scrollDirection: Axis.horizontal,
                                              child: ConstrainedBox(
                                                constraints: BoxConstraints(
                                                  minWidth: box.maxWidth,
                                                ),
                                                child: Row(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    InkWell(
                                                      onTap: () =>
                                                          navigate('/'),
                                                      child: const Padding(
                                                        padding:
                                                            EdgeInsets.symmetric(
                                                              horizontal: 7,
                                                              vertical: 8,
                                                            ),
                                                        child: Text('/'),
                                                      ),
                                                    ),
                                                    for (
                                                      var i = 0;
                                                      i <
                                                          p.path
                                                              .split('/')
                                                              .where(
                                                                (s) => s
                                                                    .isNotEmpty,
                                                              )
                                                              .length;
                                                      i++
                                                    ) ...[
                                                      const Icon(
                                                        Icons.chevron_right,
                                                        size: 13,
                                                      ),
                                                      Builder(
                                                        builder: (context) {
                                                          final parts = p.path
                                                              .split('/')
                                                              .where(
                                                                (s) => s
                                                                    .isNotEmpty,
                                                              )
                                                              .toList();
                                                          return InkWell(
                                                            onTap: () => navigate(
                                                              '/${parts.take(i + 1).join('/')}',
                                                            ),
                                                            child: Padding(
                                                              padding:
                                                                  const EdgeInsets.symmetric(
                                                                    horizontal:
                                                                        5,
                                                                    vertical: 8,
                                                                  ),
                                                              child: Text(
                                                                parts[i],
                                                              ),
                                                            ),
                                                          );
                                                        },
                                                      ),
                                                    ],
                                                  ],
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                      ),
                                      GestureDetector(
                                        key: const ValueKey(
                                          'sftp-path-edit-space',
                                        ),
                                        behavior: HitTestBehavior.opaque,
                                        onTap: _editPath,
                                        child: const SizedBox(
                                          width: 28,
                                          height: 36,
                                        ),
                                      ),
                                    ],
                                  ),
                          ),
                        ),
                        Tool(Icons.refresh, m.isMock ? '刷新模拟目录' : '刷新目录', () {
                          setState(() => _newEntryTail = null);
                          run(
                            m.loadDirectory(
                              p,
                              p.path,
                              remember: false,
                              refresh: true,
                            ),
                          );
                        }),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 5),
                    child: _touch
                        // Android: one row for both states — the quick bar
                        // switches in place to the selection's actions
                        // (_touchToolbar), so the list never moves down.
                        ? _touchToolbar(context)
                        : Row(
                            children: [
                              Tool(Icons.note_add_outlined, '新建文件', newFile),
                              Tool(
                                Icons.create_new_folder_outlined,
                                '新建文件夹',
                                newFolder,
                              ),
                              Tool(
                                Icons.file_upload_outlined,
                                m.isMock ? '模拟上传' : '上传',
                                () {
                                  if (m.isMock) {
                                    m.addTransfer(
                                      'example-upload.zip',
                                      upload: true,
                                    );
                                  } else {
                                    run(upload());
                                  }
                                },
                              ),
                              Tool(
                                Icons.file_download_outlined,
                                m.isMock ? '模拟下载选中项目' : '下载选中项目',
                                selected.isEmpty
                                    ? null
                                    : () {
                                        if (!m.isMock) {
                                          run(
                                            download(
                                              p.files
                                                  .where(
                                                    (f) =>
                                                        selected.contains(f.id),
                                                  )
                                                  .toList(),
                                            ),
                                          );
                                          return;
                                        }
                                        for (final f in p.files.where(
                                          (f) => selected.contains(f.id),
                                        )) {
                                          m.addTransfer(
                                            f.name,
                                            upload: false,
                                            folder: f.folder,
                                          );
                                        }
                                      },
                              ),
                              Tool(
                                Icons.search,
                                '筛选文件',
                                () => setState(() => filtering = !filtering),
                              ),
                              const Spacer(),
                              Builder(
                                builder: (c) => Tool(
                                  Icons.bookmark_border,
                                  '书签',
                                  () => run(
                                    showDirectoryBookmarkPopup(
                                      c,
                                      m,
                                      p,
                                      global: false,
                                    ),
                                  ),
                                ),
                              ),
                              Builder(
                                builder: (c) => Tool(
                                  Icons.public,
                                  '全局书签',
                                  () => run(
                                    showDirectoryBookmarkPopup(
                                      c,
                                      m,
                                      p,
                                      global: true,
                                    ),
                                  ),
                                ),
                              ),
                              _viewOptions(),
                            ],
                          ),
                  ),
                  if (filtering)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(8, 0, 8, 6),
                      child: SizedBox(
                        height: 30,
                        child: TextField(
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
                    // Desktop rubber band on the blank list space (see
                    // _bandDown); raw pointer events only, so every child
                    // gesture — rows, header, grips, scrollbars, menus —
                    // keeps its arena exactly as before.
                    child: Listener(
                      behavior: HitTestBehavior.translucent,
                      onPointerDown: _bandDown,
                      onPointerMove: _bandMove,
                      onPointerUp: _bandUp,
                      onPointerCancel: _bandUp,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onSecondaryTapUp: (event) {
                          final box = _fileMenuAnchor.currentContext
                              ?.findRenderObject();
                          if (box is RenderBox) {
                            _fileMenu.open(
                              position: box.globalToLocal(event.globalPosition),
                            );
                          }
                        },
                        child: Stack(
                          key: _listStackKey,
                          children: [
                            // Touch shell: the reference line of a column resize
                            // runs through the whole list at the dragged boundary.
                            if (_touchGuideX case final guideX?)
                              TouchColumnGuide(x: guideX),
                            // Zero-size anchor marker at the stack origin: the
                            // MenuAnchor's TapRegion covers only this point, so a
                            // click ANYWHERE else (list rows, blank areas, other
                            // panes) counts as outside and closes the menu, while
                            // the click itself proceeds to its normal target.
                            // open(position:) still converts via this box.
                            Positioned(
                              left: 0,
                              top: 0,
                              child: MenuAnchor(
                                key: _fileMenuAnchor,
                                controller: _fileMenu,
                                style: _panelMenuStyle(context),
                                menuChildren: _buildFileMenuChildren(),
                                // Outside taps close the menu and are consumed,
                                // exactly like the Windows shell: the dismissing
                                // click never selects, opens or starts a drag.
                                consumeOutsideTap: true,
                                child: const SizedBox(width: 0, height: 0),
                              ),
                            ),
                            Positioned.fill(
                              child: dropTarget(
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    // Both rails remain outside the content. Vertical track
                                    // excludes the header; the reserved corner prevents the
                                    // bottom horizontal rail from crossing the thumb.
                                    Expanded(
                                      child: FileViewportScrollbar(
                                        axis: Axis.vertical,
                                        viewportChrome:
                                            (27 * _fontScale).roundToDouble() +
                                            15,
                                        controller: _vertical,
                                        thumbVisibility: true,
                                        scrollbarOrientation:
                                            ScrollbarOrientation.right,
                                        // Notifications from the vertical list reach
                                        // this scrollbar with depth 1 after bubbling
                                        // through the horizontal scroller; the axis
                                        // filter accepts them (the default depth==0
                                        // predicate rejected every one, so the thumb
                                        // never painted — pixel-verified).
                                        notificationPredicate: (n) =>
                                            n.metrics.axis == Axis.vertical,
                                        // Keep the bottom 14px clear of the horizontal
                                        // thumb so the tracks never cross.
                                        padding: EdgeInsets.only(
                                          top:
                                              (27 * _fontScale)
                                                  .roundToDouble() +
                                              1,
                                          bottom: 14,
                                        ),
                                        child: FileViewportScrollbar(
                                          axis: Axis.horizontal,
                                          viewportChrome: 14,
                                          controller: _horizontal,
                                          thumbVisibility: true,
                                          scrollbarOrientation:
                                              ScrollbarOrientation.bottom,
                                          notificationPredicate: (n) =>
                                              n.metrics.axis == Axis.horizontal,
                                          padding: const EdgeInsets.only(
                                            right: 14,
                                          ),
                                          child: Padding(
                                            padding: const EdgeInsets.only(
                                              right: 14,
                                              bottom: 14,
                                            ),
                                            child: ScrollConfiguration(
                                              // Desktop platforms wrap scrollables in
                                              // their own automatic Scrollbar; that
                                              // produced the second vertical bar glued
                                              // to the content. Only the explicit
                                              // RawScrollbars below may draw.
                                              behavior: ScrollConfiguration.of(
                                                context,
                                              ).copyWith(scrollbars: false),
                                              child: SingleChildScrollView(
                                                controller: _horizontal,
                                                scrollDirection:
                                                    Axis.horizontal,
                                                child: SizedBox(
                                                  width: _columns.fold<double>(
                                                    0,
                                                    (sum, i) =>
                                                        sum + (widths[i] ?? 90),
                                                  ),
                                                  child: LayoutBuilder(
                                                    builder: (context, list) => Column(
                                                      children: [
                                                        // A short list area (landscape at a large interface scale,
                                                        // under the path and tool rows) has no room for the column
                                                        // header above the entries: the list keeps what there is.
                                                        if (!_touch ||
                                                            list.maxHeight >=
                                                                touchListHeaderMinHeight) ...[
                                                          SizedBox(
                                                            key: _headerKey,
                                                            height: (27 * _fontScale)
                                                                .roundToDouble(),
                                                            // Touch shell: the adjust
                                                            // mode draws a handle on
                                                            // every column boundary over
                                                            // the row.
                                                            child: DecoratedBox(
                                                              decoration: BoxDecoration(
                                                                color:
                                                                    _touchColumns
                                                                    ? Theme.of(
                                                                        context,
                                                                      ).colorScheme.primary.withValues(
                                                                        alpha:
                                                                            .06,
                                                                      )
                                                                    : null,
                                                              ),
                                                              child: Stack(
                                                                children: [
                                                                  _headerRow(
                                                                    context,
                                                                  ),
                                                                  // The dividers
                                                                  // between the
                                                                  // cells, under the
                                                                  // handles.
                                                                  if (_touch)
                                                                    ..._touchDividers(),
                                                                  if (_touchColumns)
                                                                    ..._touchHandles(),
                                                                ],
                                                              ),
                                                            ),
                                                          ),
                                                          Divider(
                                                            height: 1,
                                                            color: Theme.of(
                                                              context,
                                                            ).dividerColor,
                                                          ),
                                                        ],
                                                        Expanded(
                                                          child: ScrollConfiguration(
                                                            behavior:
                                                                ScrollConfiguration.of(
                                                                  context,
                                                                ).copyWith(
                                                                  scrollbars:
                                                                      false,
                                                                ),
                                                            child: ListView.builder(
                                                              key: _listKey,
                                                              controller:
                                                                  _vertical,
                                                              padding:
                                                                  EdgeInsets
                                                                      .zero,
                                                              itemCount:
                                                                  visible
                                                                      .length +
                                                                  1,
                                                              itemBuilder: (c, index) {
                                                                if (index ==
                                                                    0) {
                                                                  // Touch: a tap enters
                                                                  // the parent (the
                                                                  // double click has no
                                                                  // touch equivalent).
                                                                  void
                                                                  parent() {
                                                                    final slash = p
                                                                        .path
                                                                        .lastIndexOf(
                                                                          '/',
                                                                        );
                                                                    navigate(
                                                                      slash <= 0
                                                                          ? '/'
                                                                          : p.path.substring(
                                                                              0,
                                                                              slash,
                                                                            ),
                                                                    );
                                                                  }

                                                                  return InkWell(
                                                                    key:
                                                                        const ValueKey(
                                                                          'sftp-parent-directory',
                                                                        ),
                                                                    onTap:
                                                                        _touch
                                                                        ? parent
                                                                        : null,
                                                                    onDoubleTap:
                                                                        _touch
                                                                        ? null
                                                                        : parent,
                                                                    child: SizedBox(
                                                                      height:
                                                                          _rowHeight,
                                                                      child: const Row(
                                                                        children: [
                                                                          SizedBox(
                                                                            width:
                                                                                10,
                                                                          ),
                                                                          Icon(
                                                                            Icons.drive_folder_upload_outlined,
                                                                            size:
                                                                                16,
                                                                          ),
                                                                          SizedBox(
                                                                            width:
                                                                                8,
                                                                          ),
                                                                          Text(
                                                                            '..',
                                                                          ),
                                                                        ],
                                                                      ),
                                                                    ),
                                                                  );
                                                                }
                                                                final f =
                                                                    visible[index -
                                                                        1];
                                                                if (f.folder) {
                                                                  _folderObjects[f
                                                                          .id] =
                                                                      f;
                                                                }
                                                                final content = Container(
                                                                  key: ValueKey(
                                                                    'file-${f.name}',
                                                                  ),
                                                                  // The editor row
                                                                  // never grows: an
                                                                  // invalid name shows
                                                                  // below the row.
                                                                  height:
                                                                      _rowHeight,
                                                                  color:
                                                                      selected
                                                                          .contains(
                                                                            f.id,
                                                                          )
                                                                      ? Theme.of(
                                                                          c,
                                                                        ).colorScheme.primary.withValues(
                                                                          alpha:
                                                                              .12,
                                                                        )
                                                                      : null,
                                                                  // Editing keeps the row's column
                                                                  // layout: only the name cell swaps
                                                                  // to the editor so widths and the
                                                                  // horizontal scroll stay put.
                                                                  child:
                                                                      editing ==
                                                                          f.id
                                                                      ? Row(
                                                                          children: [
                                                                            // The key lets the touch shell
                                                                            // scroll the editor into view
                                                                            // (see _revealRenameRow).
                                                                            KeyedSubtree(
                                                                              key: _renameEditorKey,
                                                                              child: _nameEditorCell(
                                                                                c,
                                                                                f,
                                                                                widths['name'] ?? _columnDefaultWidths['name']!,
                                                                              ),
                                                                            ),
                                                                            for (final id
                                                                                in _columns)
                                                                              if (id != 'name')
                                                                                _metaCell(c, f, id, widths[id] ?? _columnDefaultWidths[id]!),
                                                                          ],
                                                                        )
                                                                      : Row(
                                                                          children: [
                                                                            for (final id
                                                                                in _columns)
                                                                              if (id == 'name')
                                                                                _nameCell(c, f, widths[id] ?? _columnDefaultWidths[id]!)
                                                                              else
                                                                                _metaCell(c, f, id, widths[id] ?? _columnDefaultWidths[id]!),
                                                                          ],
                                                                        ),
                                                                );
                                                                // Touch shell: a tap opens, a long press multi-selects. The desktop
                                                                // press-to-select and double click stay off the touch path, and so do
                                                                // the drag wrappers below, so the list scrolls with the finger.
                                                                Widget row =
                                                                    _touch
                                                                    ? GestureDetector(
                                                                        behavior:
                                                                            HitTestBehavior.opaque,
                                                                        onTap: () =>
                                                                            _touchTap(
                                                                              f,
                                                                            ),
                                                                        onLongPress: () =>
                                                                            _touchLongPress(
                                                                              f,
                                                                            ),
                                                                        child:
                                                                            content,
                                                                      )
                                                                    : SelectionTarget(
                                                                        behavior:
                                                                            HitTestBehavior.opaque,
                                                                        // Taps land on the inline
                                                                        // rename editor itself while
                                                                        // it is open; taking list focus
                                                                        // there would cancel editing.
                                                                        onTapDown: (_) {
                                                                          if (editing !=
                                                                              f.id) {
                                                                            select(
                                                                              f,
                                                                            );
                                                                          }
                                                                        },
                                                                        onDoubleTap: () =>
                                                                            open(
                                                                              f,
                                                                            ),
                                                                        // Complete the pointer sequence before pushing
                                                                        // a modal menu/editor that can steal input.
                                                                        onSecondaryTapUp:
                                                                            (
                                                                              d,
                                                                            ) => _openFileMenu(
                                                                              d.globalPosition,
                                                                              f,
                                                                            ),
                                                                        child:
                                                                            content,
                                                                      );
                                                                // Inline rename editing owns
                                                                // this row: none of the three
                                                                // drag wrappers may sit above
                                                                // the name editor. The row's
                                                                // immediate multi-drag accepts
                                                                // at 1.0 px and would beat the
                                                                // text field's 2.0 px pan slop
                                                                // during slow drag-selects,
                                                                // and an outer handoff could
                                                                // cancel the pointer into a
                                                                // native drag at the window
                                                                // edge. Never toggle the
                                                                // Draggable properties at
                                                                // runtime instead: the SDK's
                                                                // _DraggableState does not
                                                                // resync them in
                                                                // didUpdateWidget.
                                                                Widget item;
                                                                if (editing ==
                                                                        f.id ||
                                                                    _touch) {
                                                                  item = row;
                                                                } else {
                                                                  row = Draggable<RemoteDrag>(
                                                                    // Secondary clicks belong to the file menu;
                                                                    // never enter a drag arena for that button.
                                                                    allowedButtonsFilter:
                                                                        (
                                                                          buttons,
                                                                        ) =>
                                                                            buttons ==
                                                                            kPrimaryMouseButton,
                                                                    data: RemoteDrag(
                                                                      p.id,
                                                                      p.path,
                                                                      selected.contains(
                                                                            f.id,
                                                                          )
                                                                          ? visible.where((f) => selected.contains(f.id)).toList()
                                                                          : [f],
                                                                      generation:
                                                                          p.connectionGeneration,
                                                                    ),
                                                                    feedback:
                                                                        const SizedBox.shrink(),
                                                                    child: row,
                                                                  );
                                                                  final live =
                                                                      m;
                                                                  if (live
                                                                          is LiveWorkbenchModel &&
                                                                      p is LiveTerminalSession) {
                                                                    row = ExplorerExportDrag(
                                                                      model:
                                                                          live,
                                                                      source:
                                                                          p as LiveTerminalSession,
                                                                      selection: () =>
                                                                          selected.contains(
                                                                            f.id,
                                                                          )
                                                                          ? visible.where((entry) => selected.contains(entry.id)).toList()
                                                                          : [f],
                                                                      // Belt and braces with the
                                                                      // wrap skip above: a
                                                                      // captured lease for an
                                                                      // editing row is declined,
                                                                      // so no native handoff can
                                                                      // cancel its pointer.
                                                                      canCapture: () =>
                                                                          editing !=
                                                                          f.id,
                                                                      child:
                                                                          row,
                                                                    );
                                                                  }
                                                                  item =
                                                                      f.folder
                                                                      ? KeyedSubtree(
                                                                          key: _folderBounds.putIfAbsent(
                                                                            f.id,
                                                                            GlobalKey.new,
                                                                          ),
                                                                          child: dropTarget(
                                                                            folder:
                                                                                f,
                                                                            child:
                                                                                row,
                                                                          ),
                                                                        )
                                                                      : row;
                                                                }
                                                                // Validation errors render
                                                                // below the row so the
                                                                // editor box height is
                                                                // independent of the
                                                                // error text.
                                                                if (editing ==
                                                                        f.id &&
                                                                    renameError !=
                                                                        null) {
                                                                  item = Column(
                                                                    mainAxisSize:
                                                                        MainAxisSize
                                                                            .min,
                                                                    crossAxisAlignment:
                                                                        CrossAxisAlignment
                                                                            .stretch,
                                                                    children: [
                                                                      item,
                                                                      Padding(
                                                                        key:
                                                                            _renameErrorKey,
                                                                        padding: const EdgeInsets.only(
                                                                          left:
                                                                              34,
                                                                          top:
                                                                              2,
                                                                        ),
                                                                        child: Text(
                                                                          key:
                                                                              const ValueKey(
                                                                                'inline-rename-error',
                                                                              ),
                                                                          renameError!,
                                                                          style: TextStyle(
                                                                            fontSize:
                                                                                11,
                                                                            color: Theme.of(
                                                                              c,
                                                                            ).colorScheme.error,
                                                                          ),
                                                                        ),
                                                                      ),
                                                                    ],
                                                                  );
                                                                }
                                                                return item;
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
                                  ],
                                ),
                              ),
                            ),
                            // Rubber band (desktop mouse on blank space): the
                            // rows' own selection highlight, over the rows,
                            // never hit-tested.
                            if (_band case final band? when band.active)
                              Positioned.fromRect(
                                rect: band.rect,
                                child: IgnorePointer(
                                  child: DecoratedBox(
                                    key: const ValueKey('sftp-rubber-band'),
                                    decoration: BoxDecoration(
                                      color: Theme.of(context)
                                          .colorScheme
                                          .primary
                                          .withValues(alpha: .12),
                                      border: Border.all(
                                        color: Theme.of(context)
                                            .colorScheme
                                            .primary
                                            .withValues(alpha: .55),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            // Touch shell adjust mode: the explicit way out besides
                            // tapping outside the header.
                            if (_touchColumns)
                              Positioned(
                                top: 6,
                                right: 18,
                                child: FilledButton.tonal(
                                  key: const ValueKey('touch-column-done'),
                                  onPressed: () =>
                                      setState(() => _touchColumns = false),
                                  child: const Text('完成'),
                                ),
                              ),
                            if (_explorerOver)
                              IgnorePointer(
                                child: Stack(
                                  children: [
                                    if (_explorerHotZone)
                                      Positioned(
                                        top: 0,
                                        right: 0,
                                        bottom: 0,
                                        width: _explorerHotZoneWidth,
                                        child: ColoredBox(
                                          color: Theme.of(context)
                                              .colorScheme
                                              .primary
                                              .withValues(alpha: .16),
                                        ),
                                      ),
                                    Positioned(
                                      top: 8,
                                      left: 0,
                                      right: 0,
                                      child: Center(
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 12,
                                            vertical: 5,
                                          ),
                                          decoration: BoxDecoration(
                                            color: Theme.of(context)
                                                .colorScheme
                                                .primary
                                                .withValues(alpha: .9),
                                            borderRadius: BorderRadius.circular(
                                              12,
                                            ),
                                          ),
                                          child: Text(
                                            _explorerHotZone
                                                ? '松开上传到当前目录（右侧热区）'
                                                : hoverTarget != null
                                                ? '松开上传到文件夹「${_folderObjects[hoverTarget]?.name ?? ''}」'
                                                : '松开上传到当前目录',
                                            style: const TextStyle(
                                              fontSize: 11,
                                              color: Colors.white,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (showStatus)
                    SizedBox(
                      // One merged status row: item count left, terminal link actions
                      // right; no separate strip below the list.
                      height: 30,
                      child: Row(
                        children: [
                          const SizedBox(width: 10),
                          // The count (and the mock badge) gives way first —
                          // ellipsis — when a scaled row has no room for it
                          // beside the actions, which keep their places.
                          Expanded(
                            child: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    '${visible.length} 项${selected.isNotEmpty ? ' · 已选 ${selected.length}' : ''}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 10,
                                      color: Theme.of(context).hintColor,
                                    ),
                                  ),
                                ),
                                if (m.isMock)
                                  const Flexible(child: DeskBadge('模拟数据')),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          _terminalLinkActions(context, m),
                        ],
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}

/// The three terminal-link tools, shared by the SFTP bottom status row.
Widget _terminalLinkActions(BuildContext context, WorkbenchModel m) {
  final source = m.focus;
  if (source == null) return const SizedBox.shrink();
  void runAction(Future<void> action) =>
      unawaited(action.catchError(m.reportOperation));
  return Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Tool(Icons.drive_file_move_outlined, '发送当前目录路径到关联终端', () {
        if (m is LiveWorkbenchModel && source is LiveTerminalSession) {
          final live = source;
          runAction(
            sendSessionPaths(context, m, live, [
              source.path,
            ], expectedGeneration: live.controller.generation),
          );
        } else {
          source.draft += quotePath(source.path);
          m.changed();
          notice(context, '仅模拟插入路径；未执行');
        }
      }),
      DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(4),
          color: m.followsTerminalDirectory(source)
              ? Theme.of(context).colorScheme.primary.withValues(alpha: .15)
              : null,
        ),
        child: Tool(
          Icons.sync_alt,
          '自动跟随终端路径',
          () => runAction(
            m.setTerminalDirectoryFollow(
              source,
              !m.followsTerminalDirectory(source),
            ),
          ),
        ),
      ),
      Tool(
        Icons.my_location_outlined,
        '跳转至终端路径',
        () => runAction(m.jumpToTerminalDirectory(source)),
      ),
    ],
  );
}

/// Per-path review of one partial remote delete: each refused path with its
/// Chinese category phrase, plus one retry button rerunning the batch for
/// exactly these paths.
class RemoteDeleteFailuresDialog extends StatelessWidget {
  const RemoteDeleteFailuresDialog({
    super.key,
    required this.failures,
    required this.onRetry,
  });
  final List<RemoteDeleteFailure> failures;
  final VoidCallback onRetry;
  @override
  Widget build(BuildContext context) => AlertDialog(
    scrollable: true,
    title: const Text('删除失败明细'),
    // AlertDialog measures its content with intrinsic dimensions, which a
    // lazy ListView cannot provide (RenderShrinkWrappingViewport throws, so
    // the dialog never laid out). The list is one bounded batch: an eager
    // column in a height-capped scroll view keeps the same look — compact for
    // a few failures, scrolling past 340 — and supports the measurement.
    content: SizedBox(
      width: 460,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 340),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (index, failure) in failures.indexed) ...[
                if (index > 0) const Divider(height: 8),
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    failure.path,
                    style: const TextStyle(fontSize: 12),
                  ),
                  subtitle: Text(
                    failure.phrase,
                    style: TextStyle(
                      fontSize: 11,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('关闭'),
      ),
      FilledButton(
        onPressed: onRetry,
        child: Text('重试失败项 (${failures.length})'),
      ),
    ],
  );
}
