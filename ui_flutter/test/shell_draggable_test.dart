import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/shell_draggable.dart';
import 'package:hspterm/platform/touch_shell.dart';

const _source = SizedBox(width: 150, height: 50, child: Text('source'));

Future<void> _mount(
  WidgetTester tester, {
  required VoidCallback onStart,
  VoidCallback? onCanceled,
}) => tester.pumpWidget(
  MaterialApp(
    home: Scaffold(
      body: Column(
        children: [
          ShellDraggable<int>(
            key: const ValueKey('source'),
            data: 7,
            dragAnchorStrategy: pointerDragAnchorStrategy,
            onDragStarted: onStart,
            onDraggableCanceled: onCanceled == null
                ? null
                : (_, _) => onCanceled(),
            feedback: const Text('feedback', key: ValueKey('feedback')),
            childWhenDragging: const Opacity(
              opacity: .45,
              child: SizedBox(width: 150, height: 50, child: Text('carried')),
            ),
            child: _source,
          ),
          DragTarget<int>(
            key: const ValueKey('target'),
            onWillAcceptWithDetails: (_) => true,
            onAcceptWithDetails: (_) {},
            builder: (_, candidates, _) => SizedBox(
              width: 150,
              height: 60,
              child: Text('target${candidates.isNotEmpty ? '*' : ''}'),
            ),
          ),
        ],
      ),
    ),
  ),
);

/// Holds the finger down through the long-press timeout.
Future<TestGesture> _longPress(WidgetTester tester, Offset at) async {
  final gesture = await tester.startGesture(at);
  await tester.pump(kLongPressTimeout + kPressTimeout);
  return gesture;
}

Future<void> _release(WidgetTester tester, TestGesture gesture) async {
  await gesture.up();
  await tester.pumpAndSettle();
}

void main() {
  tearDown(() => touchShellOverride = null);

  testWidgets(
    'desktop: the mouse drag starts on movement, without a long press',
    (tester) async {
      touchShellOverride = false;
      var started = 0;
      await _mount(tester, onStart: () => started++);
      // A press that moves a little starts the drag at once (the SDK's
      // immediate Draggable); nothing waits for a long press.
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('source'))),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveBy(const Offset(0, 10));
      await tester.pump();
      expect(started, 1);
      expect(find.byKey(const ValueKey('feedback')), findsOneWidget);
      expect(find.text('carried'), findsOneWidget, reason: 'the dimmed copy');
      await gesture.moveTo(
        tester.getCenter(find.byKey(const ValueKey('target'))),
      );
      await tester.pump();
      expect(find.text('target*'), findsOneWidget);
      await _release(tester, gesture);
      expect(find.byKey(const ValueKey('feedback')), findsNothing);
      expect(find.text('source'), findsOneWidget, reason: 'the row is back');
      expect(started, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop: a mouse press on a bare row starts the SDK drag at once',
    (tester) async {
      touchShellOverride = false;
      var started = 0;
      await _mount(tester, onStart: () => started++);
      // On a bare row (no tap recognizer beside it in the arena) the pickup
      // comes with the press itself — the SDK's immediate Draggable, as before.
      final gesture = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('source'))),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(started, 1);
      await _release(tester, gesture);
      expect(find.text('source'), findsOneWidget);
      expect(started, 1);
    },
  );

  testWidgets(
    'touch: a finger swipe on the row scrolls the list and never starts a drag',
    (tester) async {
      touchShellOverride = true;
      var started = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              key: const ValueKey('list'),
              children: [
                for (var i = 0; i < 12; i++)
                  ShellDraggable<int>(
                    key: ValueKey('row-$i'),
                    data: i,
                    dragAnchorStrategy: pointerDragAnchorStrategy,
                    onDragStarted: () => started++,
                    feedback: Text('feedback-$i', key: ValueKey('feedback-$i')),
                    child: SizedBox(height: 60, child: Text('row $i')),
                  ),
              ],
            ),
          ),
        ),
      );
      final position = tester
          .state<ScrollableState>(find.byType(Scrollable))
          .position;
      expect(position.pixels, 0);
      expect(position.maxScrollExtent, greaterThan(0));
      expect(
        find.byKey(const ValueKey('row-11')),
        findsNothing,
        reason: 'the last row starts below the viewport',
      );
      // The swipe: down on the second row, up past it, release.
      final swipe = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('row-1'))),
      );
      await swipe.moveBy(const Offset(0, -40));
      await tester.pump();
      expect(
        started,
        0,
        reason: 'moving at once leaves the gesture to the list',
      );
      await swipe.moveBy(const Offset(0, -200));
      await tester.pump();
      await _release(tester, swipe);
      expect(started, 0, reason: 'a swipe never picks the row up');
      expect(find.byKey(const ValueKey('feedback-1')), findsNothing);
      expect(position.pixels, greaterThan(0), reason: 'the list scrolled');
      // A quick tap is still no drag.
      await tester.tap(find.text('row 4'), warnIfMissed: false);
      await tester.pump(kLongPressTimeout + kPressTimeout);
      expect(started, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'touch: a long press picks the row up (haptic, dimmed row, feedback) and drags it',
    (tester) async {
      touchShellOverride = true;
      final haptics = <MethodCall>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        haptics.add(call);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      var started = 0;
      await _mount(tester, onStart: () => started++);
      final hold = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('source'))),
      );
      // Before the long-press delay nothing happens.
      await tester.pump(kLongPressTimeout ~/ 2);
      expect(started, 0);
      expect(find.text('source'), findsOneWidget);
      await tester.pump(kLongPressTimeout ~/ 2 + kPressTimeout);
      expect(started, 1, reason: 'the held finger picks the row up');
      expect(find.byKey(const ValueKey('feedback')), findsOneWidget);
      expect(find.text('carried'), findsOneWidget, reason: 'the dimmed copy');
      expect(
        haptics.map((c) => c.method),
        contains('HapticFeedback.vibrate'),
        reason: 'a haptic click marks the pickup',
      );
      // Moving the held finger carries the drag to the target.
      await hold.moveTo(tester.getCenter(find.byKey(const ValueKey('target'))));
      await tester.pump();
      expect(find.text('target*'), findsOneWidget);
      await _release(tester, hold);
      expect(find.byKey(const ValueKey('feedback')), findsNothing);
      expect(find.text('source'), findsOneWidget, reason: 'the row is back');
      expect(started, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('touch: a long press released without moving cancels quietly', (
    tester,
  ) async {
    touchShellOverride = true;
    var started = 0, canceled = 0;
    await _mount(
      tester,
      onStart: () => started++,
      onCanceled: () => canceled++,
    );
    final hold = await _longPress(
      tester,
      tester.getCenter(find.byKey(const ValueKey('source'))),
    );
    expect(started, 1);
    await _release(tester, hold);
    expect(canceled, 1);
    expect(find.byKey(const ValueKey('feedback')), findsNothing);
    expect(find.text('source'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('touch: ShellDragTooltip leaves the long press to the drag', (
    tester,
  ) async {
    touchShellOverride = true;
    var started = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: ShellDraggable<int>(
              data: 1,
              dragAnchorStrategy: pointerDragAnchorStrategy,
              onDragStarted: () => started++,
              feedback: const Text('feedback'),
              child: const ShellDragTooltip(
                message: 'grip hint',
                child: SizedBox(width: 100, height: 40, child: Text('grip')),
              ),
            ),
          ),
        ),
      ),
    );
    final tooltip = tester.widget<Tooltip>(find.byType(Tooltip));
    expect(tooltip.message, 'grip hint', reason: 'the semantics text stays');
    expect(tooltip.triggerMode, TooltipTriggerMode.manual);
    final hold = await _longPress(tester, tester.getCenter(find.text('grip')));
    expect(
      started,
      1,
      reason: 'the drag takes the long press, not the tooltip',
    );
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('grip hint'), findsNothing, reason: 'no tooltip popup');
    await _release(tester, hold);
    expect(tester.takeException(), isNull);
  });

  testWidgets('desktop: ShellDragTooltip is the ordinary hover tooltip', (
    tester,
  ) async {
    touchShellOverride = false;
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Center(
            child: ShellDragTooltip(
              message: 'grip hint',
              child: SizedBox(width: 100, height: 40, child: Text('grip')),
            ),
          ),
        ),
      ),
    );
    final tooltip = tester.widget<Tooltip>(find.byType(Tooltip));
    expect(tooltip.message, 'grip hint');
    expect(
      tooltip.triggerMode,
      isNull,
      reason: 'the theme default (long press)',
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.text('grip')));
    await tester.pumpAndSettle();
    expect(find.text('grip hint'), findsOneWidget);
  });
}
