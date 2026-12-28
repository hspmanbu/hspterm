import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../prototype/design.dart';
import '../prototype/settings_style.dart';
import 'quick_commands.dart';

/// Opens the management dialog: add, edit, reorder, delete, import and
/// export the quick commands. [hosts] (id, name) fills the scope choice —
/// the formally saved hosts, which are the only ones a command may be
/// scoped to; [currentHostId] is the host whose terminal is focused.
/// Edits are drafts until 保存; deleting, reordering, importing and
/// resetting write to the vault at once.
Future<void> showQuickCommandsDialog(
  BuildContext context,
  QuickCommandsController controller, {
  List<(String id, String name)> hosts = const [],
  String? currentHostId,
}) async {
  await showAppDialog<void>(
    context: context,
    builder: (_) => QuickCommandsDialog(
      controller: controller,
      hosts: hosts,
      currentHostId: currentHostId,
    ),
  );
}

/// The management dialog itself. Edits are drafts until 保存; deleting,
/// reordering, importing and resetting apply at once (the list is a
/// convenience, nothing else depends on it).
class QuickCommandsDialog extends StatefulWidget {
  const QuickCommandsDialog({
    super.key,
    required this.controller,
    this.hosts = const [],
    this.currentHostId,
  });
  final QuickCommandsController controller;
  final List<(String id, String name)> hosts;

  /// The host whose terminal is focused; a new entry starts scoped to it
  /// while the list is filtered to that host, global otherwise.
  final String? currentHostId;

  @override
  State<QuickCommandsDialog> createState() => _QuickCommandsDialogState();
}

class _QuickCommandsDialogState extends State<QuickCommandsDialog> {
  static const _all = 'all', _global = 'global';
  String _filter = _all;
  String? _draftId;
  bool _isNew = false, _sendEnter = true, _busy = false;
  String? _hostId, _error, _status;
  final _label = TextEditingController(),
      _command = TextEditingController(),
      _group = TextEditingController();
  final _groupFocus = FocusNode();
  final _listScroll = ScrollController();

  QuickCommandsController get c => widget.controller;
  List<QuickCommand> get _visible {
    final all = c.commands;
    return switch (_filter) {
      _all => all,
      _global => [
        for (final q in all)
          if (q.hostId == null) q,
      ],
      _ => [
        for (final q in all)
          if (q.hostId == _filter) q,
      ],
    };
  }

  @override
  void initState() {
    super.initState();
    c.addListener(_changed);
  }

  @override
  void didUpdateWidget(covariant QuickCommandsDialog oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != c) {
      oldWidget.controller.removeListener(_changed);
      c.addListener(_changed);
    }
  }

  @override
  void dispose() {
    c.removeListener(_changed);
    _label.dispose();
    _command.dispose();
    _group.dispose();
    _groupFocus.dispose();
    _listScroll.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  String _name(String? id) =>
      widget.hosts.where((h) => h.$1 == id).firstOrNull?.$2 ?? '（已删除的主机）';

  void _edit(QuickCommand command) {
    setState(() {
      _draftId = command.id;
      _isNew = false;
      _label.text = command.label;
      _command.text = command.command;
      _group.text = command.group;
      _hostId = command.hostId;
      _sendEnter = command.sendEnter;
      _error = null;
      _status = null;
    });
  }

  void _create() {
    setState(() {
      _draftId = newQuickCommandId();
      _isNew = true;
      _label.clear();
      _command.clear();
      _group.clear();
      // Scoped to the host the list is filtered to; global otherwise.
      _hostId = _filter == _all || _filter == _global ? null : _filter;
      _sendEnter = true;
      _error = null;
      _status = null;
    });
  }

  void _cancelEdit() => setState(() {
    _draftId = null;
    _isNew = false;
    _error = null;
  });

  Future<void> _save() async {
    final id = _draftId;
    if (id == null || _busy) return;
    final command = _command.text.replaceAll('\r\n', '\n');
    if (command.trim().isEmpty) {
      setState(() => _error = '命令不能为空。');
      return;
    }
    // A scope is a formally saved host (the vault checks it too): an
    // unsaved new connection, or a host deleted since, is refused here
    // with the way out, before anything is written.
    if (_hostId != null && !widget.hosts.any((h) => h.$1 == _hostId)) {
      setState(() => _error = unsavedHostScopeMessage);
      return;
    }
    // A blank label shows the command's first line instead.
    final firstLine = command.split('\n').first.trim();
    final label = _label.text.trim().isEmpty
        ? (firstLine.length > 28 ? '${firstLine.substring(0, 28)}…' : firstLine)
        : _label.text.trim();
    final next = QuickCommand(
      id: id,
      label: label,
      command: command,
      group: _group.text.trim(),
      hostId: _hostId,
      sendEnter: _sendEnter,
    );
    setState(() {
      _busy = true;
      _error = null;
      _status = null;
    });
    try {
      final saved = _isNew ? await c.add(next) : await c.update(next);
      if (!mounted) return;
      final wasNew = _isNew;
      setState(() {
        // A refusal is the controller's to report (the line under the
        // list); only an entry that is gone gets a status of its own.
        _status = saved
            ? '已保存：$label'
            : (c.error == null ? '没有保存：该命令已被删除。' : null);
        if (saved || c.error == null) {
          _draftId = null;
          _isNew = false;
        }
      });
      // A new entry lands at the end of its scope: bring it into view.
      if (wasNew && saved) _revealEnd();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _revealEnd() => WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!mounted || !_listScroll.hasClients) return;
    _listScroll.jumpTo(_listScroll.position.maxScrollExtent);
  });

  Future<void> _delete(QuickCommand command) async {
    if (await c.remove(command.id) && mounted) {
      setState(() {
        if (_draftId == command.id) {
          _draftId = null;
          _isNew = false;
        }
        _status = '已删除：${command.label}';
      });
    }
  }

  Future<void> _reset() async {
    if (!await confirm(
          context,
          '恢复预置快捷命令？',
          '当前列表（含主机作用域命令）将被替换为预置命令；显示设置保持不变。',
          accept: '恢复预置',
          danger: true,
        ) ||
        !mounted) {
      return;
    }
    await c.resetToPresets();
    if (mounted) {
      setState(() {
        _draftId = null;
        _isNew = false;
        _status = '已恢复预置命令。';
      });
    }
  }

  Future<void> _export() async {
    final commands = c.commands;
    await Clipboard.setData(
      ClipboardData(text: encodeQuickCommandExport(commands)),
    );
    if (mounted) {
      setState(() => _status = '已复制 ${commands.length} 条到剪贴板（JSON）。');
    }
  }

  Future<void> _import() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = data?.text;
    if (text == null || text.trim().isEmpty) {
      setState(() => _error = '剪贴板没有可导入的快捷命令文本。');
      return;
    }
    final List<QuickCommand> parsed;
    try {
      parsed = parseQuickCommandExport(text);
    } on FormatException {
      setState(() => _error = '剪贴板内容不是快捷命令导出（JSON）。');
      return;
    }
    final added = [
      for (final q in parsed)
        if (!c.commands.any((e) => e.id == q.id)) q,
    ];
    if (added.isEmpty) {
      setState(() => _status = '没有新命令：剪贴板中的命令都已在列表里。');
      return;
    }
    if (!await confirm(
          context,
          '导入快捷命令？',
          '将从剪贴板追加 ${added.length} 条命令（已有的命令保持不变）。请只导入可信来源的命令文本。',
          accept: '追加导入',
        ) ||
        !mounted) {
      return;
    }
    final count = await c.merge(parsed);
    if (mounted) setState(() => _status = '已导入 $count 条命令。');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final visible = _visible;
    return Dialog(
      key: const ValueKey('quick-commands-dialog'),
      child: SizedBox(
        width: 800,
        height: 540,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  const Text(
                    '快捷命令',
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      '点击即发送到当前终端（仅命令文本，不含凭据；命令列表保存在加密配置中，显示设置仅在本机）。',
                      style: TextStyle(fontSize: 10, color: theme.hintColor),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Text(
                    '显示',
                    style: TextStyle(fontSize: 11, color: theme.hintColor),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 220,
                    child: DropdownButtonFormField<String>(
                      key: const ValueKey('quick-command-filter'),
                      initialValue: _filter,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                      ),
                      items: [
                        const DropdownMenuItem(
                          value: _all,
                          child: Text('全部命令'),
                        ),
                        const DropdownMenuItem(
                          value: _global,
                          child: Text('全局命令'),
                        ),
                        for (final (id, name) in widget.hosts)
                          DropdownMenuItem(
                            value: id,
                            child: Text(
                              name,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                      ],
                      onChanged: (value) => setState(() {
                        _filter = value ?? _all;
                        _status = null;
                        _error = null;
                      }),
                    ),
                  ),
                  const Spacer(),
                  TextButton.icon(
                    key: const ValueKey('quick-command-add-new'),
                    onPressed: _create,
                    icon: const Icon(Icons.add, size: 15),
                    label: const Text('新增'),
                  ),
                  TextButton(
                    key: const ValueKey('quick-command-reset'),
                    onPressed: _reset,
                    child: const Text('恢复预置'),
                  ),
                  TextButton(
                    key: const ValueKey('quick-command-export'),
                    onPressed: _export,
                    child: const Text('导出'),
                  ),
                  TextButton(
                    key: const ValueKey('quick-command-import'),
                    onPressed: _import,
                    child: const Text('导入'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      flex: 5,
                      child: visible.isEmpty
                          ? Center(
                              child: Text(
                                '没有命令。点击“新增”添加。',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: theme.hintColor,
                                ),
                              ),
                            )
                          : ListView.builder(
                              controller: _listScroll,
                              itemCount: visible.length,
                              itemBuilder: (context, index) {
                                final q = visible[index];
                                final selected = q.id == _draftId;
                                // Up and down move within the entry's
                                // own scope (global, or its host): the
                                // scopes keep their positions apart.
                                final scope = c.commandsInScope(q.hostId);
                                final position = scope.indexWhere(
                                  (e) => e.id == q.id,
                                );
                                return Container(
                                  key: ValueKey('quick-command-row-${q.id}'),
                                  color: selected
                                      ? theme.colorScheme.primary.withValues(
                                          alpha: .1,
                                        )
                                      : null,
                                  child: InkWell(
                                    key: ValueKey('quick-command-edit-${q.id}'),
                                    onTap: () => _edit(q),
                                    child: Padding(
                                      padding: const EdgeInsets.fromLTRB(
                                        8,
                                        4,
                                        2,
                                        4,
                                      ),
                                      child: Row(
                                        children: [
                                          Expanded(
                                            child: Column(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.start,
                                              children: [
                                                Row(
                                                  children: [
                                                    Flexible(
                                                      child: Text(
                                                        q.label,
                                                        maxLines: 1,
                                                        overflow: TextOverflow
                                                            .ellipsis,
                                                        style: const TextStyle(
                                                          fontSize: 12,
                                                        ),
                                                      ),
                                                    ),
                                                    if (q.group.isNotEmpty) ...[
                                                      const SizedBox(width: 6),
                                                      DeskBadge(q.group),
                                                    ],
                                                    const SizedBox(width: 6),
                                                    DeskBadge(
                                                      q.hostId == null
                                                          ? '全局'
                                                          : _name(q.hostId),
                                                      color: q.hostId == null
                                                          ? null
                                                          : Desk.warning,
                                                    ),
                                                    if (!q.sendEnter) ...[
                                                      const SizedBox(width: 6),
                                                      const DeskBadge(
                                                        '不回车',
                                                        color: Desk.warning,
                                                      ),
                                                    ],
                                                  ],
                                                ),
                                                Text(
                                                  q.command,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontFamily: Desk.mono,
                                                    fontSize: 10,
                                                    color: theme.hintColor,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                          Tool(
                                            Icons.arrow_upward,
                                            '上移',
                                            position > 0
                                                ? () => c.move(q.id, -1)
                                                : null,
                                            key: ValueKey(
                                              'quick-command-up-${q.id}',
                                            ),
                                            size: 14,
                                          ),
                                          Tool(
                                            Icons.arrow_downward,
                                            '下移',
                                            position < scope.length - 1
                                                ? () => c.move(q.id, 1)
                                                : null,
                                            key: ValueKey(
                                              'quick-command-down-${q.id}',
                                            ),
                                            size: 14,
                                          ),
                                          Tool(
                                            Icons.delete_outline,
                                            '删除',
                                            () => _delete(q),
                                            key: ValueKey(
                                              'quick-command-delete-${q.id}',
                                            ),
                                            size: 14,
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                    ),
                    const VerticalDivider(width: 16),
                    SizedBox(
                      width: 300,
                      child: _draftId == null
                          ? Center(
                              child: Text(
                                '选择一条命令编辑，或点击“新增”。',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: theme.hintColor,
                                ),
                              ),
                            )
                          : _form(theme),
                    ),
                  ],
                ),
              ),
              if (_error != null)
                Text(
                  _error!,
                  key: const ValueKey('quick-command-error'),
                  style: TextStyle(
                    fontSize: 11,
                    color: theme.colorScheme.error,
                  ),
                ),
              if (_status != null)
                Text(
                  _status!,
                  key: const ValueKey('quick-command-status'),
                  style: TextStyle(
                    fontSize: 11,
                    color: theme.colorScheme.primary,
                  ),
                ),
              Row(
                children: [
                  if (c.error != null)
                    Expanded(
                      child: Text(
                        c.error!,
                        style: TextStyle(
                          fontSize: 11,
                          color: theme.colorScheme.error,
                        ),
                      ),
                    )
                  else
                    const Spacer(),
                  TextButton(
                    key: const ValueKey('quick-command-close'),
                    onPressed: () => Navigator.pop(context),
                    child: const Text('关闭'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// The groups the saved commands already use (every scope), each once,
  /// in a fixed order.
  List<String> get _groups => {
    for (final q in c.commands)
      if (q.group.trim().isNotEmpty) q.group.trim(),
  }.toList()..sort();

  /// The group field: free text, but the arrow (or a tap into the field)
  /// lists the groups in use; picking one fills it in. Enter with nothing
  /// highlighted reports null, which must not wipe what was typed.
  Widget _groupField() {
    final groups = _groups;
    return DropdownMenu<String>(
      key: const ValueKey('quick-command-field-group'),
      controller: _group,
      // An explicit node keeps the field editable on every platform (the
      // mobile default is a read-only select) and lets the arrow hand the
      // focus back to it for typing.
      focusNode: _groupFocus,
      // Typing highlights the first match instead of hiding the rest, so a
      // name that matches nothing does not leave an empty list.
      enableFilter: false,
      enableSearch: true,
      expandedInsets: EdgeInsets.zero,
      decorationBuilder: (_, controller) => InputDecoration(
        labelText: '分组',
        isDense: true,
        // The stock arrow claims a 40px slot under the app theme, which made
        // this field taller than the plain one and than its neighbour.
        suffixIcon: IconButton(
          tooltip: '选择已有分组',
          isSelected: controller.isOpen,
          icon: const Icon(Icons.arrow_drop_down),
          selectedIcon: const Icon(Icons.arrow_drop_up),
          onPressed: () {
            controller.isOpen ? controller.close() : controller.open();
            _groupFocus.requestFocus();
          },
        ),
        suffixIconConstraints: const BoxConstraints(
          minWidth: 34,
          minHeight: 34,
        ),
      ),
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

  Widget _form(ThemeData theme) {
    final knownHost =
        _hostId != null && widget.hosts.any((h) => h.$1 == _hostId);
    return ListView(
      key: ValueKey('quick-command-form-$_draftId'),
      padding: EdgeInsets.zero,
      children: [
        Text(
          _isNew ? '新增命令' : '编辑命令',
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 8),
        TextField(
          key: const ValueKey('quick-command-field-label'),
          controller: _label,
          decoration: const InputDecoration(
            labelText: '按钮名称',
            helperText: '留空时显示命令本身',
            isDense: true,
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: TextField(
            key: const ValueKey('quick-command-field-command'),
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
        Row(
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: _groupField(),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: DropdownButtonFormField<String?>(
                  key: ValueKey('quick-command-field-scope-$_draftId'),
                  initialValue: _hostId,
                  isExpanded: true,
                  decoration: InputDecoration(
                    labelText: '作用域',
                    isDense: true,
                    // A host that is not formally saved (a new connection
                    // not yet saved, one deleted since) cannot carry a
                    // command: said here, and refused on 保存.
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
                    const DropdownMenuItem(
                      value: null,
                      child: Text('全局 · 所有主机'),
                    ),
                    for (final (id, name) in widget.hosts)
                      DropdownMenuItem(
                        value: id,
                        child: Text(
                          name,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    if (!knownHost && _hostId != null)
                      DropdownMenuItem(
                        value: _hostId,
                        child: Text(_name(_hostId)),
                      ),
                  ],
                  onChanged: (value) => setState(() => _hostId = value),
                ),
              ),
            ),
          ],
        ),
        CompactSettingsToggle(
          child: SwitchListTile(
            key: const ValueKey('quick-command-field-enter'),
            contentPadding: EdgeInsets.zero,
            title: const Text('发送后回车', style: TextStyle(fontSize: 12)),
            subtitle: Text(
              '关闭后只输入命令文本，由你补齐参数并回车',
              style: TextStyle(fontSize: 10, color: theme.hintColor),
            ),
            value: _sendEnter,
            onChanged: (value) => setState(() => _sendEnter = value),
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            FilledButton(
              key: const ValueKey('quick-command-save'),
              onPressed: _busy ? null : _save,
              child: Text(_isNew ? '添加命令' : '保存修改'),
            ),
            const SizedBox(width: 8),
            TextButton(
              key: const ValueKey('quick-command-cancel-edit'),
              onPressed: _cancelEdit,
              child: const Text('放弃'),
            ),
          ],
        ),
      ],
    );
  }
}
