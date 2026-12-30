import 'package:flutter/material.dart';

import '../prototype/design.dart';
import '../prototype/model.dart';

/// Folder picker for a same-host move: it opens at the remote root with its
/// folders, walks into one at a tap and confirms the directory shown. Only
/// folders are offered; the listing comes from [listFolders] (the live
/// model's independent directory read, or the prototype's memory).
///
/// Nothing moves here: the chosen path is returned to the caller, which
/// then submits the move against the frozen selection. The 本地文件 panel's
/// "发送到 SFTP…" reuses the walker for an upload target: [initialPath] is
/// where it opens (the directory chosen last on that host), [title] and
/// [note] say what the choice is for.
Future<String?> showRemoteMoveTarget(
  BuildContext context, {
  required String hostLabel,
  required int count,
  required Future<List<DemoFile>> Function(String path) listFolders,
  String? initialPath,
  String? title,
  String? note,
  String? confirmLabel,
}) => showAppDialog<String>(
  context: context,
  barrierDismissible: true,
  builder: (_) => RemoteMoveTargetDialog(
    hostLabel: hostLabel,
    count: count,
    listFolders: listFolders,
    initialPath: initialPath,
    title: title,
    note: note,
    confirmLabel: confirmLabel,
  ),
);

class RemoteMoveTargetDialog extends StatefulWidget {
  const RemoteMoveTargetDialog({
    super.key,
    required this.hostLabel,
    required this.count,
    required this.listFolders,
    this.initialPath,
    this.title,
    this.note,
    this.confirmLabel,
  });
  final String hostLabel;
  final int count;
  final Future<List<DemoFile>> Function(String path) listFolders;

  /// Where the walker opens; the remote root when null or gone.
  final String? initialPath;

  /// The title, the line under it and the confirm button's label; the
  /// move's wording when null.
  final String? title, note, confirmLabel;

  @override
  State<RemoteMoveTargetDialog> createState() => _RemoteMoveTargetDialogState();
}

class _RemoteMoveTargetDialogState extends State<RemoteMoveTargetDialog> {
  String _path = '/';
  List<DemoFile> _folders = const [];
  bool _loading = true;
  String? _error;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _open(_startPath);
  }

  String get _startPath {
    final initial = widget.initialPath;
    return initial != null && initial.startsWith('/') ? initial : '/';
  }

  Future<void> _open(String path) async {
    final request = ++_request;
    setState(() {
      _path = path;
      _loading = true;
      _error = null;
    });
    try {
      final listed = await widget.listFolders(path);
      if (!mounted || request != _request) return;
      final folders = listed.where((f) => f.folder && !f.symlink).toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
      setState(() {
        _folders = folders;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || request != _request) return;
      // A remembered start that is gone (a directory deleted since) opens
      // the root instead of showing an error the user did not cause.
      if (path != '/' && path == widget.initialPath) {
        _open('/');
        return;
      }
      setState(() {
        _loading = false;
        _error = error is StateError ? error.message : '$error';
      });
    }
  }

  void _up() {
    if (_loading || _path == '/') return;
    final slash = _path.lastIndexOf('/');
    _open(slash <= 0 ? '/' : _path.substring(0, slash));
  }

  @override
  Widget build(BuildContext context) {
    final parts = _path.split('/').where((s) => s.isNotEmpty).toList();
    return PopScope(
      canPop: !_loading,
      child: AlertDialog(
        scrollable: true,
        title: Text(
          widget.title ?? '移动 ${widget.count} 项到…',
          style: const TextStyle(fontSize: 17),
        ),
        content: SizedBox(
          width: 420,
          height: 360,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                widget.note ?? '在 ${widget.hostLabel} 本机移动；同名目标不覆盖。',
                key: const ValueKey('remote-move-target-host'),
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).hintColor,
                ),
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Tool(
                    Icons.arrow_upward,
                    '上一级',
                    _loading || _path == '/' ? null : _up,
                    key: const ValueKey('remote-move-target-up'),
                    size: 15,
                  ),
                  Expanded(
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      reverse: true,
                      child: Row(
                        key: const ValueKey('remote-move-target-path'),
                        children: [
                          InkWell(
                            onTap: _loading ? null : () => _open('/'),
                            child: const Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 6,
                              ),
                              child: Text('/'),
                            ),
                          ),
                          for (var i = 0; i < parts.length; i++) ...[
                            const Icon(Icons.chevron_right, size: 13),
                            InkWell(
                              onTap: _loading
                                  ? null
                                  : () => _open(
                                      '/${parts.take(i + 1).join('/')}',
                                    ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 6,
                                ),
                                child: Text(parts[i]),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              const Divider(height: 12),
              Expanded(
                child: _loading
                    ? const Center(
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : _error != null
                    ? Text(
                        _error!,
                        key: const ValueKey('remote-move-target-error'),
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      )
                    : _folders.isEmpty
                    ? const Center(child: Text('此目录没有子文件夹'))
                    : ListView.builder(
                        itemCount: _folders.length,
                        itemBuilder: (_, index) {
                          final folder = _folders[index];
                          return ListTile(
                            key: ValueKey(
                              'remote-move-target-folder-${folder.name}',
                            ),
                            dense: true,
                            leading: const Icon(
                              Icons.folder_outlined,
                              size: 18,
                              color: Desk.warning,
                            ),
                            title: Text(
                              folder.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: const Icon(Icons.chevron_right, size: 16),
                            onTap: () => _open(
                              _path == '/'
                                  ? '/${folder.name}'
                                  : '$_path/${folder.name}',
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _loading ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('remote-move-target-confirm'),
            onPressed: _loading ? null : () => Navigator.pop(context, _path),
            child: Text(widget.confirmLabel ?? '移动到此处'),
          ),
        ],
      ),
    );
  }
}
