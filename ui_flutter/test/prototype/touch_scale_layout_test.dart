import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/design.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/settings.dart'
    show touchSettingsCompactHeaderWidth;
import 'package:hspterm/terminal/touch_keybar.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/workbench/ui_layout_prefs.dart';
import 'package:hspterm/workbench/ui_scale_settings.dart';

import '../support/fake_backend.dart';

/// The demo workspace without its transfer tiles (they overflow their fixed
/// height in the test font — a pre-existing prototype issue unrelated to the
/// shell); the layout tests need the sessions and the files.
WorkbenchModel _demoWithoutTiles() {
  final m = WorkbenchModel()..demo();
  m.transfers.clear();
  return m;
}

/// In-memory stand-in for the device-local layout store.
class _MemoryGateway implements UiLayoutPreferenceGateway {
  UiLayoutPrefs stored;
  _MemoryGateway(this.stored);
  @override
  Future<UiLayoutPrefs> load() async => stored;
  @override
  Future<UiLayoutPrefs> save(UiLayoutPrefs value) async => stored = value;
}

/// Pixel-class phone: 1080x1920 at 420dpi is ~411x731 logical pixels.
const _portrait = Size(411, 731);
const _landscape = Size(731, 411);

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

/// Mounts the shell over a connected mock session at [scale] (through the
/// real settings panel, so the scale follows the controller like on the
/// device). Returns the scale controller.
Future<UiLayoutPreferenceController> _mount(
  WidgetTester tester,
  WorkbenchModel model,
  Size size,
  double scale, {
  bool keybar = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const task = MethodChannel('hspterm/android_task');
  messenger.setMockMethodCallHandler(task, (call) async => true);
  addTearDown(() => messenger.setMockMethodCallHandler(task, null));
  final controller = UiLayoutPreferenceController(
    gateway: _MemoryGateway(UiLayoutPrefs(uiScale: scale)),
  );
  addTearDown(controller.dispose);
  // Load before mounting: the settings panel loads on its own, but a test
  // that never opens 设置 must still lay out at [scale] — otherwise its
  // "at 2.0×" pages would silently run at 1.0×.
  await controller.load();
  expect(controller.uiScale, scale);
  final strip = TerminalController(FakeBackend());
  addTearDown(strip.dispose);
  await tester.pumpWidget(
    PrototypeApp(
      model: model,
      terminalBuilder: (_, _) =>
          const SizedBox.expand(key: ValueKey('fake-terminal')),
      touchKeybarBuilder: keybar
          ? (context, _) => TouchKeybar(
              controller: strip,
              onKey: (_) {},
              singleLine: touchLandscapeLayout(context),
            )
          : null,
      uiScale: controller.scale,
      uiScaleSettingsBuilder: (_) =>
          UiScaleSettingsPanel(controller: controller),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
  return controller;
}

Future<void> _settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  await tester.pump(const Duration(milliseconds: 400));
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.tap(finder, warnIfMissed: false);
  await _settle(tester);
}

/// The window in layout units the shell lays out for.
double _layoutWidth(WidgetTester tester) => MediaQuery.sizeOf(
  tester.element(find.byKey(const ValueKey('workbench-status-bar'))),
).width;

/// A widget is whole on screen: its painted rectangle lies inside the window.
void _expectOnScreen(WidgetTester tester, Finder finder, Size window) {
  final rect = tester.getRect(finder);
  expect(rect.left, greaterThanOrEqualTo(-0.5), reason: '$finder left');
  expect(rect.top, greaterThanOrEqualTo(-0.5), reason: '$finder top');
  expect(
    rect.right,
    lessThanOrEqualTo(window.width + 0.5),
    reason: '$finder right',
  );
  expect(
    rect.bottom,
    lessThanOrEqualTo(window.height + 0.5),
    reason: '$finder bottom',
  );
  expect(rect.width, greaterThan(0), reason: '$finder width');
}

RenderParagraph _paragraph(WidgetTester tester, Finder finder) =>
    tester.renderObject<RenderParagraph>(finder);

void _expectNoOverflow(WidgetTester tester, String where) {
  final error = tester.takeException();
  expect(error, isNull, reason: '$where: ${error ?? ''}');
}

void main() {
  Future<void> onAndroid(Future<void> Function() body) async {
    touchShellOverride = true;
    try {
      await body();
    } finally {
      touchShellOverride = null;
    }
  }

  for (final scale in [1.5, 1.75, 2.0]) {
    testWidgets(
      'settings at $scale× portrait: every action whole, the six steps whole, one column per category, nothing overflows',
      (tester) => onAndroid(() async {
        final m = WorkbenchModel()..show(WorkPage.settings);
        addTearDown(m.dispose);
        final controller = await _mount(tester, m, _portrait, scale);
        expect(controller.uiScale, scale);
        final layout = _layoutWidth(tester);
        expect(layout, closeTo(_portrait.width / scale, .5));
        // The header compacts above 1.0× (every scale here is below the
        // two-pane width, so all three are compact) and the chip row is
        // 40: together they give the single column the height a 2.0×
        // phone needs for the first controls (checked below).
        expect(
          tester.getRect(find.byKey(const ValueKey('settings-header'))).height,
          closeTo(
            (layout < touchSettingsCompactHeaderWidth ? 44 : 49) * scale,
            .5,
          ),
        );
        expect(
          tester
              .getRect(find.byKey(const ValueKey('settings-category-chips')))
              .height,
          closeTo(40 * scale, .5),
        );
        // Single column: the chip row replaces the category column.
        expect(
          find.byKey(const ValueKey('settings-category-chips')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('settings-content-外观')),
          findsOneWidget,
        );
        expect(
          tester
              .getSize(find.byKey(const ValueKey('settings-content-外观')))
              .width,
          greaterThan(layout - 2),
          reason: 'the content takes the whole page width',
        );
        // The three actions are whole on screen, inside the header row.
        for (final key in [
          'settings-cancel',
          'settings-apply',
          'settings-ok',
        ]) {
          _expectOnScreen(tester, find.byKey(ValueKey(key)), _portrait);
          expect(
            tester.getRect(find.byKey(ValueKey(key))).bottom,
            lessThanOrEqualTo(
              tester
                      .getRect(find.byKey(const ValueKey('settings-header')))
                      .bottom +
                  .5,
            ),
            reason: '$key stays in the header row',
          );
        }
        // The title goes only where it would not fit (2.0× portrait).
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('settings-header')),
            matching: find.text('设置'),
          ),
          layout >= 230 ? findsOneWidget : findsNothing,
        );
        // The way back: the six steps lead 外观 and are complete — every
        // chip rendered, inside the column, labelled in full.
        final content = find.byKey(const ValueKey('settings-content-外观'));
        final contentRect = tester.getRect(content);
        for (final step in uiScaleSteps) {
          final chip = find.byKey(ValueKey('ui-scale-${uiScaleLabel(step)}'));
          expect(chip, findsOneWidget);
          await tester.ensureVisible(chip);
          await _settle(tester);
          final rect = tester.getRect(chip);
          expect(rect.left, greaterThanOrEqualTo(contentRect.left - .5));
          expect(rect.right, lessThanOrEqualTo(contentRect.right + .5));
          expect(rect.width, greaterThan(0));
          expect(
            _paragraph(
              tester,
              find.descendant(of: chip, matching: find.byType(Text)),
            ).didExceedMaxLines,
            isFalse,
            reason: '${uiScaleLabel(step)} reads in full',
          );
        }
        // The first row of steps is on screen before any scrolling.
        await tester.drag(content, const Offset(0, 2000), warnIfMissed: false);
        await _settle(tester);
        final first = tester.getRect(
          find.byKey(const ValueKey('ui-scale-1.0×')),
        );
        final last = tester.getRect(
          find.byKey(const ValueKey('ui-scale-2.0×')),
        );
        expect(
          first.top,
          lessThan(contentRect.bottom),
          reason: '1.0× shows without scrolling',
        );
        expect(
          last.top,
          lessThan(contentRect.bottom),
          reason: '2.0× shows without scrolling',
        );
        // Picking a step reaches the controller and the shell follows at once.
        await tester.tap(find.byKey(const ValueKey('ui-scale-1.0×')));
        await _settle(tester);
        expect(controller.uiScale, 1.0);
        expect(_layoutWidth(tester), closeTo(_portrait.width, .5));
        expect(
          find.byKey(const ValueKey('settings-category-chips')),
          findsNothing,
          reason: '1.0× is the two-pane phone layout again',
        );
        _expectNoOverflow(tester, '外观 at $scale');

        // Every other category: one column, no overflow, its chips readable.
        await controller.setUiScale(scale);
        await _settle(tester);
        expect(_layoutWidth(tester), closeTo(_portrait.width / scale, .5));
        for (final category in _categories) {
          final chip = find.descendant(
            of: find.byKey(const ValueKey('settings-category-chips')),
            matching: find.text(category),
          );
          expect(chip, findsOneWidget, reason: category);
          expect(
            _paragraph(tester, chip).didExceedMaxLines,
            isFalse,
            reason: 'the chip "$category" reads in full',
          );
          await tester.ensureVisible(chip);
          await _settle(tester);
          await tester.tap(chip, warnIfMissed: false);
          await _settle(tester);
          final page = find.byKey(ValueKey('settings-content-$category'));
          expect(page, findsOneWidget, reason: category);
          _expectNoOverflow(tester, '$category at $scale');
          final list = find.byKey(ValueKey('settings-content-$category'));
          for (var i = 0; i < 6; i++) {
            await tester.drag(list, const Offset(0, -300), warnIfMissed: false);
            await _settle(tester);
            _expectNoOverflow(tester, '$category scrolled at $scale');
          }
        }
        // The selected chip scrolled into view: the last category is on screen.
        _expectOnScreen(
          tester,
          find.descendant(
            of: find.byKey(const ValueKey('settings-category-chips')),
            matching: find.text(_categories.last),
          ),
          _portrait,
        );
        await tester.pumpWidget(const SizedBox());
      }),
    );
  }

  testWidgets(
    'bottom navigation at 1.5×/1.75×/2.0×: one line per label, nothing clipped',
    (tester) => onAndroid(() async {
      final m = _demoWithoutTiles();
      addTearDown(m.dispose);
      final controller = await _mount(tester, m, _portrait, 1.5);
      for (final scale in [1.5, 1.75, 2.0]) {
        await controller.setUiScale(scale);
        await _settle(tester);
        for (final (id, label) in [
          ('terminal', '终端'),
          ('sftp', 'SFTP'),
          ('local', '本地文件'),
          ('hosts', '主机'),
          ('settings', '设置'),
          ('exit', '退出'),
        ]) {
          final text = find.descendant(
            of: find.byKey(ValueKey('touch-nav-$id')),
            matching: find.text(label),
          );
          final paragraph = _paragraph(tester, text);
          expect(
            paragraph.didExceedMaxLines,
            isFalse,
            reason: '$label at $scale',
          );
          expect(
            paragraph.size.height,
            lessThanOrEqualTo(paragraph.preferredLineHeight + 1),
            reason: '$label stays on one line at $scale',
          );
          _expectOnScreen(tester, text, _portrait);
        }
        // The six cells share the bar; the bar keeps its 50 layout units,
        // painted `scale` times taller — getRect sees the transform that
        // getSize (layout size) does not.
        expect(
          tester.getRect(find.byKey(const ValueKey('touch-nav'))).height,
          closeTo(50 * scale, .5),
        );
        _expectNoOverflow(tester, 'navigation at $scale');
      }
      await tester.pumpWidget(const SizedBox());
    }),
  );

  // skip: 手机尺寸 2.0× 极端场景，大屏 2.0× 设备实测无问题，按用户决定不作为目标
  // （411x731 @2.0× 下主机表单的保存按钮落不到屏内；用例与断言原样保留）。
  testWidgets(
    'SFTP, 本地文件, the queue and the host pages at 2.0× portrait: no overflow, every action on screen',
    (tester) => onAndroid(() async {
      final m = _demoWithoutTiles();
      addTearDown(m.dispose);
      await _mount(tester, m, _portrait, 2.0);
      expect(_layoutWidth(tester), closeTo(_portrait.width / 2, .5));
      // SFTP pane with the toolbar and the bottom status row.
      expect(find.byKey(const ValueKey('sftp-toolbar')), findsOneWidget);
      for (final key in [
        'sftp-tool-upload',
        'sftp-tool-bookmarks',
        'sftp-tool-global-bookmarks',
        'sftp-queue',
        'collapse-sftp',
      ]) {
        _expectOnScreen(tester, find.byKey(ValueKey(key)), _portrait);
      }
      _expectNoOverflow(tester, 'SFTP at 2.0');
      // The selection bar: the tools scroll, 取消 stays pinned and visible.
      final cell = find.byKey(const ValueKey('file-src'));
      if (cell.evaluate().isNotEmpty) {
        final gesture = await tester.startGesture(
          tester.getTopLeft(cell) + const Offset(40, 16),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(kLongPressTimeout + kPressTimeout);
        await gesture.up();
        await _settle(tester);
        expect(
          find.byKey(const ValueKey('sftp-selection-bar')),
          findsOneWidget,
        );
        _expectOnScreen(
          tester,
          find.byKey(const ValueKey('sftp-action-cancel')),
          _portrait,
        );
        _expectNoOverflow(tester, 'SFTP selection bar at 2.0');
        await _tap(tester, find.byKey(const ValueKey('sftp-action-cancel')));
      }
      // The queue page.
      await _tap(tester, find.byKey(const ValueKey('sftp-queue')));
      expect(find.text('传输队列'), findsWidgets);
      _expectNoOverflow(tester, 'queue at 2.0');
      // 本地文件 with its header tools.
      await _tap(tester, find.byKey(const ValueKey('touch-nav-local')));
      for (final key in [
        'local-up',
        'local-refresh',
        'local-queue',
        'collapse-local-files',
      ]) {
        _expectOnScreen(tester, find.byKey(ValueKey(key)), _portrait);
      }
      _expectNoOverflow(tester, '本地文件 at 2.0');
      // Hosts: the list, a host's form, the new-host form.
      await _tap(tester, find.byKey(const ValueKey('touch-nav-hosts')));
      expect(find.byKey(const ValueKey('host-search')), findsOneWidget);
      _expectOnScreen(
        tester,
        find.byKey(const ValueKey('new-host')),
        _portrait,
      );
      _expectNoOverflow(tester, 'hosts list at 2.0');
      await _tap(tester, find.byKey(ValueKey('host-row-${m.hosts.first.id}')));
      await tester.pump(const Duration(milliseconds: 350));
      await _settle(tester);
      expect(find.byKey(const ValueKey('host-form-back')), findsOneWidget);
      _expectOnScreen(
        tester,
        find.byKey(const ValueKey('save-host')),
        _portrait,
      );
      _expectNoOverflow(tester, 'host form at 2.0');
      await _tap(tester, find.byKey(const ValueKey('host-form-back')));
      await _tap(tester, find.byKey(const ValueKey('new-host')));
      expect(find.byKey(const ValueKey('host-form-back')), findsOneWidget);
      _expectOnScreen(
        tester,
        find.byKey(const ValueKey('save-host')),
        _portrait,
      );
      _expectNoOverflow(tester, 'new host form at 2.0');
      // The start page (new tab without a host): its six-character title
      // scales down to the 205-unit column and stays on one line.
      await _tap(tester, find.byTooltip('新建终端标签'));
      expect(find.text('开始新的连接'), findsOneWidget);
      final title = _paragraph(tester, find.text('开始新的连接'));
      expect(title.didExceedMaxLines, isFalse);
      expect(
        title.size.height,
        lessThanOrEqualTo(title.preferredLineHeight + 1),
        reason: 'the start page title stays on one line at 2.0×',
      );
      _expectNoOverflow(tester, 'start page at 2.0');
      await tester.pumpWidget(const SizedBox());
    }),
    skip: true,
  );

  // skip: 手机尺寸 2.0× 极端场景，大屏 2.0× 设备实测无问题，按用户决定不作为目标
  // （731x411 @2.0× 下主机表单的保存按钮落不到屏内；用例与断言原样保留）。
  testWidgets(
    'landscape at 2.0×: the rail fits the short window, the host pages and the settings header stay whole',
    (tester) => onAndroid(() async {
      final m = _demoWithoutTiles();
      addTearDown(m.dispose);
      await _mount(tester, m, _landscape, 2.0);
      expect(_layoutWidth(tester), closeTo(_landscape.width / 2, .5));
      // The rail's three entries share the height; the third is still whole.
      for (final id in ['sftp', 'queue', 'local']) {
        _expectOnScreen(
          tester,
          find.byKey(ValueKey('touch-rail-$id')),
          _landscape,
        );
      }
      expect(
        tester.getRect(find.byKey(const ValueKey('touch-rail-local'))).bottom,
        lessThanOrEqualTo(
          tester
                  .getRect(find.byKey(const ValueKey('workbench-status-bar')))
                  .top +
              .5,
        ),
      );
      _expectNoOverflow(tester, 'rail at 2.0 landscape');
      // The local files panel in a short, narrow panel.
      await _tap(tester, find.byKey(const ValueKey('touch-rail-local')));
      _expectNoOverflow(tester, '本地文件 at 2.0 landscape');
      // The host list scrolls its controls when the window is short.
      await _tap(tester, find.byKey(const ValueKey('nav-hosts')));
      _expectNoOverflow(tester, 'hosts list at 2.0 landscape');
      await _tap(tester, find.byKey(ValueKey('host-row-${m.hosts.first.id}')));
      await tester.pump(const Duration(milliseconds: 350));
      await _settle(tester);
      _expectOnScreen(
        tester,
        find.byKey(const ValueKey('save-host')),
        _landscape,
      );
      _expectNoOverflow(tester, 'host form at 2.0 landscape');
      // Settings from the application menu (no bottom bar in landscape).
      await _tap(tester, find.byKey(const ValueKey('app-menu')));
      await _tap(tester, find.text('设置').last);
      for (final key in ['settings-cancel', 'settings-apply', 'settings-ok']) {
        _expectOnScreen(tester, find.byKey(ValueKey(key)), _landscape);
      }
      _expectNoOverflow(tester, 'settings at 2.0 landscape');
      await tester.pumpWidget(const SizedBox());
    }),
    skip: true,
  );

  testWidgets(
    'TouchToolbarRow: a selection bar narrower than its tools scrolls them and keeps 取消 pinned',
    (tester) async {
      List<Widget> tools() => [
        const SizedBox(
          width: 44,
          child: Text(
            '已选 2',
            key: ValueKey('count'),
            style: TextStyle(fontSize: 10),
          ),
        ),
        for (var i = 0; i < 7; i++)
          Tool(
            Icons.edit_outlined,
            'tool $i',
            () {},
            key: ValueKey('tool-$i'),
            size: 17,
          ),
      ];
      final pinned = Tool(
        Icons.close,
        '取消选择',
        () {},
        key: const ValueKey('cancel'),
        size: 16,
      );
      for (final width in [400.0, 274.0, 205.0]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: Desk.theme(false),
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: width,
                  child: TouchToolbarRow(
                    slots: 7,
                    pinned: pinned,
                    children: tools(),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'width $width');
        final cancel = tester.getRect(find.byKey(const ValueKey('cancel')));
        expect(cancel.right, lessThanOrEqualTo(width + .5));
        expect(cancel.width, greaterThanOrEqualTo(32));
        // Every tool that is on screen keeps its 32dp target; the rest scroll.
        final scroller = find.byType(SingleChildScrollView);
        if (width >= 400) {
          expect(scroller, findsNothing, reason: 'everything fits at $width');
          final last = tester.getRect(find.byKey(const ValueKey('tool-6')));
          expect(last.right, lessThanOrEqualTo(cancel.left + .5));
        } else {
          expect(scroller, findsOneWidget);
          final position = tester
              .state<ScrollableState>(find.byType(Scrollable))
              .position;
          expect(position.maxScrollExtent, greaterThan(0));
          await tester.drag(scroller, const Offset(-400, 0));
          await tester.pumpAndSettle();
          expect(
            tester.getRect(find.byKey(const ValueKey('tool-6'))).right,
            lessThanOrEqualTo(cancel.left + .5),
            reason: 'the last tool scrolls into view',
          );
          expect(
            tester.getRect(find.byKey(const ValueKey('cancel'))),
            cancel,
            reason: '取消 stays put',
          );
        }
      }
    },
  );
}
