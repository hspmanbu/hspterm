import 'package:flutter/material.dart';

import '../workbench/model.dart';
import 'model.dart';

/// The downloads in progress across the workbench for the touch shell's
/// SFTP footer: how many, and their summed speed from the queue's own
/// three-second estimate (null while no sample exists yet). The mock
/// prototype has active download tasks but no rate.
({int count, double? bytesPerSecond}) activeDownloads(WorkbenchModel model) {
  if (model is LiveWorkbenchModel) {
    var count = 0;
    double? speed;
    for (final task in model.transferTasks) {
      if (task.upload || !task.busy) continue;
      count++;
      final rate = model.transferRates[task.id]?.bytesPerSecond;
      if (rate != null) speed = (speed ?? 0) + rate;
    }
    return (count: count, bytesPerSecond: speed);
  }
  final active = model.transfers.where(
    (t) => !t.upload && t.state == TransferState.active,
  );
  return (count: active.length, bytesPerSecond: null);
}

/// Bytes per second in the queue's units (KiB / MiB), like its tiles.
String downloadSpeedLabel(double bytesPerSecond) => bytesPerSecond < 1048576
    ? '${(bytesPerSecond / 1024).toStringAsFixed(1)} KiB/s'
    : '${(bytesPerSecond / 1048576).toStringAsFixed(1)} MiB/s';

/// Android SFTP panel footer while files are downloading: the number of
/// downloads, their live speed, and a text button to the transfer queue.
/// Hidden the moment nothing downloads (desktop has its queue beside the
/// files and needs no footer). Nothing here starts, stops or reconnects.
class TouchDownloadLine extends StatelessWidget {
  const TouchDownloadLine({super.key, required this.model});
  final WorkbenchModel model;

  @override
  Widget build(BuildContext context) {
    final downloads = activeDownloads(model);
    if (downloads.count == 0) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final speed = downloads.bytesPerSecond;
    return Container(
      key: const ValueKey('sftp-download-line'),
      height: 30,
      padding: const EdgeInsets.only(left: 10),
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        border: Border(top: BorderSide(color: Theme.of(context).dividerColor)),
      ),
      child: Row(
        children: [
          Icon(Icons.download_outlined, size: 15, color: scheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '正在下载 ${downloads.count} 个文件'
              '${speed == null ? '' : ' · ${downloadSpeedLabel(speed)}'}',
              key: const ValueKey('sftp-download-text'),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
            ),
          ),
          TextButton(
            key: const ValueKey('sftp-download-queue'),
            onPressed: model.queueToggle,
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 26),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            ),
            child: const Text('查看传输队列', style: TextStyle(fontSize: 11)),
          ),
        ],
      ),
    );
  }
}
