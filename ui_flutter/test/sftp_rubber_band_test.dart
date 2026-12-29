import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';

/// Desktop rubber-band selection on the SFTP list: a primary press on blank
/// space that drags sweeps the rows it crosses into the selection (Ctrl adds,
/// Shift spans from the anchor); a press on a row, the header, a column grip
/// or a touch pointer never draws the rectangle and keeps its own gesture.

/// The rectangle the band draws (see FilesPanel's list stack).
const band = ValueKey('sftp-rubber-band');

/// Row height of the non-compact list (see _FilesPanelState._rowHeight).
const rowHeight = 33.0;

Future<void> mount(WidgetTester tester, WorkbenchModel m) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 600,
          child: FilesPanel(model: m, pane: m.focus!),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

ValueKey<String> rowKey(DemoFile f) => ValueKey('file-${f.name}');

Finder row(DemoFile f) => find.byKey(rowKey(f));

/// The built listing rows (hidden files filtered like the panel, rows the
/// lazy list has not laid out skipped) in display order with their
/// rectangles.
List<(DemoFile, Rect)> rows(WidgetTester tester, WorkbenchModel m) => [
  for (final f in m.focus!.files)
    if (!f.name.startsWith('.') && row(f).evaluate().isNotEmpty)
      (f, tester.getRect(row(f))),
]..sort((a, b) => a.$2.top.compareTo(b.$2.top));

/// The row's own highlight: the panel paints selected rows in the selection
/// colour, unselected rows without a colour.
bool selected(WidgetTester tester, DemoFile f) =>
    tester.widget<Container>(row(f)).color != null;

void expectSelection(
  WidgetTester tester,
  List<(DemoFile, Rect)> shown,
  Set<int> indexes,
) {
  for (var i = 0; i < shown.length; i++) {
    expect(
      selected(tester, shown[i].$1),
      indexes.contains(i),
      reason: shown[i].$1.name,
    );
  }
  if (indexes.isEmpty) {
    expect(find.textContaining('已选'), findsNothing);
  } else {
    expect(
      find.textContaining(RegExp('已选 ${indexes.length}(?!\\d)')),
      findsOneWidget,
    );
  }
}

Future<void> longPressAt(WidgetTester tester, Offset at) async {
  final gesture = await tester.startGesture(at, kind: PointerDeviceKind.touch);
  await tester.pump(kLongPressTimeout + kPressTimeout);
  await gesture.up();
}

/// A listing long enough to scroll: no blank space below the rows.
void longListing(TerminalSession source) {
  for (var i = 0; i < 60; i++) {
    source.files.add(
      DemoFile('extra-$i', 'extra-$i.txt', size: '1 KB', byteSize: 1024),
    );
  }
}

void main() {
  testWidgets(
    'a press on the blank list space drags a rectangle that selects the rows it crosses',
    (tester) async {
      final m = WorkbenchModel()..demo();
      m.focus!.disconnected = false;
      await mount(tester, m);
      final list = tester.getRect(find.byType(ListView));
      final shown = rows(tester, m);
      expect(shown, hasLength(7));
      // The demo listing leaves blank space below the rows, and the columns
      // leave some to their right inside the viewport (clear of the
      // scrollbar strip).
      expect(shown.last.$2.bottom, lessThan(list.bottom - 40));
      expect(list.right + 40, lessThan(600 - 14));
      // A click outside the band's path is replaced once the band sweeps.
      await tester.tapAt(
        tester.getCenter(row(shown.first.$1)),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expectSelection(tester, shown, {0});
      // Below the rows: a small move is still nothing, past the slop the
      // rectangle appears and grows with the pointer.
      final below = Offset(list.left + 30, list.bottom - 20);
      final gesture = await tester.startGesture(
        below,
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveBy(const Offset(0, -2));
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      await gesture.moveTo(Offset(list.left + 120, shown[2].$2.center.dy));
      await tester.pump();
      expect(find.byKey(band), findsOneWidget);
      final rect = tester.getRect(find.byKey(band));
      expect(rect.left, closeTo(list.left + 30, .01));
      expect(rect.right, closeTo(list.left + 120, .01));
      expect(rect.top, closeTo(shown[2].$2.center.dy, .01));
      expect(rect.bottom, closeTo(list.bottom - 20, .01));
      expectSelection(tester, shown, {2, 3, 4, 5, 6});
      await gesture.up();
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {2, 3, 4, 5, 6});
      // Right of the columns, at a row's height: rows count as full width,
      // and a new band replaces the previous one.
      final right = await tester.startGesture(
        Offset(list.right + 30, shown.last.$2.center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await right.moveBy(const Offset(-10, 0));
      await tester.pump();
      expect(find.byKey(band), findsOneWidget);
      await right.moveTo(Offset(list.right + 30, shown[3].$2.center.dy));
      await tester.pump();
      expectSelection(tester, shown, {3, 4, 5, 6});
      await right.up();
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {3, 4, 5, 6});
      expect(m.focus!.entered, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'Ctrl adds the swept rows to the selection and Shift spans from the anchor',
    (tester) async {
      final m = WorkbenchModel()..demo();
      m.focus!.disconnected = false;
      await mount(tester, m);
      final list = tester.getRect(find.byType(ListView));
      final shown = rows(tester, m);
      // The anchor: a plain click on the first row.
      await tester.tapAt(
        tester.getCenter(row(shown.first.$1)),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expectSelection(tester, shown, {0});
      // Ctrl is read when the band appears: releasing it early still adds.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      final add = await tester.startGesture(
        Offset(list.right + 30, shown[4].$2.center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await add.moveBy(const Offset(-10, 0));
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await add.moveTo(Offset(list.right + 30, shown[6].$2.center.dy));
      await tester.pump();
      expectSelection(tester, shown, {0, 4, 5, 6});
      await add.up();
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {0, 4, 5, 6});
      // Shift: the range from the anchor row to the swept rows replaces it.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      final span = await tester.startGesture(
        Offset(list.right + 30, shown[4].$2.center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await span.moveBy(const Offset(-10, 0));
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await span.moveTo(Offset(list.right + 30, shown[2].$2.center.dy));
      await tester.pump();
      expectSelection(tester, shown, {0, 1, 2, 3, 4});
      await span.up();
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {0, 1, 2, 3, 4});
      expect(m.focus!.entered, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'a click on the blank list space clears the selection; a drag there still bands',
    (tester) async {
      final m = WorkbenchModel()..demo();
      m.focus!.disconnected = false;
      await mount(tester, m);
      final list = tester.getRect(find.byType(ListView));
      final shown = rows(tester, m);
      // Two rows selected: a click, then a Ctrl+click on another.
      await tester.tapAt(
        tester.getCenter(row(shown[1].$1)),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tapAt(
        tester.getCenter(row(shown[3].$1)),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expectSelection(tester, shown, {1, 3});
      // Below the rows: a move under the slop changes nothing until the
      // release, which is a click on blank space and clears the selection.
      final below = Offset(list.left + 30, list.bottom - 20);
      final click = await tester.startGesture(
        below,
        kind: PointerDeviceKind.mouse,
      );
      await click.moveBy(const Offset(0, -2));
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {1, 3});
      await click.up();
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {});
      // Right of the columns is blank space as well: it clears too.
      await tester.tapAt(
        tester.getCenter(row(shown[5].$1)),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expectSelection(tester, shown, {5});
      await tester.tapAt(
        Offset(list.right + 30, shown[6].$2.center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {});
      // The same blank space still bands once the pointer passes the slop.
      final drag = await tester.startGesture(
        below,
        kind: PointerDeviceKind.mouse,
      );
      await drag.moveTo(Offset(list.left + 120, shown[2].$2.center.dy));
      await tester.pump();
      expect(find.byKey(band), findsOneWidget);
      expectSelection(tester, shown, {2, 3, 4, 5, 6});
      await drag.up();
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {2, 3, 4, 5, 6});
      expect(m.focus!.entered, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'Ctrl or Shift held on the blank click keeps the selection, as do a cancelled click and a right click',
    (tester) async {
      final m = WorkbenchModel()..demo();
      m.focus!.disconnected = false;
      await mount(tester, m);
      final list = tester.getRect(find.byType(ListView));
      final shown = rows(tester, m);
      final below = Offset(list.left + 30, list.bottom - 20);
      await tester.tapAt(
        tester.getCenter(row(shown[2].$1)),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      expectSelection(tester, shown, {2});
      // Ctrl+click on blank space: the selection stays.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tapAt(below, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expectSelection(tester, shown, {2});
      // Shift+click on blank space: the selection stays.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.tapAt(below, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expectSelection(tester, shown, {2});
      // A pointer the system cancels is not a click: the selection stays.
      final cancelled = await tester.startGesture(
        below,
        kind: PointerDeviceKind.mouse,
      );
      await cancelled.cancel();
      await tester.pump();
      expectSelection(tester, shown, {2});
      // A right click on blank space is the file menu's, not a clear.
      await tester.tapAt(
        below,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {2});
      // Close the menu from a far corner, outside the panel.
      await tester.tapAt(const Offset(760, 560), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expectSelection(tester, shown, {2});
      expect(m.focus!.entered, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'a drag that starts on a row keeps the press-select and drag-out and never draws a rectangle',
    (tester) async {
      final m = WorkbenchModel()..demo();
      m.focus!.disconnected = false;
      await mount(tester, m);
      final list = tester.getRect(find.byType(ListView));
      final shown = rows(tester, m);
      final file = shown.indexed.firstWhere((e) => !e.$2.$1.folder).$2;
      final start = tester.getCenter(row(file.$1));
      final gesture = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      // Pointer down selects the row exactly as before.
      expectSelection(tester, shown, {shown.indexOf(file)});
      // Past the drag slop the row's own drag-out runs (it lands on the
      // blank space: the current directory, a no-op for the mock model).
      await gesture.moveTo(Offset(start.dx, list.bottom - 20));
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {shown.indexOf(file)});
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {shown.indexOf(file)});
      expect(m.focus!.entered, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'the header drag, the sort tap and the column grips never start a rectangle',
    (tester) async {
      final m = WorkbenchModel()..demo();
      m.focus!.disconnected = false;
      await mount(tester, m);
      final shown = rows(tester, m);
      // A header drag into the rows belongs to the column reorder.
      final header = await tester.startGesture(
        tester.getCenter(find.text('大小')),
        kind: PointerDeviceKind.mouse,
      );
      await header.moveBy(const Offset(0, 60));
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {});
      await header.up();
      await tester.pumpAndSettle();
      // Sorting by the header tap is unchanged.
      await tester.tapAt(
        tester.getCenter(find.text('大小')),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(find.text('大小  ↑'), findsOneWidget);
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {});
      // The grip between two header cells resizes the column before it (the
      // pan starts on the first move, the delta comes with the second).
      final grip = find.byKey(const ValueKey('file-column-size'));
      final before = tester.getTopLeft(
        find.byKey(const ValueKey('file-column-modified')),
      );
      final resize = await tester.startGesture(
        tester.getCenter(grip),
        kind: PointerDeviceKind.mouse,
      );
      await resize.moveBy(const Offset(10, 0));
      await tester.pump();
      await resize.moveBy(const Offset(30, 0));
      await tester.pump();
      await resize.up();
      await tester.pump();
      expect(
        tester
            .getTopLeft(find.byKey(const ValueKey('file-column-modified')))
            .dx,
        closeTo(before.dx + 30, .01),
      );
      expect(find.byKey(band), findsNothing);
      expectSelection(tester, shown, {});
      expect(m.focus!.entered, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'Android touch shell: a finger drag never bands and a long press still multi-selects',
    (tester) async {
      touchShellOverride = true;
      try {
        final m = WorkbenchModel()..demo();
        m.focus!.disconnected = false;
        longListing(m.focus!);
        await mount(tester, m);
        final list = tester.getRect(find.byType(ListView));
        // Right of the columns: blank list space, but a finger, not a mouse.
        final drag = await tester.startGesture(
          Offset(list.right + 30, list.top + 40),
          kind: PointerDeviceKind.touch,
        );
        await drag.moveBy(const Offset(0, 80));
        await tester.pump();
        expect(find.byKey(band), findsNothing);
        expect(find.textContaining('已选'), findsNothing);
        await drag.up();
        await tester.pumpAndSettle();
        // The long press on a row enters multi-select as before.
        final first = rows(tester, m).first;
        await longPressAt(
          tester,
          tester.getTopLeft(row(first.$1)) + const Offset(40, 16),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('sftp-selection-bar')),
          findsOneWidget,
        );
        expect(find.text('已选 1'), findsOneWidget);
        expect(find.byKey(band), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        m.dispose();
      } finally {
        touchShellOverride = null;
      }
    },
  );

  testWidgets(
    'holding the band at the bottom edge scrolls the list and keeps sweeping rows',
    (tester) async {
      final m = WorkbenchModel()..demo();
      m.focus!.disconnected = false;
      longListing(m.focus!);
      await mount(tester, m);
      final list = tester.getRect(find.byType(ListView));
      final position = tester
          .state<ScrollableState>(
            find
                .descendant(
                  of: find.byType(ListView),
                  matching: find.byType(Scrollable),
                )
                .first,
          )
          .position;
      expect(position.maxScrollExtent, greaterThan(0));
      // A long listing has no blank space below the rows: the band starts
      // right of the columns.
      final gesture = await tester.startGesture(
        Offset(list.right + 30, list.top + 40),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveBy(const Offset(0, 10));
      await tester.pump();
      expect(find.byKey(band), findsOneWidget);
      expectSelection(tester, rows(tester, m), {0});
      // Parked at the bottom edge the rectangle stays inside the viewport
      // while the list scrolls under it, one step per tick.
      await gesture.moveTo(Offset(list.right + 30, list.bottom - 2));
      await tester.pump();
      final scrolled = <int>[];
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 48));
        scrolled.add(position.pixels.round());
      }
      expect(scrolled, [14, 28, 42, 56, 70, 84]);
      final rect = tester.getRect(find.byKey(band));
      expect(rect.top, closeTo(list.top + 40, .01));
      expect(rect.bottom, closeTo(list.bottom - 2, .01));
      // The band spans viewport 40..height-2; with the list scrolled by 84
      // that is content 124..height+82 — the rows it crosses are selected.
      const scrolledBy = 84.0;
      final firstSlot = (40 + scrolledBy) ~/ rowHeight;
      final lastSlot = (list.height - 2 + scrolledBy) ~/ rowHeight;
      final count = lastSlot - firstSlot + 1;
      expect(count, greaterThan(10));
      expect(find.textContaining(RegExp('已选 $count(?!\\d)')), findsOneWidget);
      await gesture.up();
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expect(find.textContaining(RegExp('已选 $count(?!\\d)')), findsOneWidget);
      expect(m.focus!.entered, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );
}
