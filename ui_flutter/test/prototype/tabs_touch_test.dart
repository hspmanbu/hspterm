import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/tabs.dart';

/// Pixel-class phone: 1080x1920 at 420dpi is ~411x731 logical pixels.
const _portrait = Size(411, 731);

Future<void> _mount(
  WidgetTester tester,
  WorkbenchModel model, {
  Size size = _portrait,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const task = MethodChannel('hspterm/android_task');
  messenger.setMockMethodCallHandler(task, (call) async => true);
  addTearDown(() => messenger.setMockMethodCallHandler(task, null));
  await tester.pumpWidget(
    PrototypeApp(
      model: model,
      terminalBuilder: (_, _) =>
          const SizedBox.expand(key: ValueKey('fake-terminal')),
    ),
  );
  await tester.pumpAndSettle();
}

/// Six sessions with the first tab selected: more cards than a phone strip
/// shows, and the strip starts at its left edge.
WorkbenchModel _sixTabs() {
  final m = WorkbenchModel()..demo();
  m.openHost(m.hosts[2]);
  m.openHost(m.hosts[0]);
  m.openHost(m.hosts[1]);
  m.selectTab(m.tabs.first.id);
  m.transfers.clear();
  return m;
}

Finder _card(String id) => find.byKey(ValueKey('tab-$id'));

/// The cards whose center lies inside the strip's viewport, left to right.
List<String> _visibleCards(WidgetTester tester) {
  final strip = find.byType(TerminalTabStrip);
  final viewport = tester.getRect(
    find.descendant(of: strip, matching: find.byType(Scrollable)).first,
  );
  final model = tester.widget<TerminalTabStrip>(strip).model;
  final cards =
      [
        for (final t in model.tabs)
          if (viewport.contains(tester.getCenter(_card(t.id)))) t.id,
      ]..sort(
        (a, b) => tester
            .getRect(_card(a))
            .left
            .compareTo(tester.getRect(_card(b)).left),
      );
  return cards;
}

/// The dimmed copy a card shows while it is carried (the floating card
/// under the pointer is the drag feedback).
Finder _carried(String id) =>
    find.descendant(of: _card(id), matching: find.byType(Opacity));

/// [source] dropped on [target] is inserted right before it.
List<String> _reordered(List<String> order, String source, String target) {
  final rest = [
    for (final id in order)
      if (id != source) id,
  ];
  return [...rest]..insert(rest.indexOf(target), source);
}

ScrollPosition _stripPosition(WidgetTester tester) => tester
    .state<ScrollableState>(
      find
          .descendant(
            of: find.byType(TerminalTabStrip),
            matching: find.byType(Scrollable),
          )
          .first,
    )
    .position;

void main() {
  tearDown(() => touchShellOverride = null);

  testWidgets(
    'touch: a finger swipe on a card scrolls the tab strip; the long-press drag reorders a tab',
    (tester) async {
      touchShellOverride = true;
      final m = _sixTabs();
      addTearDown(m.dispose);
      await _mount(tester, m);
      final order = m.tabs.map((t) => t.id).toList();
      expect(order, hasLength(6));
      final position = _stripPosition(tester);
      expect(position.pixels, 0);
      expect(
        position.maxScrollExtent,
        greaterThan(0),
        reason: 'the strip overflows',
      );
      final before = _visibleCards(tester);
      expect(before.length, greaterThanOrEqualTo(2));
      for (final id in before) {
        expect(_carried(id), findsNothing);
      }
      // The swipe on a card: the strip scrolls, no card is picked up.
      await tester.drag(_card(before.first), const Offset(-150, 0));
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(0), reason: 'the strip scrolled');
      expect(m.tabs.map((t) => t.id).toList(), order, reason: 'no tab moved');
      // The long press on the right card, then the drag onto the card on
      // its left: the carried card is inserted before its target.
      final cards = _visibleCards(tester);
      expect(cards, hasLength(greaterThanOrEqualTo(2)));
      final source = cards.last, target = cards.first;
      final scrolled = position.pixels;
      final hold = await tester.startGesture(tester.getCenter(_card(source)));
      await tester.pump(kLongPressTimeout ~/ 2);
      expect(_carried(source), findsNothing, reason: 'not yet picked up');
      await tester.pump(kLongPressTimeout ~/ 2 + kPressTimeout);
      expect(
        _carried(source),
        findsOneWidget,
        reason: 'the long press picks the card up',
      );
      await hold.moveTo(tester.getCenter(_card(target)));
      await tester.pump();
      await hold.up();
      await tester.pumpAndSettle();
      expect(_carried(source), findsNothing, reason: 'the card is back');
      expect(
        m.tabs.map((t) => t.id).toList(),
        _reordered(order, source, target),
      );
      expect(
        position.pixels,
        scrolled,
        reason: 'the strip stayed where it was',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('desktop: the mouse drag on a card still starts at once', (
    tester,
  ) async {
    touchShellOverride = false;
    final m = _sixTabs();
    addTearDown(m.dispose);
    await _mount(tester, m, size: const Size(1440, 900));
    final order = m.tabs.map((t) => t.id).toList();
    final cards = _visibleCards(tester);
    expect(cards, hasLength(6));
    final source = cards.last, target = cards.first;
    final press = await tester.startGesture(
      tester.getCenter(_card(source)),
      kind: PointerDeviceKind.mouse,
    );
    await press.moveBy(const Offset(-12, 0));
    await tester.pump();
    expect(
      _carried(source),
      findsOneWidget,
      reason: 'no long press on the desktop',
    );
    await press.moveTo(tester.getCenter(_card(target)));
    await tester.pump();
    await press.up();
    await tester.pumpAndSettle();
    expect(m.tabs.map((t) => t.id).toList(), _reordered(order, source, target));
    expect(tester.takeException(), isNull);
  });
}
