import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../prototype/design.dart';
import '../prototype/settings_style.dart' show CompactSettingsToggle;
import '../terminal/touch_keybar.dart' show TouchKey, touchMoreKeys;
import 'quick_commands.dart';
import 'quick_commands_bar.dart'
    show QuickCommandsBar, quickCommandsRowHeight, quickCommandsUngroupedLabel;

/// Sends a quick command from the touch shell's sheet to the focused
/// terminal. [sendEnter] null follows the entry's own flag; false sends the
/// text alone (the long-press menu's 不带回车发送).
typedef TouchQuickCommandSend = void Function(
  QuickCommand command,
  String text, {
  bool? sendEnter,
});

/// Sends one of the strip's keys (the sheet's 更多按键 row) to the focused
/// terminal — the strip's own key path, see `takeTouchKey`.
typedef TouchKeySend = void Function(TouchKey key);

/// The sheet's height as a share of the window: the terminal stays in view
/// above it.
const touchQuickCommandsHeightFraction = 0.72;

/// The bottom sheet's drag handle, which Flutter draws above the content.
const touchQuickCommandsHandleHeight = 48.0;

/// The least sheet at all.
const touchQuickCommandsMinHeight = 56.0;

/// The least sheet that still fits its fixed parts — the title, the search
/// field, the group tabs and the footer — around a scrolling list. A sheet
/// shorter than that (a landscape phone, the IME up) scrolls everything in
/// one piece instead (see [TouchQuickCommandsSheet]).
const touchQuickCommandsPinnedMinHeight = 260.0;

/// Touch shell, landscape: the command rows of the area under the terminal
/// take at most this share of the window height before they scroll — the
/// desktop's cap (two fifths of the column) would leave a phone in
/// landscape hardly any terminal.
const touchQuickCommandsBarFraction = 0.25;

/// Touch shell, landscape: the most the command rows of the area under the
/// terminal take before they scroll — about a quarter of the window, never
/// less than two rows.
double touchQuickCommandsBarCap(double windowHeight) => math.max(
  quickCommandsRowHeight * 2,
  windowHeight * touchQuickCommandsBarFraction,
);

/// The sheet's content height cap: about [touchQuickCommandsHeightFraction]
/// of the window, so the terminal stays in view above it; while the IME
/// covers the lower part (the search field's keyboard) it takes the whole
/// room that is left, and never more than the room the window has under
/// the status bar, the keyboard and the drag handle.
double touchQuickCommandsSheetCap(MediaQueryData media) {
  final room =
      media.size.height -
      media.viewInsets.bottom -
      media.padding.top -
      touchQuickCommandsHandleHeight;
  if (room <= touchQuickCommandsMinHeight) return math.max(0, room);
  final wanted = media.viewInsets.bottom > 0
      ? room
      : room * touchQuickCommandsHeightFraction;
  return math.min(room, math.max(touchQuickCommandsMinHeight, wanted));
}

/// A sheet's content above the IME, no taller than its cap.
Widget _sheetFrame(BuildContext context, Widget child) {
  final media = MediaQuery.of(context);
  return Padding(
    padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
    child: ConstrainedBox(
      constraints: BoxConstraints(maxHeight: touchQuickCommandsSheetCap(media)),
      child: child,
    ),
  );
}

/// Opens the touch shell's quick-command sheet (the 快 key of the strip):
/// a bottom sheet over the terminal with the focused host's commands. It
/// raises no keyboard and asks for no focus of its own — the search field
/// gets the IME only when it is tapped, and the terminal gets neither the
/// focus nor the keyboard back when the sheet closes (a focus gain never
/// raises the IME on the touch shell; only a tap on the terminal does).
/// The sheet sends nothing by itself: a tap on an entry hands its expanded
/// text to [onSend] and the sheet closes, like a click on the desktop area;
/// [onKey] receives the keys of the 更多按键 row. [canSend] false shows the
/// 未连接 hint (the owner still decides, and reports, per send).
Future<void> showTouchQuickCommandsSheet(
  BuildContext context, {
  required QuickCommandsController controller,
  required TouchQuickCommandSend onSend,
  required TouchKeySend onKey,
  String? hostId,
  Map<String, String> variables = const {},
  bool canSend = true,
  List<(String id, String name)> hosts = const [],
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (context) => _sheetFrame(
    context,
    TouchQuickCommandsSheet(
      controller: controller,
      onSend: onSend,
      onKey: onKey,
      hostId: hostId,
      variables: variables,
      canSend: canSend,
      hosts: hosts,
    ),
  ),
);

/// Opens the touch shell's quick-command manager: every entry, every scope,
/// with edit, delete and the order within a scope. A bottom sheet too.
Future<void> showTouchQuickCommandsManager(
  BuildContext context, {
  required QuickCommandsController controller,
  List<(String id, String name)> hosts = const [],
  String? currentHostId,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (context) => _sheetFrame(
    context,
    TouchQuickCommandsManager(
      controller: controller,
      hosts: hosts,
      currentHostId: currentHostId,
    ),
  ),
);

/// Opens the touch shell's form for one entry — a new one ([existing]
/// null) or an edit — as a bottom sheet over whatever is open. Answers
/// true when the entry was written, false when the user let it go, null
/// when the sheet was dismissed.
Future<bool?> showTouchQuickCommandForm(
  BuildContext context, {
  required QuickCommandsController controller,
  List<(String id, String name)> hosts = const [],
  QuickCommand? existing,
  String? currentHostId,
}) => showModalBottomSheet<bool>(
  context: context,
  isScrollControlled: true,
  useSafeArea: true,
  showDragHandle: true,
  builder: (context) => _sheetFrame(
    context,
    TouchQuickCommandForm(
      controller: controller,
      hosts: hosts,
      existing: existing,
      currentHostId: currentHostId,
    ),
  ),
);

/// The name of the host [hostId] among [hosts], or the placeholder for one
/// that is gone.
String _hostName(String? hostId, List<(String id, String name)> hosts) =>
    hosts.where((h) => h.$1 == hostId).firstOrNull?.$2 ?? '（已删除的主机）';

/// The command rows of the sheet: the name, the badges that matter for
/// sending (the host scope, no Enter), and the expanded command in a small
/// monospace face.
class _CommandTile extends StatelessWidget {
  const _CommandTile({
    super.key,
    required this.command,
    required this.preview,
    required this.hosts,
    this.onTap,
    this.onLongPress,
  });
  final QuickCommand command;
  final String preview;
  final List<(String id, String name)> hosts;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    command.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13),
                  ),
                ),
                if (command.group.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  DeskBadge(command.group),
                ],
                if (command.hostId != null) ...[
                  const SizedBox(width: 6),
                  DeskBadge(
                    _hostName(command.hostId, hosts),
                    color: Desk.warning,
                  ),
                ],
                if (!command.sendEnter) ...[
                  const SizedBox(width: 6),
                  const DeskBadge('不回车', color: Desk.warning),
                ],
              ],
            ),
            const SizedBox(height: 3),
            Text(
              preview,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontFamily: Desk.mono,
                fontSize: 11,
                color: theme.hintColor,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The quick-command sheet of the touch shell: the focused host's commands
/// under a search field and the group tabs, a tap sends, a long press
/// offers 不带回车发送 / 复制命令 / 编辑 / 删除; the 更多按键 row (Del, |, ~)
/// and the 新建 / 管理 entries sit at the bottom. See
/// [showTouchQuickCommandsSheet] for the keyboard rule.
class TouchQuickCommandsSheet extends StatefulWidget {
  const TouchQuickCommandsSheet({
    super.key,
    required this.controller,
    required this.onSend,
    required this.onKey,
    this.hostId,
    this.variables = const {},
    this.canSend = true,
    this.hosts = const [],
  });

  final QuickCommandsController controller;
  final TouchQuickCommandSend onSend;
  final TouchKeySend onKey;

  /// The host whose terminal is focused; decides which entries show.
  final String? hostId;

  /// Placeholder values (see [expandQuickCommand]).
  final Map<String, String> variables;

  /// False while no connected terminal is focused: the hint says so.
  final bool canSend;

  /// Known hosts (id, name): the scope badge, and the form's scope choice.
  final List<(String id, String name)> hosts;

  @override
  State<TouchQuickCommandsSheet> createState() =>
      _TouchQuickCommandsSheetState();
}

class _TouchQuickCommandsSheetState extends State<TouchQuickCommandsSheet> {
  static const _allGroups = 'all';
  String _query = '';
  String _group = _allGroups;
  String? _status;
  final _search = TextEditingController();

  QuickCommandsController get c => widget.controller;
  List<QuickCommand> get _commands => c.commandsFor(widget.hostId);
  Map<String, List<QuickCommand>> get _groups =>
      QuickCommandsBar.groupsOf(_commands);

  @override
  void initState() {
    super.initState();
    c.addListener(_changed);
  }

  @override
  void didUpdateWidget(covariant TouchQuickCommandsSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != c) {
      oldWidget.controller.removeListener(_changed);
      c.addListener(_changed);
    }
  }

  @override
  void dispose() {
    c.removeListener(_changed);
    _search.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  /// The commands of the selected group whose name, command or group
  /// contains the search text (case-insensitive). A selected group that
  /// has no commands left (edited away) reads as 全部.
  List<QuickCommand> _visible() {
    final group = _groups.containsKey(_group) ? _group : null;
    final query = _query.trim().toLowerCase();
    return [
      for (final command in _commands)
        if ((group == null || command.group == group) &&
            (query.isEmpty ||
                command.label.toLowerCase().contains(query) ||
                command.command.toLowerCase().contains(query) ||
                command.group.toLowerCase().contains(query)))
          command,
    ];
  }

  /// Sends one entry: the sheet closes first, then the text travels the
  /// owner's input path (which checks the connection and says so).
  void _send(QuickCommand command, {bool? sendEnter}) {
    final text = expandQuickCommand(command.command, widget.variables);
    final send = widget.onSend;
    Navigator.pop(context);
    send(command, text, sendEnter: sendEnter);
  }

  Future<void> _menu(QuickCommand command, BuildContext rowContext) async {
    final box = rowContext.findRenderObject() as RenderBox;
    final origin = overlayMenuPoint(rowContext, box.localToGlobal(Offset.zero));
    final overlay = Overlay.maybeOf(
      rowContext,
      rootOverlay: true,
    )?.context.findRenderObject();
    final size = overlay is RenderBox ? overlay.size : box.size;
    final action = await showMenu<String>(
      context: rowContext,
      position: RelativeRect.fromRect(origin & box.size, Offset.zero & size),
      items: [
        _menuItem('send-noenter', Icons.keyboard_return, '不带回车发送'),
        _menuItem('copy', Icons.copy_outlined, '复制命令'),
        const PopupMenuDivider(),
        _menuItem('edit', Icons.edit_outlined, '编辑'),
        _menuItem('delete', Icons.delete_outline, '删除'),
      ],
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'send-noenter':
        _send(command, sendEnter: false);
      case 'copy':
        await Clipboard.setData(
          ClipboardData(
            text: expandQuickCommand(command.command, widget.variables),
          ),
        );
        if (mounted) setState(() => _status = '已复制命令：${command.label}');
      case 'edit':
        final saved = await showTouchQuickCommandForm(
          context,
          controller: c,
          hosts: widget.hosts,
          existing: command,
          currentHostId: widget.hostId,
        );
        if (mounted && saved == true) {
          setState(() => _status = '已保存：${command.label}');
        }
      case 'delete':
        await c.remove(command.id);
        if (mounted) {
          setState(() {
            if (c.error == null) _status = '已删除：${command.label}';
          });
        }
    }
  }

  PopupMenuItem<String> _menuItem(String value, IconData icon, String label) =>
      PopupMenuItem<String>(
        key: ValueKey('touch-quick-menu-$value'),
        value: value,
        child: Row(
          children: [
            Icon(icon, size: 18),
            const SizedBox(width: 10),
            Text(label),
          ],
        ),
      );

  Future<void> _create() async {
    final saved = await showTouchQuickCommandForm(
      context,
      controller: c,
      hosts: widget.hosts,
      currentHostId: widget.hostId,
    );
    if (mounted && saved == true) setState(() => _status = '已保存');
  }

  Future<void> _manage() => showTouchQuickCommandsManager(
    context,
    controller: c,
    hosts: widget.hosts,
    currentHostId: widget.hostId,
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final groups = _groups;
    final visible = _visible();
    final rows = [
      for (final command in visible)
        Builder(
          builder: (rowContext) => _CommandTile(
            key: ValueKey('touch-quick-row-${command.id}'),
            command: command,
            preview: expandQuickCommand(command.command, widget.variables),
            hosts: widget.hosts,
            onTap: () => _send(command),
            onLongPress: () => unawaited(_menu(command, rowContext)),
          ),
        ),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        // Roomy: the title, the search, the tabs and the footer stay put,
        // the rows scroll between them. A sheet too short for that (a
        // landscape phone, the IME up) scrolls everything in one piece,
        // so nothing overflows and everything stays reachable.
        if (constraints.maxHeight < touchQuickCommandsPinnedMinHeight) {
          return ListView(
            key: const ValueKey('touch-quick-sheet'),
            padding: EdgeInsets.zero,
            children: [
              _header(theme),
              _searchField(theme),
              _groupTabs(groups),
              if (visible.isEmpty) _emptyText(theme) else ...rows,
              const Divider(height: 1),
              _moreKeys(theme),
              _actions(theme),
            ],
          );
        }
        return Column(
          key: const ValueKey('touch-quick-sheet'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(theme),
            _searchField(theme),
            _groupTabs(groups),
            Expanded(
              child: visible.isEmpty
                  ? Center(child: _emptyText(theme))
                  : ListView.builder(
                      padding: EdgeInsets.zero,
                      itemCount: rows.length,
                      itemBuilder: (_, index) => rows[index],
                    ),
            ),
            const Divider(height: 1),
            _moreKeys(theme),
            _actions(theme),
          ],
        );
      },
    );
  }

  /// The title with the connection hint: the sheet is for sending, and a
  /// disconnected terminal is said here before any tap.
  Widget _header(ThemeData theme) => Padding(
    key: const ValueKey('touch-quick-header'),
    padding: const EdgeInsets.fromLTRB(14, 0, 14, 4),
    child: Row(
      children: [
        Icon(Icons.bolt_outlined, size: 16, color: theme.colorScheme.primary),
        const SizedBox(width: 6),
        const Text(
          '快捷命令',
          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
        const SizedBox(width: 8),
        if (!widget.canSend)
          const DeskBadge('未连接', color: Desk.warning)
        else
          Expanded(
            child: Text(
              '点击发送到当前终端 · 长按更多',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: theme.hintColor),
            ),
          ),
      ],
    ),
  );

  /// The search field. It has no autofocus: the IME comes only when the
  /// field is tapped (the sheet itself never raises the keyboard).
  Widget _searchField(ThemeData theme) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 4, 14, 2),
    child: TextField(
      key: const ValueKey('touch-quick-search'),
      controller: _search,
      onChanged: (value) => setState(() => _query = value),
      style: const TextStyle(fontSize: 13),
      decoration: InputDecoration(
        hintText: '搜索命令',
        isDense: true,
        prefixIcon: const Icon(Icons.search, size: 18),
        suffixIcon: _query.isEmpty
            ? null
            : IconButton(
                key: const ValueKey('touch-quick-search-clear'),
                tooltip: '清除搜索',
                icon: const Icon(Icons.clear, size: 18),
                // The field's clear button is not an edit: the query goes
                // with the text.
                onPressed: () => setState(() {
                  _search.clear();
                  _query = '';
                }),
              ),
      ),
    ),
  );

  /// The group tabs: 全部 and every group of the host's commands.
  Widget _groupTabs(Map<String, List<QuickCommand>> groups) => SizedBox(
    key: const ValueKey('touch-quick-groups'),
    height: 48,
    child: ListView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      children: [
        _groupChip(
          _allGroups,
          '全部',
          selected: _group == _allGroups || !groups.containsKey(_group),
        ),
        for (final group in groups.keys)
          _groupChip(
            group,
            group.isEmpty ? quickCommandsUngroupedLabel : group,
            selected: _group == group,
          ),
      ],
    ),
  );

  Widget _groupChip(String group, String label, {required bool selected}) =>
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: ChoiceChip(
          key: ValueKey('touch-quick-group-$group'),
          label: Text(label, style: const TextStyle(fontSize: 12)),
          selected: selected,
          visualDensity: VisualDensity.standard,
          onSelected: (_) => setState(() {
            _group = group;
            _status = null;
          }),
        ),
      );

  /// Nothing to list: the sentence (no commands for this host at all, or
  /// nothing matching the search and the tab).
  Widget _emptyText(ThemeData theme) => Padding(
    key: const ValueKey('touch-quick-empty'),
    padding: const EdgeInsets.symmetric(vertical: 22, horizontal: 14),
    child: Text(
      _commands.isEmpty
          ? (widget.hostId == null
                ? '还没有快捷命令。点击「新建」添加。'
                : '当前主机没有可用的快捷命令。点击「新建」添加。')
          : '没有匹配的命令。',
      textAlign: TextAlign.center,
      style: TextStyle(fontSize: 12, color: theme.hintColor),
    ),
  );

  /// Del (which left the strip for 快), | and ~: one tap each sends the
  /// strip's own key, so a command typed with them needs no keyboard.
  Widget _moreKeys(ThemeData theme) => Padding(
    key: const ValueKey('touch-quick-more-keys'),
    padding: const EdgeInsets.fromLTRB(14, 6, 10, 2),
    child: Row(
      children: [
        Text('更多按键', style: TextStyle(fontSize: 11, color: theme.hintColor)),
        const SizedBox(width: 8),
        for (final key in touchMoreKeys)
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: OutlinedButton(
              key: ValueKey('touch-more-key-${key.id}'),
              onPressed: () => widget.onKey(key),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(52, 34),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                visualDensity: VisualDensity.standard,
                foregroundColor: theme.colorScheme.onSurface,
                textStyle: TextStyle(
                  fontFamily: Desk.mono,
                  fontSize: 13,
                  color: theme.colorScheme.onSurface,
                ),
              ),
              child: Text(key.label),
            ),
          ),
      ],
    ),
  );

  Widget _actions(ThemeData theme) => Padding(
    key: const ValueKey('touch-quick-actions'),
    padding: const EdgeInsets.fromLTRB(6, 0, 6, 6),
    child: Row(
      children: [
        TextButton.icon(
          key: const ValueKey('touch-quick-new'),
          onPressed: () => unawaited(_create()),
          icon: const Icon(Icons.add, size: 16),
          label: const Text('新建'),
        ),
        TextButton.icon(
          key: const ValueKey('touch-quick-manage'),
          onPressed: () => unawaited(_manage()),
          icon: const Icon(Icons.tune, size: 16),
          label: const Text('管理'),
        ),
        Expanded(
          child: Text(
            _status ?? '',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.end,
            style: TextStyle(fontSize: 11, color: theme.hintColor),
          ),
        ),
        TextButton(
          key: const ValueKey('touch-quick-close'),
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}

/// The manager of the touch shell: every entry, by scope (全部 / 全部命令
/// filtered to global or one host), a tap edits, the arrows move within the
/// scope, the bin deletes at once — like the desktop dialog, on a phone.
class TouchQuickCommandsManager extends StatefulWidget {
  const TouchQuickCommandsManager({
    super.key,
    required this.controller,
    this.hosts = const [],
    this.currentHostId,
  });
  final QuickCommandsController controller;
  final List<(String id, String name)> hosts;

  /// The host whose terminal is focused; a new entry starts scoped to it.
  final String? currentHostId;

  @override
  State<TouchQuickCommandsManager> createState() =>
      _TouchQuickCommandsManagerState();
}

class _TouchQuickCommandsManagerState extends State<TouchQuickCommandsManager> {
  static const _all = 'all', _global = 'global';
  String _filter = _all;
  String? _status;

  QuickCommandsController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    c.addListener(_changed);
  }

  @override
  void didUpdateWidget(covariant TouchQuickCommandsManager oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != c) {
      oldWidget.controller.removeListener(_changed);
      c.addListener(_changed);
    }
  }

  @override
  void dispose() {
    c.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  List<QuickCommand> get _visible => switch (_filter) {
    _all => c.commands,
    _global => [
      for (final q in c.commands)
        if (q.hostId == null) q,
    ],
    _ => [
      for (final q in c.commands)
        if (q.hostId == _filter) q,
    ],
  };

  Future<void> _edit(QuickCommand command) async {
    final saved = await showTouchQuickCommandForm(
      context,
      controller: c,
      hosts: widget.hosts,
      existing: command,
      currentHostId: widget.currentHostId,
    );
    if (mounted && saved == true) {
      setState(() => _status = '已保存：${command.label}');
    }
  }

  Future<void> _create() async {
    final saved = await showTouchQuickCommandForm(
      context,
      controller: c,
      hosts: widget.hosts,
      currentHostId: _filter == _all || _filter == _global
          ? widget.currentHostId
          : _filter,
    );
    if (mounted && saved == true) setState(() => _status = '已保存');
  }

  Future<void> _delete(QuickCommand command) async {
    await c.remove(command.id);
    if (mounted && c.error == null) {
      setState(() => _status = '已删除：${command.label}');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final visible = _visible;
    return Padding(
      key: const ValueKey('touch-quick-manager'),
      padding: const EdgeInsets.only(top: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 0, 6, 2),
            child: Row(
              children: [
                Icon(Icons.tune, size: 16, color: theme.colorScheme.primary),
                const SizedBox(width: 6),
                const Text(
                  '管理快捷命令',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
                const Spacer(),
                TextButton.icon(
                  key: const ValueKey('touch-quick-manage-add'),
                  onPressed: () => unawaited(_create()),
                  icon: const Icon(Icons.add, size: 16),
                  label: const Text('新增'),
                ),
                TextButton(
                  key: const ValueKey('touch-quick-manage-close'),
                  onPressed: () => Navigator.pop(context),
                  child: const Text('关闭'),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 4, 14, 2),
            child: DropdownButtonFormField<String>(
              key: const ValueKey('touch-quick-manage-filter'),
              initialValue: _filter,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '显示', isDense: true),
              items: [
                const DropdownMenuItem(value: _all, child: Text('全部命令')),
                const DropdownMenuItem(value: _global, child: Text('全局命令')),
                for (final (id, name) in widget.hosts)
                  DropdownMenuItem(
                    value: id,
                    child: Text(name, overflow: TextOverflow.ellipsis),
                  ),
              ],
              onChanged: (value) => setState(() {
                _filter = value ?? _all;
                _status = null;
              }),
            ),
          ),
          if (_status != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 0),
              child: Text(
                _status!,
                key: const ValueKey('touch-quick-manage-status'),
                style: TextStyle(
                  fontSize: 11,
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
          if (c.error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 0),
              child: Text(
                c.error!,
                key: const ValueKey('touch-quick-manage-error'),
                style: TextStyle(fontSize: 11, color: theme.colorScheme.error),
              ),
            ),
          Expanded(
            child: visible.isEmpty
                ? Center(
                    child: Text(
                      '没有命令。点击「新增」添加。',
                      style: TextStyle(fontSize: 12, color: theme.hintColor),
                    ),
                  )
                : ListView.builder(
                    itemCount: visible.length,
                    itemBuilder: (context, index) {
                      final command = visible[index];
                      // Up and down move within the entry's own scope.
                      final scope = c.commandsInScope(command.hostId);
                      final position = scope.indexWhere(
                        (e) => e.id == command.id,
                      );
                      return _ManagerRow(
                        key: ValueKey('touch-quick-manage-row-${command.id}'),
                        command: command,
                        hosts: widget.hosts,
                        first: position <= 0,
                        last: position >= scope.length - 1,
                        onEdit: () => unawaited(_edit(command)),
                        onUp: position > 0
                            ? () => unawaited(c.move(command.id, -1))
                            : null,
                        onDown: position < scope.length - 1
                            ? () => unawaited(c.move(command.id, 1))
                            : null,
                        onDelete: () => unawaited(_delete(command)),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

/// One entry of the manager: a tap edits; the arrows move it within its
/// scope, the bin deletes it.
class _ManagerRow extends StatelessWidget {
  const _ManagerRow({
    super.key,
    required this.command,
    required this.hosts,
    required this.first,
    required this.last,
    required this.onEdit,
    required this.onUp,
    required this.onDown,
    required this.onDelete,
  });
  final QuickCommand command;
  final List<(String id, String name)> hosts;
  final bool first, last;
  final VoidCallback onEdit, onDelete;
  final VoidCallback? onUp, onDown;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return InkWell(
      onTap: onEdit,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 8, 4, 8),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          command.label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                      if (command.group.isNotEmpty) ...[
                        const SizedBox(width: 6),
                        DeskBadge(command.group),
                      ],
                      const SizedBox(width: 6),
                      DeskBadge(
                        command.hostId == null
                            ? '全局'
                            : _hostName(command.hostId, hosts),
                        color: command.hostId == null ? null : Desk.warning,
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    command.command,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: Desk.mono,
                      fontSize: 11,
                      color: theme.hintColor,
                    ),
                  ),
                ],
              ),
            ),
            _rowAction('up', Icons.arrow_upward, '上移', onUp),
            _rowAction('down', Icons.arrow_downward, '下移', onDown),
            _rowAction('delete', Icons.delete_outline, '删除', onDelete),
          ],
        ),
      ),
    );
  }

  Widget _rowAction(String id, IconData icon, String tip, VoidCallback? run) =>
      IconButton(
        key: ValueKey('touch-quick-$id-${command.id}'),
        tooltip: tip,
        onPressed: run,
        icon: Icon(icon, size: 18),
        visualDensity: VisualDensity.standard,
      );
}

/// The entry form of the touch shell — a new command or an edit — with the
/// fields of the desktop form: name, command, group (typed or picked from
/// the groups in use), scope, and whether Enter follows. The rule that
/// refuses a draft is the shared one ([checkQuickCommandDraft]).
class TouchQuickCommandForm extends StatefulWidget {
  const TouchQuickCommandForm({
    super.key,
    required this.controller,
    this.hosts = const [],
    this.existing,
    this.currentHostId,
  });
  final QuickCommandsController controller;

  /// Known hosts (id, name): the scope choice — the formally saved hosts.
  final List<(String id, String name)> hosts;

  /// The entry being edited; null for a new one.
  final QuickCommand? existing;

  /// The host whose terminal is focused; a new entry starts scoped to it
  /// when it is formally saved, global otherwise.
  final String? currentHostId;

  @override
  State<TouchQuickCommandForm> createState() => _TouchQuickCommandFormState();
}

class _TouchQuickCommandFormState extends State<TouchQuickCommandForm> {
  late final bool _isNew = widget.existing == null;
  bool _sendEnter = true, _busy = false;
  String? _hostId, _error;
  final _label = TextEditingController(),
      _command = TextEditingController(),
      _group = TextEditingController();
  final _groupFocus = FocusNode();

  QuickCommandsController get c => widget.controller;

  @override
  void initState() {
    super.initState();
    final existing = widget.existing;
    if (existing != null) {
      _label.text = existing.label;
      _command.text = existing.command;
      _group.text = existing.group;
      _hostId = existing.hostId;
      _sendEnter = existing.sendEnter;
    } else {
      // Scoped to the focused host while it is formally saved; global
      // otherwise (the draft check refuses any other scope).
      final id = widget.currentHostId;
      _hostId = id != null && widget.hosts.any((h) => h.$1 == id) ? id : null;
    }
  }

  @override
  void dispose() {
    _label.dispose();
    _command.dispose();
    _group.dispose();
    _groupFocus.dispose();
    super.dispose();
  }

  /// The groups the saved commands already use (every scope), each once,
  /// in a fixed order.
  List<String> get _groups => {
    for (final q in c.commands)
      if (q.group.trim().isNotEmpty) q.group.trim(),
  }.toList()..sort();

  Future<void> _save() async {
    if (_busy) return;
    final draft = checkQuickCommandDraft(
      id: widget.existing?.id ?? newQuickCommandId(),
      name: _label.text,
      command: _command.text,
      group: _group.text.trim(),
      hostId: _hostId,
      sendEnter: _sendEnter,
      savedHostIds: [for (final host in widget.hosts) host.$1],
    );
    if (draft.error != null) {
      setState(() => _error = draft.error);
      return;
    }
    final next = draft.command!;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final saved = _isNew ? await c.add(next) : await c.update(next);
      if (!mounted) return;
      if (saved) {
        Navigator.pop(context, true);
        return;
      }
      // A refusal is the controller's to report; only an entry that is
      // gone gets a sentence of its own.
      setState(() {
        _error = c.error ?? '没有保存：该命令已被删除。';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final knownHost =
        _hostId != null && widget.hosts.any((h) => h.$1 == _hostId);
    return ListView(
      key: const ValueKey('touch-quick-form'),
      shrinkWrap: true,
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      children: [
        Text(
          _isNew ? '新建命令' : '编辑命令',
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('touch-quick-form-name'),
          controller: _label,
          style: const TextStyle(fontSize: 13),
          decoration: const InputDecoration(
            labelText: '名称',
            helperText: '留空时显示命令本身',
            isDense: true,
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: TextField(
            key: const ValueKey('touch-quick-form-command'),
            controller: _command,
            minLines: 2,
            maxLines: 4,
            style: const TextStyle(fontFamily: Desk.mono, fontSize: 12),
            decoration: const InputDecoration(
              labelText: '命令',
              helperText: '占位符 {host} {name} {user} {port} {address} {path} 发送前替换；多行按顺序逐行发送',
              alignLabelWithHint: true,
              isDense: true,
            ),
          ),
        ),
        Padding(padding: const EdgeInsets.only(top: 10), child: _groupField()),
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: DropdownButtonFormField<String?>(
            key: const ValueKey('touch-quick-form-scope'),
            initialValue: _hostId,
            isExpanded: true,
            decoration: InputDecoration(
              labelText: '作用域',
              isDense: true,
              helperText: _hostId != null && !knownHost
                  ? unsavedHostScopeMessage
                  : null,
              helperMaxLines: 3,
              helperStyle: TextStyle(
                fontSize: 10,
                color: theme.colorScheme.error,
              ),
            ),
            items: [
              const DropdownMenuItem(value: null, child: Text('全局 · 所有主机')),
              for (final (id, name) in widget.hosts)
                DropdownMenuItem(
                  value: id,
                  child: Text(name, overflow: TextOverflow.ellipsis),
                ),
              if (!knownHost && _hostId != null)
                DropdownMenuItem(
                  value: _hostId,
                  child: Text(_hostName(_hostId, widget.hosts)),
                ),
            ],
            onChanged: (value) => setState(() => _hostId = value),
          ),
        ),
        CompactSettingsToggle(
          child: SwitchListTile(
            key: const ValueKey('touch-quick-form-enter'),
            contentPadding: EdgeInsets.zero,
            title: const Text('发送后回车', style: TextStyle(fontSize: 13)),
            subtitle: Text(
              '关闭后只输入命令文本，由你补齐参数并回车',
              style: TextStyle(fontSize: 11, color: theme.hintColor),
            ),
            value: _sendEnter,
            onChanged: (value) => setState(() => _sendEnter = value),
          ),
        ),
        if (_error != null)
          Text(
            _error!,
            key: const ValueKey('touch-quick-form-error'),
            style: TextStyle(fontSize: 12, color: theme.colorScheme.error),
          ),
        Row(
          children: [
            FilledButton(
              key: const ValueKey('touch-quick-form-save'),
              onPressed: _busy ? null : _save,
              child: Text(_isNew ? '添加命令' : '保存修改'),
            ),
            const SizedBox(width: 8),
            TextButton(
              key: const ValueKey('touch-quick-form-cancel'),
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
          ],
        ),
      ],
    );
  }

  /// The group field: free text, the arrow (or a tap into the field)
  /// lists the groups in use; picking one fills it in. An explicit node
  /// keeps the field editable on Android (the mobile default is a
  /// read-only select), as on the desktop.
  Widget _groupField() {
    final groups = _groups;
    return DropdownMenu<String>(
      key: const ValueKey('touch-quick-form-group'),
      controller: _group,
      focusNode: _groupFocus,
      enableFilter: false,
      enableSearch: true,
      expandedInsets: EdgeInsets.zero,
      label: const Text('分组', style: TextStyle(fontSize: 13)),
      dropdownMenuEntries: [
        if (groups.isEmpty)
          const DropdownMenuEntry(value: '', label: '暂无分组', enabled: false),
        for (final group in groups)
          DropdownMenuEntry(value: group, label: group),
      ],
      onSelected: (value) {
        if (value != null) _group.text = value;
      },
    );
  }
}
