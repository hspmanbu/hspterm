import 'dart:convert';

import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/remote_inspection.dart';

import 'transfer_connection_selection_test.dart' show session;
import 'support/terminal_cleanup.dart';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/workbench/connection_status.dart';

import 'support/fake_backend.dart';

class _StatusModel extends LiveWorkbenchModel {
  _StatusModel(this.source);
  final LiveTerminalSession source;
  @override
  LiveTerminalSession get focus => source;
}

void main() {
  testWidgets(
    'connection stays at far right with resource immediately left; both scroll',
    (tester) async {
      final source = session('Fixture', 1, 4);
      final model = _StatusModel(source);
      source.inspection.metrics = true;
      source.inspection.summary = RemoteResourceSummary(
        RemoteResourceSample.parse(
          jsonEncode({
            'version': 1,
            'boot': '01234567-89ab-cdef-0123-456789abcdef',
            'millis': 1000,
            'cpu_total': 100,
            'cpu_idle': 20,
            'memory_total': 1024,
            'memory_available': 256,
            'disk_total': 2048,
            'disk_available': 512,
            'rx': 1024,
            'tx': 512,
          }),
        ),
        null,
      );
      try {
        for (final width in [760.0, 420.0]) {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SizedBox(
                  width: width,
                  height: 34,
                  child: WorkbenchConnectionStatus(model: model),
                ),
              ),
            ),
          );
          await tester.pump();
          final resource = find.descendant(
            of: find.byKey(const ValueKey('remote-inspection-status')),
            matching: find.byType(SingleChildScrollView),
          );
          expect(resource, findsOneWidget);
          final connectionView = find.ancestor(
            of: find.byKey(const ValueKey('workbench-connection-status')),
            matching: find.byType(SingleChildScrollView),
          );
          expect(
            tester.getRect(connectionView).right,
            closeTo(
              tester.getRect(find.byType(WorkbenchConnectionStatus)).right,
              1,
            ),
          );
          expect(
            tester.getRect(resource).right,
            closeTo(tester.getRect(connectionView).left - 12, 1),
          );
          expect(find.textContaining('内存 75%'), findsOneWidget);
          final connection = tester.widget<Text>(
            find.byKey(const ValueKey('workbench-connection-status')),
          );
          expect(connection.overflow, isNot(TextOverflow.ellipsis));
          expect(connection.data, isNot(contains('任务')));
          expect(connection.data, isNot(contains('终端')));
          expect(tester.takeException(), isNull);
        }
      } finally {
        await tester.pumpWidget(const SizedBox());
        await drainAsync(tester, model.shutdown());
        model.dispose();
        await closeTerminal(tester, source.controller);
        source.disposeInspection();
      }
    },
  );

  testWidgets(
    'touch shell: the sample gets its own full-width row, the connection details sit under it, nothing is squeezed away',
    (tester) async {
      final source = session('Fixture', 1, 4);
      final model = _StatusModel(source);
      source.inspection.metrics = true;
      source.inspection.summary = RemoteResourceSummary(
        RemoteResourceSample.parse(
          jsonEncode({
            'version': 1,
            'boot': '01234567-89ab-cdef-0123-456789abcdef',
            'millis': 1000,
            'cpu_total': 100,
            'cpu_idle': 20,
            'memory_total': 1024,
            'memory_available': 256,
            'disk_total': 2048,
            'disk_available': 512,
            'rx': 1024,
            'tx': 512,
          }),
        ),
        null,
      );
      try {
        RenderParagraph paragraph(Finder text) =>
            tester.renderObject<RenderParagraph>(text);
        // The test font is a square 1em per glyph, far wider than the real
        // one: at a phone bar's width (480 minus padding) the whole sample
        // still reads in full; narrower bars ellipsize instead of overflowing.
        for (final width in [456.0, 360.0]) {
          final fits = width >= 450;
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Align(
                  alignment: Alignment.topRight,
                  child: SizedBox(
                    width: width,
                    child: WorkbenchConnectionStatus(
                      model: model,
                      stacked: true,
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          final bar = find.byType(WorkbenchConnectionStatus);
          final resource = find.byKey(
            const ValueKey('remote-inspection-status'),
          );
          final connection = find.byKey(
            const ValueKey('workbench-connection-status'),
          );
          // Two rows: the sample above, the details below; both right-aligned
          // to the bar's edge, the sample as wide as the bar.
          expect(
            tester.getRect(resource).bottom,
            lessThanOrEqualTo(tester.getRect(connection).top),
          );
          expect(tester.getRect(resource).left, tester.getRect(bar).left);
          expect(
            tester.getRect(connection).right,
            closeTo(tester.getRect(bar).right, 1),
          );
          final sample = paragraph(
            find.descendant(of: resource, matching: find.byType(Text)),
          );
          final label = sample.text.toPlainText();
          // No second sample yet: CPU and rates read —, memory and disk
          // are single-sample values.
          expect(label, 'CPU — · 内存 75% · 根盘 75% · 收↓— 发↑—');
          // The whole sample reads in full at a phone bar's width; a
          // narrower bar (a large interface scale) wraps the line instead
          // of ellipsizing it — nothing of the sample is hidden.
          expect(sample.didExceedMaxLines, isFalse, reason: 'width $width');
          expect(
            sample.size.height,
            fits
                ? lessThanOrEqualTo(sample.preferredLineHeight + 1)
                : greaterThan(sample.preferredLineHeight * 1.5),
            reason: 'a narrow bar wraps, a wide one keeps one line',
          );
          expect(
            tester.getRect(connection).top - tester.getRect(resource).bottom,
            lessThan(6),
            reason: 'one compact status, not two rows of padding',
          );
          expect(tester.takeException(), isNull);
        }
        // Sampling off: one row of details behind the monitor icon, the bar
        // back to the desktop's height.
        source.inspection.metrics = false;
        source.inspection.summary = null;
        source.inspection.notifyListeners();
        await tester.pump();
        final bar = find.byType(WorkbenchConnectionStatus);
        expect(tester.getSize(bar).height, lessThanOrEqualTo(34));
        expect(find.textContaining('CPU'), findsNothing);
        expect(find.byIcon(Icons.monitor_heart_outlined), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await drainAsync(tester, model.shutdown());
        model.dispose();
        await closeTerminal(tester, source.controller);
        source.disposeInspection();
      }
    },
  );

  test('RTT is explicit about unknown samples and PTY dimensions come from accepted frames', () {
    expect(
      terminalTransportSummary((
        rttMicros: null,
        columns: null,
        rows: null,
        sizeLocked: null,
      )),
      'RTT — · PTY —',
    );
    expect(
      terminalTransportSummary((
        rttMicros: 1250,
        columns: 132,
        rows: 42,
        sizeLocked: true,
      )),
      'RTT 1.250 ms · PTY 132 × 42（固定）',
    );
  });
  testWidgets(
    'latency updates neither repaint terminal listeners nor pull frames; old generation ignored and disconnect clears sample',
    (tester) async {
      late FakeBackend b;
      late TerminalController c;
      await tester.runAsync(() async {
        b = FakeBackend();
        c = TerminalController(b);
        await c.start();
      });
      c.phase = 'Connected';
      c.generation = 7;
      var terminalNotifications = 0, metricsNotifications = 0;
      c.addListener(() => terminalNotifications++);
      c.transportInfo.addListener(() => metricsNotifications++);
      try {
        c.applyFrame(fixture());
        terminalNotifications = 0;
        metricsNotifications = 0;
        final frames = b.frames;
        b.events.add(
          const rust.BridgeEvent(
            kind: 'latency',
            generation: 7,
            requestId: 0,
            rttMicros: 1500,
          ),
        );
        await tester.pump();
        expect(c.transportInfo.value.rttMicros, 1500);
        expect(metricsNotifications, 1);
        expect(terminalNotifications, 0);
        expect(b.frames, frames);
        b.events.add(
          const rust.BridgeEvent(
            kind: 'latency',
            generation: 7,
            requestId: 0,
            rttMicros: 1500,
          ),
        );
        await tester.pump();
        expect(metricsNotifications, 1);
        b.events.add(
          const rust.BridgeEvent(
            kind: 'latency',
            generation: 6,
            requestId: 0,
            rttMicros: 999999,
          ),
        );
        await tester.pump();
        expect(c.transportInfo.value.rttMicros, 1500);
        b.events.add(
          const rust.BridgeEvent(
            kind: 'status',
            generation: 7,
            requestId: 0,
            text: 'Disconnected',
          ),
        );
        await tester.pump();
        expect(c.transportInfo.value.rttMicros, isNull);
        expect(c.transportInfo.value.columns, c.metadata!.columns);
        expect(c.transportInfo.value.rows, c.metadata!.rows);
      } finally {
        await tester.runAsync(() async {
          await c.shutdown();
          c.dispose();
        });
      }
    },
  );
  testWidgets(
    'accepted unchanged dimensions do not invalidate status metrics and compact scaled text stays within its row',
    (tester) async {
      late FakeBackend b;
      late TerminalController c;
      await tester.runAsync(() async {
        b = FakeBackend();
        c = TerminalController(b);
        await c.start();
      });
      try {
        c.applyFrame(fixture());
        var changes = 0;
        c.transportInfo.addListener(() => changes++);
        c.applyFrame(fixture(line: 'other!'));
        expect(changes, 0);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: MediaQuery(
                data: const MediaQueryData(textScaler: TextScaler.linear(1.5)),
                child: Row(
                  children: [
                    const Text('HSPTerm'),
                    Expanded(
                      child: ValueListenableBuilder<TerminalTransportInfo>(
                        valueListenable: c.transportInfo,
                        builder: (context, value, _) => Text(
                          terminalTransportSummary(value),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      } finally {
        await tester.runAsync(() async {
          await c.shutdown();
          c.dispose();
        });
      }
    },
  );
}
