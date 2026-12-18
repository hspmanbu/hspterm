import 'package:flutter/material.dart';

import '../platform/local_storage.dart';
import '../workbench/local_files_model.dart';
import 'design.dart';
import 'local_files.dart';
import 'model.dart';

/// Android's download-location picker: the built-in "本地文件" list over the
/// same storage the panel browses (the app's directory, the phone's storage,
/// authorized folders) instead of the system file picker, which has no
/// directory chooser there. Returns the directory to save into, or null
/// when cancelled.
///
/// The dialog browses with a controller of its own over the workbench's
/// backend: the main panel keeps its directory, and nothing is prepared
/// twice (that would clear upload copies in-flight tasks still read).
Future<LocalDirectory?> showLocalDirectoryPicker(
  BuildContext context, {
  required WorkbenchModel model,
  String title = '选择保存位置',
  String action = '保存到此',
}) => showAppDialog<LocalDirectory>(
  context: context,
  builder: (_) => LocalDirectoryPickerDialog(
    model: model,
    initial: model.localStore.directory,
    title: title,
    action: action,
  ),
);

class LocalDirectoryPickerDialog extends StatefulWidget {
  const LocalDirectoryPickerDialog({
    super.key,
    required this.model,
    this.initial,
    required this.title,
    required this.action,
  });
  final WorkbenchModel model;
  final LocalDirectory? initial;
  final String title, action;

  @override
  State<LocalDirectoryPickerDialog> createState() =>
      _LocalDirectoryPickerDialogState();
}

class _LocalDirectoryPickerDialogState
    extends State<LocalDirectoryPickerDialog> {
  late final LocalFilesController _store = LocalFilesController(
    backend: widget.model.localStore.backend,
    prepare: false,
  );

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      await _store.start();
      final initial = widget.initial;
      if (initial != null && mounted) {
        await _store.navigate(initial, remember: false);
      }
    } on Object {
      // Reported through the controller's error banner.
    }
  }

  @override
  void dispose() {
    _store.dispose();
    super.dispose();
  }

  /// A directory the transfer queue can write by path. Authorized folders
  /// of a provider without a path are shown but cannot be a target: the
  /// queue writes filesystem paths.
  bool get _canSave => !_store.loading && _store.directory?.path != null;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return AnimatedBuilder(
      animation: _store,
      builder: (context, _) => Dialog(
        key: const ValueKey('local-directory-picker'),
        insetPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 24),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(
          width: 520,
          height: 620,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 40,
                child: Row(
                  children: [
                    const SizedBox(width: 14),
                    const Icon(Icons.download_for_offline_outlined, size: 17),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        widget.title,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    IconButton(
                      key: const ValueKey('local-picker-close'),
                      tooltip: '取消',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close, size: 17),
                    ),
                    const SizedBox(width: 6),
                  ],
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: LocalFilesPanel(
                  model: widget.model,
                  store: _store,
                  picker: true,
                ),
              ),
              Container(
                key: const ValueKey('local-picker-footer'),
                padding: const EdgeInsets.fromLTRB(14, 8, 10, 10),
                decoration: BoxDecoration(
                  color: scheme.surface,
                  border: Border(
                    top: BorderSide(color: Theme.of(context).dividerColor),
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(child: _footerText(context)),
                    const SizedBox(width: 8),
                    TextButton(
                      key: const ValueKey('local-picker-cancel'),
                      onPressed: () => Navigator.pop(context),
                      child: const Text('取消'),
                    ),
                    const SizedBox(width: 4),
                    FilledButton(
                      key: const ValueKey('local-picker-confirm'),
                      onPressed: _canSave
                          ? () => Navigator.pop(context, _store.directory)
                          : null,
                      child: Text(widget.action),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _footerText(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final directory = _store.directory;
    final path = directory?.path;
    return Text(
      directory == null
          ? '正在读取存储位置…'
          : path == null
          ? '此位置只能通过系统授权访问，无法直接保存；请选择应用内部存储、手机内部存储或 U 盘中的文件夹'
          : '保存到：$path',
      key: const ValueKey('local-picker-path'),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 11,
        color: path == null ? Desk.warning : scheme.onSurfaceVariant,
      ),
    );
  }
}
