import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_notice.dart';
import '../platform/android_file.dart';
import '../platform/local_storage.dart';
import '../platform/touch_shell.dart';
import '../workbench/file_preview.dart' show openAsMimes;
import '../workbench/local_files_model.dart';
import '../workbench/model.dart' show LiveTerminalSession;
import 'design.dart';
import 'file_scrollbar.dart';
import 'files.dart';
import 'model.dart';
import 'queue.dart';
import 'touch_downloads.dart';

/// The "本地文件" pane: the SFTP panel's list (columns, sort, filter,
/// long-press multi-select with an action bar) over the phone's own storage
/// — the app's directory, the whole shared storage under Android 11+
/// "所有文件访问权限" (the panel sends the user to the system settings page
/// for it on first use), and the folders authorized through the Storage
/// Access Framework as the fallback — plus the transfer queue page and the
/// download line the SFTP pane has. Nothing here connects anything:
/// "发送到 SFTP" hands the resolved local paths to the focused session's
/// queue.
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

class LocalFilesPanel extends StatefulWidget {
  const LocalFilesPanel({super.key, required this.model});
  final WorkbenchModel model;

  @override
  State<LocalFilesPanel> createState() => _LocalFilesPanelState();
}

/// The panel watches the app lifecycle on Android: "去设置" opens the
/// permission page as another activity, and the grant is picked up when
/// the user comes back.
class _LocalFilesPanelState extends State<LocalFilesPanel>
    with WidgetsBindingObserver {
  WorkbenchModel get m => widget.model;
  LocalFilesController get store => m.localStore;
  final _fileMenu = MenuController();
  final _fileMenuAnchor = GlobalKey();
  DemoFile? _menuFile;
  final selected = <String>{};
  String? anchor;
  bool _multiSelect = false;
  final _filter = TextEditingController();
  bool filtering = false, hidden = false, compact = false, foldersFirst = true;
  int sortColumn = 0;
  bool ascending = true;
  final widths = <String, double>{...fileColumnDefaultWidths};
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
    // Desktop has no settings page to return from; only Android resumes
    // with a permission that may have changed.
    if (androidSafSupported) WidgetsBinding.instance.addObserver(this);
    _start();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) run(store.resumed());
  }

  Future<void> _start() async {
    final request = m.localFilesRequest;
    m.localFilesRequest = null;
    try {
      await store.start(openPath: request);
    } on Object {
      // Reported through the controller's error banner.
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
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

  void run(Future<void> work) => unawaited(
    work.catchError((Object error) {
      if (mounted) notice(context, '操作失败：$error', level: AppNoticeLevel.error);
    }),
  );

  // --- touch selection -----------------------------------------------------

  void _toggle(DemoFile f) {
    if (!selected.add(f.id)) selected.remove(f.id);
    anchor = f.id;
    setState(() {});
  }

  void _longPress(DemoFile f) {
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
    if (_multiSelect) {
      _toggle(f);
      return;
    }
    final entry = _entryOf(f);
    if (entry == null) return;
    run(store.openEntry(entry).then((_) => _refreshSelection()));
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

  void _action(String action) {
    if (selected.isEmpty) return;
    unawaited(() async {
      try {
        await dispatch(action, _selectedEntries, _menuFile);
      } finally {
        if (action != 'rename' && mounted) _cancelSelection();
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
      case 'send':
        await _sendToSftp(entries);
      case 'rename':
        if (single != null) await _rename(single);
      case 'delete':
        await _delete(entries);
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
  /// transfer queue. Documents only reachable by URI are copied to the
  /// cache first; the copy goes once the task finished.
  Future<void> _sendToSftp(List<LocalEntry> entries) async {
    if (entries.isEmpty || _busy) return;
    final target = m.focus;
    if (target == null ||
        (target is LiveTerminalSession &&
            (!target.controller.connected || !target.sftpEnabled))) {
      notice(
        context,
        '没有已连接且已打开 SFTP 的会话；不会自动连接',
        level: AppNoticeLevel.warning,
      );
      return;
    }
    for (final entry in entries.where((e) => e.directory)) {
      if (!m.isMock && store.backend.directPath(entry) == null) {
        notice(
          context,
          '文件夹“${entry.name}”只能通过授权目录读取，无法整体上传；请进入后选择文件',
          level: AppNoticeLevel.warning,
        );
        return;
      }
    }
    final generation = target.connectionGeneration, directory = target.path;
    setState(() => _busy = true);
    try {
      final requests = await store.uploadRequests(entries, directory);
      if (!mounted ||
          !identical(m.focus, target) ||
          generation != target.connectionGeneration) {
        store.trackUploads(const [], requests);
        throw StateError('目标会话或目录已改变，未上传');
      }
      if (m.isMock) {
        for (var i = 0; i < requests.length; i++) {
          final remote = requests[i].remote;
          m.addTransfer(
            remote.substring(remote.lastIndexOf('/') + 1),
            upload: true,
            folder: entries[i].directory,
          );
        }
        store.trackUploads(const [], requests);
        notice(
          context,
          '模拟：已加入 ${requests.length} 个上传任务 → ${target.host.name} › $directory',
        );
        return;
      }
      try {
        final ids = await m.submitFileTransfers(
          target,
          requests,
          generation: generation,
          upload: true,
        );
        store.trackUploads(ids, requests);
        if (mounted) {
          notice(
            context,
            '已加入 ${ids.length} 个上传任务 → ${target.host.name} › $directory',
            level: AppNoticeLevel.success,
          );
        }
      } on LocalTransferSubmissionFailure catch (error) {
        store.trackUploads(const [], requests, accepted: error.accepted);
        rethrow;
      }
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
        ) ||
        !mounted) {
      return;
    }
    await store.delete(entries);
    _refreshSelection();
  }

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

  List<Widget> _menuChildren() {
    final row = _singleSelected;
    final single = row != null;
    final entries = _selectedEntries;
    return [
      MenuItemButton(
        style: panelMenuItemStyle(context),
        onPressed: single ? () => _dispatchMenu('open') : null,
        child: const Text('打开'),
      ),
      if (touchShell)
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

  void _openMenu(Offset position, DemoFile file) {
    _menuFile = file;
    if (!selected.contains(file.id)) {
      selected
        ..clear()
        ..add(file.id);
      setState(() {});
    }
    final box = _fileMenuAnchor.currentContext?.findRenderObject();
    if (box is RenderBox && mounted) {
      _fileMenu.open(position: box.globalToLocal(position));
    }
  }

  void _dispatchMenu(String action) {
    _fileMenu.close();
    final entries = _selectedEntries, row = _singleSelected;
    unawaited(() async {
      try {
        await dispatch(action, entries, row);
      } finally {
        if (action != 'rename' && mounted) _cancelSelection();
      }
    }());
  }

  // --- widgets -------------------------------------------------------------

  Widget _actionBar(BuildContext context) {
    final files = visible.where((f) => selected.contains(f.id)).toList();
    final single = files.length == 1 ? files.first : null;
    final scheme = Theme.of(context).colorScheme;
    return Container(
      key: const ValueKey('local-selection-bar'),
      height: 36,
      padding: const EdgeInsets.symmetric(horizontal: 5),
      color: scheme.primary.withValues(alpha: .10),
      child: Theme(
        data: Theme.of(context).copyWith(
          visualDensity: VisualDensity.compact,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        child: Row(
          children: [
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: Text(
                '已选 ${files.length}',
                style: TextStyle(fontSize: 10, color: scheme.primary),
              ),
            ),
            Tool(
              Icons.upload_file_outlined,
              '发送到 SFTP',
              files.isEmpty || _busy ? null : () => _action('send'),
              key: const ValueKey('local-action-send'),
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
            const Spacer(),
            Tool(
              Icons.close,
              '取消选择',
              _cancelSelection,
              key: const ValueKey('local-action-cancel'),
              size: 16,
            ),
          ],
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
    final index = fileColumnIds.indexOf(id);
    return InkWell(
      key: ValueKey('local-column-$id'),
      onTap: () => setState(() {
        ascending = sortColumn == index ? !ascending : true;
        sortColumn = index;
      }),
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
    // First use on a phone: only the app's own storage is visible until
    // the user opens the rest. Android 11+ has the settings page for
    // "所有文件访问权限" (the shared-storage root and its first-level
    // folders; the SAF picker refuses both); the directory picker stays as
    // the fallback there and is the only way on Android 10 and below.
    final firstUse =
        androidSafSupported && store.ready && store.roots.length <= 1;
    final accessHint =
        firstUse && store.access.supported && !store.access.granted;
    final grantHint = firstUse && !accessHint;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Compact tools like the SFTP header: the row must fit a 360dp phone.
        Theme(
          data: Theme.of(context).copyWith(
            visualDensity: VisualDensity.compact,
            materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          ),
          child: SizedBox(
            height: 33,
            child: Row(
              children: [
                const SizedBox(width: 10),
                const Icon(Icons.phone_android_outlined, size: 16),
                const SizedBox(width: 7),
                const Text(
                  '本地文件',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                ),
                const SizedBox(width: 7),
                // Roots: the app's storage and every authorized directory.
                PopupMenuButton<LocalRoot>(
                  key: const ValueKey('local-roots'),
                  tooltip: '存储位置',
                  onSelected: (root) =>
                      run(store.navigate(LocalDirectory(root, ''))),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 96),
                    child: Text(
                      directory?.root.name ?? '',
                      key: const ValueKey('local-current-root'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 10,
                        color: Theme.of(context).hintColor,
                      ),
                    ),
                  ),
                  itemBuilder: (_) => [
                    for (final root in store.roots)
                      DeskMenuItem(
                        value: root,
                        child: Row(
                          children: [
                            Icon(switch (root.kind) {
                              LocalRootKind.app => Icons.phone_android_outlined,
                              LocalRootKind.storage =>
                                Icons.sd_storage_outlined,
                              LocalRootKind.tree =>
                                Icons.folder_shared_outlined,
                            }, size: 15),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                root.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (root.id == directory?.root.id)
                              const Icon(Icons.check, size: 15),
                          ],
                        ),
                      ),
                  ],
                ),
                // 上级 / 刷新 / 队列 / 收起 fit a 360dp phone beside the root
                // name; the breadcrumb and the parent row cover the rest of
                // the navigation (back/forward stay on the controller).
                const Spacer(),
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
                if (touchShell)
                  Tool(
                    Icons.swap_vert,
                    '传输队列',
                    m.queueToggle,
                    key: const ValueKey('local-queue'),
                    size: 17,
                  ),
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
                    style: const TextStyle(fontSize: 11, color: Desk.warning),
                  ),
                ),
                TextButton(
                  key: const ValueKey('local-files-retry'),
                  onPressed: store.loading ? null : () => run(store.refresh()),
                  child: const Text('重试', style: TextStyle(fontSize: 11)),
                ),
              ],
            ),
          ),
        // First use on a phone: only the app's own storage is visible
        // until more is opened. Android 11+: "去设置" sends the user to the
        // system page for "所有文件访问权限" (the panel re-checks on resume);
        // "授权单个目录" is the fallback. Android 10 and below: the SAF
        // directory picker only.
        if (accessHint || grantHint)
          Container(
            key: const ValueKey('local-files-grant-hint'),
            margin: const EdgeInsets.fromLTRB(8, 4, 8, 2),
            padding: const EdgeInsets.fromLTRB(10, 6, 4, 0),
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHighest
                  .withValues(alpha: .5),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      accessHint
                          ? Icons.sd_storage_outlined
                          : Icons.folder_shared_outlined,
                      size: 16,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        accessHint
                            ? '要浏览手机存储的根目录和 Download 等一级目录，请在系统设置中开启"所有文件访问权限"。'
                            : '要浏览手机存储（如 Download），请授权一个目录；授权长期有效，可随时取消。',
                        key: const ValueKey('local-files-grant-text'),
                        style: TextStyle(
                          fontSize: 11,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 4,
                  children: [
                    if (accessHint)
                      TextButton(
                        key: const ValueKey('local-files-all-files-access'),
                        onPressed: store.loading
                            ? null
                            : () => run(store.requestAllFilesAccess()),
                        child: const Text(
                          '去设置',
                          style: TextStyle(fontSize: 11),
                        ),
                      ),
                    TextButton(
                      key: const ValueKey('local-files-grant'),
                      onPressed: () => run(store.addRoot()),
                      child: Text(
                        accessHint ? '授权单个目录' : '授权目录',
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                  ],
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
                              key: const ValueKey('local-breadcrumb-root-name'),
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
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 5),
          child: Row(
            children: [
              Tool(
                Icons.create_new_folder_outlined,
                '新建文件夹',
                store.loading || directory == null
                    ? null
                    : () => run(_newFolder()),
                key: const ValueKey('local-new-folder'),
              ),
              Tool(
                Icons.search,
                '筛选文件',
                () => setState(() => filtering = !filtering),
                key: const ValueKey('local-filter'),
              ),
              if (androidSafSupported)
                Tool(
                  Icons.folder_shared_outlined,
                  '添加授权目录',
                  () => run(store.addRoot()),
                  key: const ValueKey('local-add-root'),
                ),
              const Spacer(),
              PopupMenuButton<String>(
                key: const ValueKey('local-view-options'),
                tooltip: '文件视图选项',
                icon: const Icon(Icons.more_horiz, size: 17),
                onSelected: (s) {
                  if (s == 'release' && directory != null) {
                    run(_releaseRoot(directory.root));
                  }
                  if (s == 'all-files-access') {
                    run(store.requestAllFilesAccess());
                  }
                  setState(() {
                    if (s == 'hidden') hidden = !hidden;
                    if (s == 'compact') compact = !compact;
                    if (s == 'folders-first') foldersFirst = !foldersFirst;
                  });
                },
                itemBuilder: (_) => [
                  // Android 11+ without the grant (after first use, or
                  // after the user declined it): the way back to the
                  // settings page, which the panel re-checks on resume.
                  if (androidSafSupported &&
                      store.access.supported &&
                      !store.access.granted)
                    DeskMenuItem(
                      value: 'all-files-access',
                      key: const ValueKey('local-all-files-access'),
                      child: const Text('开启"所有文件访问权限"…'),
                    ),
                  if (androidSafSupported &&
                      directory != null &&
                      directory.root.kind == LocalRootKind.tree)
                    DeskMenuItem(
                      value: 'release',
                      key: const ValueKey('local-release-root'),
                      child: Text('取消授权“${directory.root.name}”'),
                    ),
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
            ],
          ),
        ),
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
        if (_multiSelect && selected.isNotEmpty) _actionBar(context),
        Expanded(
          child: Stack(
            children: [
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
                  notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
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
                      padding: const EdgeInsets.only(right: 14, bottom: 14),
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
                            child: Column(
                              children: [
                                SizedBox(
                                  height: 27,
                                  child: Row(
                                    children: [
                                      for (final id in _localColumnIds)
                                        SizedBox(
                                          width:
                                              widths[id] ??
                                              fileColumnDefaultWidths[id]!,
                                          child: Row(
                                            children: [
                                              Expanded(
                                                child: _headerCell(context, id),
                                              ),
                                              ResizeGrip(
                                                key: ValueKey(
                                                  'local-column-grip-$id',
                                                ),
                                                horizontal: true,
                                                onDelta: (d) => setState(
                                                  () => widths[id] =
                                                      ((widths[id] ?? 90).clamp(
                                                                70,
                                                                500,
                                                              ) +
                                                              d)
                                                          .clamp(70, 500),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                                Divider(
                                  height: 1,
                                  color: Theme.of(context).dividerColor,
                                ),
                                Expanded(
                                  child: ScrollConfiguration(
                                    behavior: ScrollConfiguration.of(context)
                                        .copyWith(scrollbars: false),
                                    child: ListView.builder(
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
                                                : () => run(store.up()),
                                            child: SizedBox(
                                              height: _rowHeight,
                                              child: const Row(
                                                children: [
                                                  SizedBox(width: 10),
                                                  Icon(
                                                    Icons
                                                        .drive_folder_upload_outlined,
                                                    size: 16,
                                                  ),
                                                  SizedBox(width: 8),
                                                  Text('..'),
                                                ],
                                              ),
                                            ),
                                          );
                                        }
                                        final f = visible[index - 1];
                                        final content = Container(
                                          key: ValueKey('local-file-${f.name}'),
                                          height: _rowHeight,
                                          color: selected.contains(f.id)
                                              ? Theme.of(c).colorScheme.primary
                                                    .withValues(alpha: .12)
                                              : null,
                                          child: Row(
                                            children: [
                                              for (final id in _localColumnIds)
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
                                        return GestureDetector(
                                          behavior: HitTestBehavior.opaque,
                                          onTap: () => _tap(f),
                                          onLongPress: () => _longPress(f),
                                          onSecondaryTapUp: (d) =>
                                              _openMenu(d.globalPosition, f),
                                          child: content,
                                        );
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
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _newFolder() async {
    final name = await _askName(
      title: '新建文件夹',
      key: const ValueKey('local-new-folder-field'),
    );
    if (name == null || name.isEmpty || !mounted) return;
    if (name == '.' ||
        name == '..' ||
        name.contains('/') ||
        name.contains('\\u0000')) {
      notice(context, '名称无效', level: AppNoticeLevel.warning);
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
