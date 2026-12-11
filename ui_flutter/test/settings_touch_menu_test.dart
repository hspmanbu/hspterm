import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/design.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/settings.dart';

const _categories = [
  '外观',
  '终端与输入',
  '快捷键',
  'SSH 连接',
  'SFTP 与传输',
  '历史命令联想',
  '彩色高亮',
  '加密与同步',
  '运行诊断',
];

/// Pixel-class phone: 1080x1920 at 420dpi is ~411x820 logical pixels.
const _phone = Size(411, 820);

Future<WorkbenchModel> _mount(WidgetTester tester, Size size) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final model = WorkbenchModel();
  await tester.pumpWidget(
    MaterialApp(
      // The application theme: the bundled CJK font and compact density.
      theme: Desk.theme(false),
      home: Scaffold(
        // The mock prototype's "外观" demo controls overflow a phone (the
        // real workbench replaces them); start on a plain category so only
        // the shell under test is laid out.
        body: SettingsPage(model: model, initialCategory: '运行诊断'),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return model;
}

double _columnWidth(WidgetTester tester, String category) => tester
    .getSize(
      find
          .ancestor(
            of: find.byKey(ValueKey('settings-$category')),
            matching: find.byType(ListView),
          )
          .first,
    )
    .width;

double _contentWidth(WidgetTester tester, String category) =>
    tester.getSize(find.byKey(ValueKey('settings-category-$category'))).width;

/// Every category label must lay out completely on its single line: a
/// truncated menu entry hides where a setting lives.
void _expectFullLabels(WidgetTester tester) {
  for (final category in _categories) {
    final tile = find.byKey(ValueKey('settings-$category'));
    expect(tile, findsOneWidget);
    final paragraph = tester.renderObject<RenderParagraph>(
      find.descendant(of: tile, matching: find.byType(Text)),
    );
    expect(
      paragraph.didExceedMaxLines,
      isFalse,
      reason: '"$category" must not be truncated',
    );
    // The label also has to stay inside its own column.
    final label = tester.getRect(
      find.descendant(of: tile, matching: find.byType(Text)),
    );
    final column = tester.getRect(
      find.ancestor(of: tile, matching: find.byType(ListView)).first,
    );
    expect(label.right, lessThanOrEqualTo(column.right));
  }
  expect(tester.takeException(), isNull);
}

void main() {
  // The bundled CJK font gives the labels their real advance widths; the
  // default test font makes every Latin glyph a full em wide and would
  // report "SFTP 与传输" as truncated although it fits on the device.
  setUpAll(() async {
    final loader = FontLoader('NotoSansCJK')
      ..addFont(rootBundle.load('assets/fonts/NotoSansCJKsc-Regular.otf'));
    await loader.load();
  });
  // The host is never Android: select the touch shell explicitly, exactly
  // like the other touch-shell tests.
  Future<void> onAndroid(Future<void> Function() body) async {
    touchShellOverride = true;
    try {
      await body();
    } finally {
      touchShellOverride = null;
    }
  }

  testWidgets(
    'the Android touch shell narrows the category column and keeps every label on one line',
    (tester) async {
      await onAndroid(() async {
        final model = await _mount(tester, _phone);
        expect(_columnWidth(tester, '运行诊断'), touchSettingsMenuWidth);
        // The form gets the room the column gave up (minus the divider).
        expect(_contentWidth(tester, '运行诊断'), 411 - touchSettingsMenuWidth - 1);
        expect(
          _contentWidth(tester, '运行诊断'),
          greaterThan(411 - 166 - 1),
          reason: 'the form must be wider than with the desktop narrow column',
        );
        _expectFullLabels(tester);
        // Compact touch tile: tighter padding and a long-press tooltip.
        final tile = tester.widget<ListTile>(
          find.byKey(ValueKey('settings-历史命令联想')),
        );
        expect(tile.contentPadding, const EdgeInsets.symmetric(horizontal: 6));
        expect(tile.horizontalTitleGap, 6);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('settings-历史命令联想')),
            matching: find.byType(Tooltip),
          ),
          findsOneWidget,
        );
        // Narrowing the column must not narrow the form's usable text:
        // the category heading is still laid out inside the content area.
        expect(
          tester.getRect(find.byKey(ValueKey('settings-content-运行诊断'))).width,
          _contentWidth(tester, '运行诊断'),
        );
        await tester.pumpWidget(const SizedBox());
        model.dispose();
      });
    },
  );

  testWidgets('a wide Android layout keeps the desktop column widths', (
    tester,
  ) async {
    await onAndroid(() async {
      final model = await _mount(tester, const Size(1200, 800));
      expect(_columnWidth(tester, '运行诊断'), 210);
      _expectFullLabels(tester);
      await tester.pumpWidget(const SizedBox());
      model.dispose();
    });
  });

  testWidgets('desktop keeps its category column and tile unchanged', (
    tester,
  ) async {
    // A narrow desktop window: the same layout it had before the touch
    // column existed.
    final model = await _mount(tester, const Size(800, 600));
    expect(_columnWidth(tester, '运行诊断'), 166);
    expect(_contentWidth(tester, '运行诊断'), 800 - 166 - 1);
    final tile = tester.widget<ListTile>(
      find.byKey(ValueKey('settings-历史命令联想')),
    );
    expect(tile.contentPadding, isNull);
    expect(tile.horizontalTitleGap, isNull);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('settings-历史命令联想')),
        matching: find.byType(Tooltip),
      ),
      findsNothing,
    );
    _expectFullLabels(tester);
    await tester.pumpWidget(const SizedBox());
    model.dispose();
  });
}
