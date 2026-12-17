import 'package:flutter/material.dart';

import 'dart:math' as math;

import 'dart:ui' show ViewFocusEvent, ViewFocusState;

import '../prototype/model.dart' show WorkPage;
import 'remote_inspection.dart';
import 'remote_inspection_panel.dart';

import '../terminal/controller.dart';
import 'model.dart';

String terminalTransportSummary(TerminalTransportInfo value) {
  final rtt = value.rttMicros == null
      ? '—'
      : '${(value.rttMicros! / 1000).toStringAsFixed(3)} ms';
  final size = value.columns == null || value.rows == null
      ? '—'
      : '${value.columns} × ${value.rows}${value.sizeLocked == true ? '（固定）' : ''}';
  return 'RTT $rtt · PTY $size';
}

class WorkbenchConnectionStatus extends StatefulWidget {
  const WorkbenchConnectionStatus({
    super.key,
    required this.model,
    this.stacked = false,
  });
  final LiveWorkbenchModel model;

  /// Touch shell layout: the status grows downwards instead of squeezing
  /// both texts into one row. The resource sample, when on, takes a row of
  /// its own at the whole width (a phone had no room for it beside the
  /// connection details), the connection details sit under it; a line
  /// longer than the bar wraps (the full text is in its tooltip too).
  /// Desktop keeps the single row.
  final bool stacked;
  @override
  State<WorkbenchConnectionStatus> createState() =>
      _WorkbenchConnectionStatusState();
}

class _WorkbenchConnectionStatusState extends State<WorkbenchConnectionStatus>
    with WidgetsBindingObserver {
  LiveWorkbenchModel get model => widget.model;
  RemoteInspectionController? _inspection;
  bool _foreground = true, _focused = true, _queued = false;
  @override
  void initState() {
    super.initState();
    _foreground =
        WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    model.addListener(_syncLater);
    _syncLater();
  }

  @override
  void didUpdateWidget(covariant WorkbenchConnectionStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.model, model)) {
      oldWidget.model.removeListener(_syncLater);
      model.addListener(_syncLater);
    }
    _syncLater();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    _syncLater();
  }

  @override
  void didChangeViewFocus(ViewFocusEvent event) {
    _focused = event.state == ViewFocusState.focused;
    _syncLater();
  }

  void _syncLater() {
    if (_queued || !mounted) return;
    _queued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _queued = false;
      if (!mounted) return;
      final focus = model.focus;
      final target = focus is LiveTerminalSession ? focus.inspection : null;
      if (!identical(target, _inspection)) {
        _inspection?.setActive(false);
        _inspection = target;
      }
      target?.setActive(
        _foreground &&
            _focused &&
            !model.isClosing &&
            model.page == WorkPage.workspace &&
            !model.startPage,
      );
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    model.removeListener(_syncLater);
    WidgetsBinding.instance.removeObserver(this);
    _inspection?.setActive(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    Widget label(String text) => Tooltip(
      message:
          '$text\nRTT 取自当前 SSH 心跳成功 ACK，包含本机排队与当前 SSH 路线。不额外探测；关闭心跳、旧兼容模式或尚无有效样本显示 —。资源检查使用原连接的独立通道。',
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Text(
          text,
          key: const ValueKey('workbench-connection-status'),
          maxLines: 1,
          style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
        ),
      ),
    );
    final source = model.focus;
    if (source is! LiveTerminalSession) {
      return Align(
        alignment: Alignment.centerRight,
        child: Text(
          '未选择终端',
          key: const ValueKey('workbench-connection-status'),
          maxLines: 1,
          style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
        ),
      );
    }
    return ValueListenableBuilder<TerminalTransportInfo>(
      valueListenable: source.controller.transportInfo,
      builder: (context, value, _) => ListenableBuilder(
        listenable: source.inspection,
        builder: (context, _) {
          final inspection = source.inspection;
          final sample = inspection.summary;
          final resource = sample?.label;
          final details =
              '${source.statusLabel} · ${terminalTransportSummary(value)}';
          final resourceText = inspection.error != null
              ? '资源采样已暂停'
              : resource == null
              ? '资源采样中…'
              : inspection.sampleDelayed
              ? '$resource · 延迟'
              : resource;
          final resourceTooltip = <String>[
            ?inspection.error,
            if (sample != null) ...[
              sample.label,
              if (inspection.sampleDelayed) '检查通道繁忙，显示上次样本',
              if (sample.availabilityDetails.isNotEmpty)
                sample.availabilityDetails,
              if (sample.sample.network.isNotEmpty &&
                  sample.sample.network != 'legacy')
                '默认出口：${sample.sample.network}',
              '服务器接收↓ / 发送↑，包含网卡全部流量。与 iftop 比较时请选择同一网卡。',
            ] else if (inspection.error == null)
              '资源采样中',
          ].join('\n');
          final showResource =
              inspection.metrics ||
              resource != null ||
              inspection.error != null;
          if (widget.stacked) {
            return _stacked(
              context,
              source,
              details,
              resourceText,
              resourceTooltip,
              showResource,
            );
          }
          return LayoutBuilder(
            builder: (context, constraints) {
              double width(String text) {
                final painter = TextPainter(
                  text: TextSpan(
                    text: text,
                    style: DefaultTextStyle.of(context).style
                        .copyWith(fontSize: 12),
                  ),
                  textDirection: Directionality.of(context),
                  textScaler: MediaQuery.textScalerOf(context),
                  maxLines: 1,
                )..layout();
                final result = painter.width + 2;
                painter.dispose();
                return result;
              }

              final space = constraints.maxWidth;
              if (space < 32) return label(details);
              final connectionWidth = math.min(
                width(details),
                showResource ? space * .65 : math.max(0.0, space - 23),
              );
              final resourceWidth = math.max(
                0.0,
                math.min(width(resourceText), space - connectionWidth - 12),
              );
              return Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  if (showResource) ...[
                    SizedBox(
                      width: resourceWidth,
                      child: InkWell(
                        key: const ValueKey('remote-inspection-status'),
                        onTap: () => showRemoteInspection(context, source),
                        child: Tooltip(
                          message: resourceTooltip,
                          child: SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            reverse: true,
                            child: Text(
                              resourceText,
                              maxLines: 1,
                              style: TextStyle(
                                fontSize: 12,
                                color: Theme.of(context).hintColor,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                  ] else ...[
                    InkWell(
                      key: const ValueKey('remote-inspection-status'),
                      onTap: () => showRemoteInspection(context, source),
                      child: const Icon(Icons.monitor_heart_outlined, size: 15),
                    ),
                    const SizedBox(width: 8),
                  ],
                  SizedBox(width: connectionWidth, child: label(details)),
                ],
              );
            },
          );
        },
      ),
    );
  }

  /// The touch shell layout (see [WorkbenchConnectionStatus.stacked]):
  /// with sampling on, the sample is the first row and the connection
  /// details the second; with it off, one row of details behind the monitor
  /// icon that opens the panel. Both rows take the whole bar width and
  /// wrap beyond it (the bar grows with them).
  Widget _stacked(
    BuildContext context,
    LiveTerminalSession source,
    String details,
    String resourceText,
    String resourceTooltip,
    bool showResource,
  ) {
    final hint = TextStyle(fontSize: 12, color: Theme.of(context).hintColor);
    final lineStyle = DefaultTextStyle.of(context).style.merge(hint);
    final detailsTooltip =
        '$details\nRTT 取自当前 SSH 心跳成功 ACK，包含本机排队与当前 SSH 路线。不额外探测；关闭心跳、旧兼容模式或尚无有效样本显示 —。资源检查使用原连接的独立通道。';
    // Both lines wrap inside the bar's width: the touch bar is as tall as
    // it needs, and at a large interface scale a phone's bar is too narrow
    // for the details on one line — ellipsis there hid the PTY size.
    Widget text(String value, String tooltip, {Key? key}) => Tooltip(
      message: tooltip,
      child: Text(value, key: key, softWrap: true, style: lineStyle),
    );
    Widget monitor(Widget child) => InkWell(
      key: const ValueKey('remote-inspection-status'),
      onTap: () => showRemoteInspection(context, source),
      child: child,
    );
    const heart = Icon(Icons.monitor_heart_outlined, size: 15);
    // The flexible text makes the row span the bar's width; the end
    // alignment keeps the details at its right edge like the desktop's.
    final detailsLine = Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        if (!showResource) ...[heart, const SizedBox(width: 8)],
        Flexible(
          child: text(
            details,
            detailsTooltip,
            key: const ValueKey('workbench-connection-status'),
          ),
        ),
      ],
    );
    if (!showResource) return monitor(detailsLine);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        monitor(
          Row(
            children: [
              heart,
              const SizedBox(width: 8),
              Expanded(child: text(resourceText, resourceTooltip)),
            ],
          ),
        ),
        const SizedBox(height: 2),
        detailsLine,
      ],
    );
  }
}
