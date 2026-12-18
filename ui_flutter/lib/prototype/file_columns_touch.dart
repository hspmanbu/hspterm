import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'design.dart';

/// Column-width bounds of the file lists (SFTP and 本地文件), shared by the
/// desktop grips and the touch shell's three resize paths.
const fileColumnMinWidth = 70.0, fileColumnMaxWidth = 500.0;

/// Half-width of the column-resize hot zone around a column boundary of the
/// file lists (touch shell): the 12dp inside a header cell next to its
/// left or right edge adjust the width; the rest of the cell sorts.
const touchColumnResizeZone = 12.0;

/// Which edge of a header cell a point sits by.
enum TouchColumnEdge { leading, trailing }

/// The resize zone a point at [dx] (inside a header cell [width] wide) falls
/// into, or null when the point is in the sorting area.
TouchColumnEdge? touchColumnResizeEdge(double dx, double width) {
  if (dx <= touchColumnResizeZone) return TouchColumnEdge.leading;
  if (dx >= width - touchColumnResizeZone) return TouchColumnEdge.trailing;
  return null;
}

/// The column a resize of [cell]'s [edge] adjusts: the cell itself at its
/// trailing edge, the column before it at its leading edge (a boundary
/// belongs to the column on its left, from either side). Null when there is
/// nothing to the left (the first column's leading edge).
String? touchResizeTargetColumn(
  List<String> columns,
  String cell,
  TouchColumnEdge edge,
) {
  if (edge == TouchColumnEdge.trailing) return cell;
  final index = columns.indexOf(cell);
  return index > 0 ? columns[index - 1] : null;
}

double clampFileColumnWidth(double width) =>
    width.clamp(fileColumnMinWidth, fileColumnMaxWidth);

/// A pointer that drives one column boundary: started, moved, ended.
typedef TouchColumnResizeCallbacks = ({
  void Function(BuildContext strip) start,
  void Function(double dx) delta,
  void Function() end,
});

/// The invisible hot zone at one edge of a header cell (touch shell). A
/// drag starting here resizes the boundary's column wherever the finger
/// goes afterwards; a plain tap here does nothing (it is not a sort).
class TouchColumnResizeZone extends StatelessWidget {
  const TouchColumnResizeZone({
    super.key,
    required this.edge,
    required this.callbacks,
  });
  final TouchColumnEdge edge;
  final TouchColumnResizeCallbacks callbacks;

  @override
  Widget build(BuildContext context) => Positioned(
    left: edge == TouchColumnEdge.leading ? 0 : null,
    right: edge == TouchColumnEdge.trailing ? 0 : null,
    top: 0,
    bottom: 0,
    width: touchColumnResizeZone,
    child: GestureDetector(
      key: ValueKey('touch-column-zone-${edge.name}'),
      behavior: HitTestBehavior.opaque,
      onHorizontalDragStart: (_) => callbacks.start(context),
      onHorizontalDragUpdate: (d) => callbacks.delta(d.delta.dx),
      onHorizontalDragEnd: (_) => callbacks.end(),
      onHorizontalDragCancel: callbacks.end,
      child: const SizedBox.expand(),
    ),
  );
}

/// The visible handle of the adjust-column-width mode (touch shell): a
/// short pill on every column boundary, dragged to resize the column on its
/// left. [left] is the boundary's x inside the header row.
class TouchColumnHandle extends StatelessWidget {
  const TouchColumnHandle({
    super.key,
    required this.left,
    required this.callbacks,
  });
  final double left;
  final TouchColumnResizeCallbacks callbacks;

  static const width = 28.0;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Positioned(
      left: left - width / 2,
      top: 0,
      bottom: 0,
      width: width,
      child: Semantics(
        label: '调整列宽',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: (_) => callbacks.start(context),
          onHorizontalDragUpdate: (d) => callbacks.delta(d.delta.dx),
          onHorizontalDragEnd: (_) => callbacks.end(),
          onHorizontalDragCancel: callbacks.end,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: scheme.primary.withValues(alpha: .12),
              border: Border(
                left: BorderSide(color: scheme.primary.withValues(alpha: .35)),
                right: BorderSide(color: scheme.primary.withValues(alpha: .35)),
              ),
            ),
            child: Center(
              child: Container(
                width: 4,
                height: 18,
                decoration: BoxDecoration(
                  color: scheme.primary,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The separator between two header cells (touch shell). The desktop
/// header draws its dividers as part of the 7px resize grips; the touch
/// header has no grips (its zones and handles live inside the cells), so
/// without this line the columns ran together into one band. It sits on
/// the boundary's last pixel, paints only — the resize zones beneath and
/// the handles above take the touches — and stays under the handles of
/// the adjust mode.
class TouchColumnDivider extends StatelessWidget {
  const TouchColumnDivider({super.key, required this.left});
  final double left;

  static const width = 1.0;

  @override
  Widget build(BuildContext context) => Positioned(
    left: left - width,
    top: 0,
    bottom: 0,
    width: width,
    child: IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(color: Theme.of(context).dividerColor),
      ),
    ),
  );
}

/// The reference line of a column resize (touch shell): a vertical line
/// through the whole list at the boundary being dragged.
class TouchColumnGuide extends StatelessWidget {
  const TouchColumnGuide({super.key, required this.x});
  final double x;

  @override
  Widget build(BuildContext context) => Positioned(
    left: x - 1,
    top: 0,
    bottom: 0,
    child: IgnorePointer(
      child: Container(
        key: const ValueKey('touch-column-guide'),
        width: 2,
        color: Theme.of(context).colorScheme.primary,
      ),
    ),
  );
}

/// One row of the 列设置 dialog: the column's name, − / + buttons and a
/// slider, all sized for a car's touchscreen.
class FileColumnWidthRow extends StatelessWidget {
  const FileColumnWidthRow({
    super.key,
    required this.id,
    required this.label,
    required this.width,
    required this.onChanged,
  });
  final String id, label;
  final double width;
  final ValueChanged<double> onChanged;

  static const step = 20.0;

  @override
  Widget build(BuildContext context) {
    final value = clampFileColumnWidth(width);
    return Row(
      children: [
        SizedBox(
          width: 84,
          child: Text(label, style: const TextStyle(fontSize: 13)),
        ),
        IconButton(
          key: ValueKey('column-width-minus-$id'),
          tooltip: '变窄',
          iconSize: 22,
          onPressed: value <= fileColumnMinWidth
              ? null
              : () => onChanged(clampFileColumnWidth(value - step)),
          icon: const Icon(Icons.remove_circle_outline),
        ),
        SizedBox(
          width: 52,
          child: Text(
            '${value.round()}',
            key: ValueKey('column-width-value-$id'),
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 13, fontFamily: Desk.mono),
          ),
        ),
        IconButton(
          key: ValueKey('column-width-plus-$id'),
          tooltip: '变宽',
          iconSize: 22,
          onPressed: value >= fileColumnMaxWidth
              ? null
              : () => onChanged(clampFileColumnWidth(value + step)),
          icon: const Icon(Icons.add_circle_outline),
        ),
        Expanded(
          child: Slider(
            key: ValueKey('column-width-slider-$id'),
            value: value,
            min: fileColumnMinWidth,
            max: fileColumnMaxWidth,
            divisions: ((fileColumnMaxWidth - fileColumnMinWidth) / 10).round(),
            label: '${value.round()}',
            onChanged: onChanged,
          ),
        ),
      ],
    );
  }
}

/// 更多 → 列设置 (touch shell): every column's width with − / + buttons and
/// a slider — the fallback for fingers that miss the 12dp zones. Returns
/// the widths to apply, or null when cancelled.
Future<Map<String, double>?> showFileColumnWidthsDialog(
  BuildContext context, {
  required List<String> columns,
  required Map<String, String> labels,
  required Map<String, double> widths,
  required Map<String, double> defaults,
}) async {
  final draft = Map<String, double>.of(widths);
  return showAppDialog<Map<String, double>>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (dialog, update) => AlertDialog(
        scrollable: true,
        title: const Text('列设置'),
        content: SizedBox(
          width: 380,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                '拖动滑块或用 − / + 调整每列宽度；也可以长按表头拖动列边界的把手。',
                style: TextStyle(fontSize: 11),
              ),
              const SizedBox(height: 8),
              for (final id in columns)
                FileColumnWidthRow(
                  key: ValueKey('column-width-row-$id'),
                  id: id,
                  label: labels[id] ?? id,
                  width: draft[id] ?? defaults[id] ?? 90,
                  onChanged: (value) => update(() => draft[id] = value),
                ),
            ],
          ),
        ),
        actions: [
          TextButton(
            key: const ValueKey('column-widths-reset'),
            onPressed: () => update(() {
              for (final id in columns) {
                draft[id] = defaults[id] ?? 90;
              }
            }),
            child: const Text('默认宽度'),
          ),
          TextButton(
            key: const ValueKey('column-widths-cancel'),
            onPressed: () => Navigator.pop(dialog),
            child: const Text('取消'),
          ),
          FilledButton(
            key: const ValueKey('column-widths-apply'),
            onPressed: () => Navigator.pop(dialog, Map.of(draft)),
            child: const Text('应用'),
          ),
        ],
      ),
    ),
  );
}

/// Haptic tick at the start of a column resize drag (touch shell).
Future<void> touchColumnHaptic() => HapticFeedback.selectionClick();
