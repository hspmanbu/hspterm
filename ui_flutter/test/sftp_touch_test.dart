import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';

/// Android touch SFTP: the list scrolls with the finger, a long press starts
/// multi-select with an action bar, a tap opens; a lost connection shows a
/// banner whose button reconnects the same tab by hand.
Future<void> onAndroid(Future<void> Function() body) async {
  touchShellOverride = true;
  try {
    await body();
  } finally {
    touchShellOverride = null;
  }
}

/// A demo session whose listing is long enough to scroll.
void longListing(TerminalSession source) {
  for (var i = 0; i < 60; i++) {
    source.files.add(
      DemoFile('extra-$i', 'extra-$i.txt', size: '1 KB', byteSize: 1024),
    );
  }
}

Future<void> mount(WidgetTester tester, WorkbenchModel m) async {
  await tester.pumpWidget(
    MaterialApp(
      home: AnimatedBuilder(
        animation: m,
        builder: (_, _) => Scaffold(
          body: SizedBox(
            width: 400,
            child: FilesPanel(model: m, pane: m.focus!),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// A point inside a row's name cell. The rows are wider than the phone
/// viewport (six columns), so their geometric centre lies under the vertical
/// scrollbar track, whose own tap gesture pages the list.
Offset rowPoint(WidgetTester tester, Finder row) =>
    tester.getTopLeft(row) + const Offset(40, 16);

ScrollPosition listPosition(WidgetTester tester) => tester
    .state<ScrollableState>(
      find
          .descendant(
            of: find.byType(ListView),
            matching: find.byType(Scrollable),
          )
          .first,
    )
    .position;

Finder row(String name) => find.byKey(ValueKey('file-$name'));

/// Long press at a point (the touch kind, like a finger).
Future<void> longPressAt(WidgetTester tester, Offset at) async {
  final gesture = await tester.startGesture(at, kind: PointerDeviceKind.touch);
  await tester.pump(kLongPressTimeout + kPressTimeout);
  await gesture.up();
}

void main() {
  testWidgets(
    'Android: a drag scrolls the list and selects nothing',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      longListing(m.focus!);
      await mount(tester, m);
      final position = listPosition(tester);
      expect(position.maxScrollExtent, greaterThan(0));
      final first = row('extra-0.txt');
      expect(first, findsOneWidget);
      final drag = await tester.startGesture(
        rowPoint(tester, first),
        kind: PointerDeviceKind.touch,
      );
      // Moving past the touch slop is a scroll, never a press-select or a
      // drag of the row.
      for (var i = 1; i <= 24; i++) {
        await drag.moveBy(const Offset(0, -12));
        await tester.pump();
      }
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(find.textContaining('已选'), findsNothing);
      await drag.up();
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(0));
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(find.textContaining('已选'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: long press multi-selects, tap toggles, cancel leaves',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      longListing(m.focus!);
      await mount(tester, m);
      final first = row('extra-0.txt'), second = row('extra-1.txt');
      // A press without movement selects nothing until the long press fires.
      final press = await tester.startGesture(
        rowPoint(tester, first),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump();
      expect(find.textContaining('已选'), findsNothing);
      await press.cancel();
      await tester.pumpAndSettle();
      // Long press: multi-select with that entry and the action bar.
      await longPressAt(tester, rowPoint(tester, first));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsOneWidget);
      expect(find.text('已选 1'), findsOneWidget);
      for (final action in [
        'move',
        'copy',
        'download',
        'rename',
        'delete',
        'more',
      ]) {
        expect(
          find.byKey(ValueKey('sftp-action-$action')),
          findsOneWidget,
          reason: action,
        );
      }
      // In multi-select a tap toggles instead of opening.
      await tester.tapAt(
        rowPoint(tester, second),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('已选 2'), findsOneWidget);
      IconButton renameButton() => tester.widget<IconButton>(
        find.descendant(
          of: find.byKey(const ValueKey('sftp-action-rename')),
          matching: find.byType(IconButton),
        ),
      );
      expect(
        renameButton().onPressed,
        isNull,
        reason: 'rename needs exactly one entry',
      );
      expect(find.textContaining('模拟文件预览'), findsNothing);
      await tester.tapAt(
        rowPoint(tester, second),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('已选 1'), findsOneWidget);
      // Cancel leaves multi-select.
      await tester.tap(find.byKey(const ValueKey('sftp-action-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(find.textContaining('已选'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: a tap enters a folder or opens a file',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      await mount(tester, m);
      final folder = source.files.firstWhere((f) => f.folder);
      final before = source.path;
      await tester.tapAt(
        rowPoint(tester, row(folder.name)),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(source.path, isNot(before));
      final file = source.files.firstWhere((f) => !f.folder);
      await tester.tapAt(
        rowPoint(tester, row(file.name)),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      // Mock listings open the demo preview instead of a real file.
      expect(find.textContaining('模拟文件预览'), findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: the queue opens from the SFTP panel',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      await mount(tester, m);
      expect(m.queueMaximized, isFalse);
      await tester.tap(find.byKey(const ValueKey('sftp-queue')));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: a lost connection shows a banner; the button reconnects by hand',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      await mount(tester, m);
      expect(
        find.byKey(const ValueKey('sftp-disconnected-banner')),
        findsNothing,
      );
      source.disconnected = true;
      m.changed();
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('sftp-disconnected-banner')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('sftp-reconnect')), findsOneWidget);
      expect(source.disconnected, isTrue, reason: 'no automatic reconnect');
      // The button is the same manual entry the terminal surface offers.
      await tester.tap(find.byKey(const ValueKey('sftp-reconnect')));
      await tester.pumpAndSettle();
      expect(source.disconnected, isFalse);
      expect(
        find.byKey(const ValueKey('sftp-disconnected-banner')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: before SFTP ever opened, a dropped connection is explained too',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!
        ..sftpEnabled = false
        ..disconnected = true;
      m.changed();
      await mount(tester, m);
      expect(
        find.byKey(const ValueKey('sftp-disconnected-banner')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('sftp-reconnect')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('sftp-reconnect')));
      await tester.pumpAndSettle();
      expect(source.disconnected, isFalse);
      expect(
        find.byKey(const ValueKey('sftp-disconnected-banner')),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets('desktop: a press still selects at once and has no touch bar', (
    tester,
  ) async {
    expect(touchShellOverride, isNull);
    final m = WorkbenchModel()..demo();
    longListing(m.focus!);
    await mount(tester, m);
    expect(find.byKey(const ValueKey('sftp-queue')), findsNothing);
    final first = row('extra-0.txt');
    final press = await tester.startGesture(
      rowPoint(tester, first),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump();
    expect(find.textContaining('已选 1'), findsOneWidget);
    await press.cancel();
    await tester.pumpAndSettle();
    await longPressAt(tester, rowPoint(tester, first));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    m.dispose();
  });
}
