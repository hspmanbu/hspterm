import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/terminal/backend.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/tmux_history.dart';

import 'support/fake_backend.dart';
import 'support/terminal_cleanup.dart';

class HistoryBackend extends FakeBackend implements TerminalTmuxHistoryBackend {
  final requests = <(int, int, String?, int?)>[];
  Completer<String>? hold;
  // A parked (degraded) inspector: the exact fixed refusal words.
  Object? failure;
  @override
  Future<String> tmuxHistory(
    int id,
    int generation,
    String? pane,
    int? offset,
  ) async {
    requests.add((id, generation, pane, offset));
    if (failure case final refused?) throw refused;
    return hold?.future ??
        Future.value(
          jsonEncode({
            'pane': '%2',
            'history': 200,
            'offset': offset ?? 0,
            'rows': 24,
            'available': true,
            'readonly': false,
          }),
        );
  }
}

void main() {
  test('tmux snapshot rejects positions outside retained history', () {
    expect(
      () => TmuxHistorySnapshot(
        jsonEncode({
          'pane': '%2',
          'history': 10,
          'offset': 11,
          'rows': 24,
          'available': true,
          'readonly': false,
        }),
      ),
      throwsFormatException,
    );
  });
  testWidgets(
    'remote rail seeks the same pane, coalesces drags and stops polling when hidden',
    (tester) async {
      final backend = HistoryBackend();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      c.generation = 3;
      c.tmuxReadonly = false;
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.centerRight,
                child: SizedBox(
                  width: 12,
                  height: 300,
                  child: TmuxHistoryScrollbar(controller: c),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 1));
        await tester.pump();
        expect(backend.requests, [(1, 3, null, null)]);
        backend.hold = Completer<String>();
        final rail = find.byType(TmuxHistoryScrollbar);
        await tester.tapAt(tester.getTopLeft(rail) + const Offset(6, 1));
        await tester.pump();
        expect(backend.requests.last, (1, 3, '%2', 200));
        await tester.tapAt(tester.getBottomLeft(rail) + const Offset(6, -1));
        await tester.pump();
        expect(
          backend.requests.length,
          2,
          reason: 'one outstanding query per visible tab',
        );
        final hold = backend.hold!;
        backend.hold = null;
        hold.complete(
          jsonEncode({
            'pane': '%2',
            'history': 200,
            'offset': 200,
            'rows': 24,
            'available': true,
            'readonly': false,
          }),
        );
        await tester.pump();
        await tester.pump();
        expect(backend.requests.last, (1, 3, '%2', 0));
        await c.setVisible(false);
        await tester.pump();
        final count = backend.requests.length;
        await tester.pump(const Duration(seconds: 3));
        expect(backend.requests.length, count);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );
  testWidgets(
    'a touch drag accumulates between answers, coalesces into one request and leaves copy-mode once answered',
    (tester) async {
      final backend = HistoryBackend();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      c.generation = 3;
      c.tmuxReadonly = false;
      final tracker = TmuxHistoryTracker(c);
      try {
        tracker.sync();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1));
        await tester.pump();
        expect(backend.requests, [(1, 3, null, null)]);
        expect(tracker.snapshot?.offset, 0);
        // The first delta leaves at once; the next ones add up while its
        // answer is still outstanding and leave as one position.
        backend.hold = Completer<String>();
        expect(tracker.dragBy(4), 4);
        expect(tracker.dragBy(5), 9);
        expect(tracker.dragBy(-2), 7);
        expect(backend.requests.length, 2);
        expect(backend.requests.last, (1, 3, '%2', 4));
        final held = backend.hold!;
        backend.hold = null;
        held.complete(
          jsonEncode({
            'pane': '%2',
            'history': 200,
            'offset': 4,
            'rows': 24,
            'available': true,
            'readonly': false,
          }),
        );
        await tester.pump();
        await tester.pump();
        expect(backend.requests.last, (1, 3, '%2', 7));
        expect(tracker.snapshot?.offset, 7);
        // Never below the live view, never beyond the retained history.
        expect(tracker.dragBy(-100), 0);
        expect(tracker.dragBy(1000), 200);
        await tester.pump();
        await tester.pump();
        await tester.pump();
        expect(tracker.snapshot?.offset, 200);
        tracker.dragEnd();
        // A new drag starts from the position the server reports.
        expect(tracker.dragBy(1), 200);
        // Leaving copy-mode waits for the answer of the cancel request.
        backend.hold = Completer<String>();
        var left = false;
        unawaited(tracker.leaveCopyMode().then((_) => left = true));
        await tester.pump();
        expect(backend.requests.last, (1, 3, '%2', 0));
        expect(left, isFalse);
        final cancel = backend.hold!;
        backend.hold = null;
        cancel.complete(
          jsonEncode({
            'pane': '%2',
            'history': 200,
            'offset': 0,
            'rows': 24,
            'available': true,
            'readonly': false,
          }),
        );
        await tester.pump();
        await tester.pump();
        expect(left, isTrue);
        // Without a proven snapshot (the first answer is still outstanding)
        // there is nothing to scroll with; neither for a read-only viewer,
        // which tmux never lets into copy-mode.
        final viewer = TerminalController(backend);
        await viewer.start();
        viewer.phase = 'Connected';
        viewer.generation = 3;
        viewer.tmuxReadonly = true;
        backend.hold = Completer<String>();
        final unproven = TmuxHistoryTracker(viewer);
        unproven.sync();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1));
        await tester.pump();
        expect(unproven.snapshot, isNull);
        expect(unproven.dragBy(5), isNull);
        final first = backend.hold!;
        backend.hold = null;
        first.complete(
          jsonEncode({
            'pane': '%2',
            'history': 200,
            'offset': 0,
            'rows': 24,
            'available': true,
            'readonly': true,
          }),
        );
        await tester.pump();
        await tester.pump();
        expect(unproven.snapshot?.readonly, isTrue);
        expect(unproven.dragBy(5), isNull);
        unproven.dispose();
        await closeTerminal(tester, viewer);
      } finally {
        tracker.dispose();
        await closeTerminal(tester, c);
      }
    },
  );
  testWidgets(
    'a parked inspector doubles the poll delay, keeps the proven snapshot and the pending seek, shows the reconnect hint past the limit and recovers',
    (tester) async {
      const parked = '远端检查通道未释放；已暂停检查，建议重连会话后重试';
      final backend = HistoryBackend();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      c.generation = 3;
      c.tmuxReadonly = false;
      final tracker = TmuxHistoryTracker(c);
      try {
        tracker.sync();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 1));
        await tester.pump();
        expect(backend.requests, hasLength(1));
        final proven = tracker.snapshot!;
        expect(proven.offset, 0);

        // The base 1s poll meets the parked inspector: refused, not an error.
        backend.failure = Exception(parked);
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        expect(backend.requests, hasLength(2));
        expect(tracker.snapshot, same(proven));
        expect(tracker.error, isNull);
        expect(tracker.degradedNotice, isNull);
        // Doubled: nothing before 2s, then 4s, 8s and 16s.
        await tester.pump(const Duration(milliseconds: 1499));
        expect(backend.requests, hasLength(2), reason: 'no busy loop');
        await tester.pump(const Duration(milliseconds: 501));
        expect(backend.requests, hasLength(3));
        await tester.pump(const Duration(seconds: 4));
        expect(backend.requests, hasLength(4));
        await tester.pump(const Duration(seconds: 8));
        expect(backend.requests, hasLength(5));
        await tester.pump(const Duration(seconds: 16));
        await tester.pump();
        expect(backend.requests, hasLength(6));
        // Fifth consecutive refusal: the explicit hint joins the kept snapshot.
        expect(tracker.degradedNotice, '远端检查通道未释放，建议重连会话');
        expect(
          tracker.snapshot,
          same(proven),
          reason: 'the last proven snapshot stays visible',
        );
        expect(tracker.error, isNull);

        // A seek asked meanwhile is refused too, and its position waits for
        // the backed-off poll instead of being dropped or retried hot.
        tracker.seek('%2', 50);
        await tester.pump();
        await tester.pump();
        expect(backend.requests, hasLength(7));
        expect(backend.requests.last, (1, 3, '%2', 50));
        // The already armed 32s poll stands; then the delay caps at 60s.
        await tester.pump(const Duration(seconds: 32));
        await tester.pump();
        expect(backend.requests, hasLength(8));
        expect(backend.requests.last, (
          1,
          3,
          '%2',
          50,
        ), reason: 'the pending seek rides the backed-off poll');
        await tester.pump(const Duration(seconds: 59));
        expect(backend.requests, hasLength(8));
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        expect(backend.requests, hasLength(9));
        expect(tracker.degradedNotice, '远端检查通道未释放，建议重连会话');
        expect(tracker.snapshot, same(proven));

        // The late acknowledgement retires the channel: the next poll lands
        // with the kept position, the hint clears, the base cadence returns.
        backend.failure = null;
        await tester.pump(const Duration(seconds: 60));
        await tester.pump();
        expect(backend.requests, hasLength(10));
        expect(backend.requests.last, (1, 3, '%2', 50));
        expect(tracker.snapshot?.offset, 50);
        expect(tracker.degradedNotice, isNull);
        expect(tracker.error, isNull);
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        expect(backend.requests, hasLength(11));
        expect(backend.requests.last, (1, 3, null, null));
        expect(tester.takeException(), isNull);
      } finally {
        tracker.dispose();
        await closeTerminal(tester, c);
      }
    },
  );
}
