import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/hosts.dart';
import 'package:hspterm/prototype/model.dart' show WorkbenchModel;
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/src/rust/frb_generated.dart' show RustLib, RustLibApi;
import 'package:hspterm/src/rust/host_ordering.dart';
import 'package:hspterm/src/rust/shortcut_settings.dart'
    show PaletteShortcutView;
import 'package:hspterm/workbench/model.dart';
import 'package:hspterm/workbench/store.dart';

/// Pixel-class phone: 1080x1920 at 420dpi is ~411x731 logical pixels.
const _portrait = Size(411, 731);
const _landscape = Size(731, 411);
const _count = 16;

rust.HostConfig _record(int i) => rust.HostConfig(
  id: 'host-$i',
  name: 'Fixture $i',
  address: '$i.invalid',
  port: 22,
  username: 'fixture',
  privateKey: true,
  groupId: 'group-default',
  favorite: false,
  note: '',
  credentialSet: true,
  timeoutSeconds: 30,
  keepaliveSeconds: 30,
  keepaliveFailures: 3,
  openSftp: false,
);

/// The encrypted catalog as the model reads it: the ordering write reorders
/// the records, the way the Rust repository does.
class _Catalog extends Fake implements HostStore {
  final records = <rust.HostConfig>[
    for (var i = 0; i < _count; i++) _record(i),
  ];

  @override
  Future<List<rust.HostConfig>> hosts() async => List.of(records);

  @override
  Future<List<rust.HostGroupConfig>> groups() async => const [
    rust.HostGroupConfig(id: 'group-default', name: '未分组'),
  ];

  @override
  Future<List<rust.HostConfig>> drafts() async => [];
}

/// The bridge's two ordering calls without the native library.
class _Bridge extends Fake implements RustLibApi {
  _Bridge(this.catalog);
  final _Catalog catalog;
  int loads = 0;
  final applied = <List<String>>[];

  OrderingView get _view => OrderingView(
    vaultScope: 'fixture-vault',
    revision: 'fixture-${catalog.records.length}-${applied.length}',
    groups: const [OrderingGroup(id: 'group-default', name: '未分组')],
    hosts: [
      for (final h in catalog.records)
        OrderingHost(
          id: h.id,
          name: h.name,
          detail: '${h.username}@${h.address}:${h.port}',
          groupId: h.groupId,
          favorite: h.favorite,
        ),
    ],
  );

  @override
  Future<OrderingView> crateApiLoadHostOrdering() async {
    loads++;
    return _view;
  }

  @override
  Future<OrderingView> crateApiApplyHostOrdering({
    required String vaultScope,
    required String revision,
    required List<String> groups,
    required List<String> hosts,
    required List<OrderingPlacement> placements,
  }) async {
    applied.add(hosts);
    final byId = {for (final h in catalog.records) h.id: h};
    catalog.records
      ..clear()
      ..addAll(hosts.map((id) => byId[id]!));
    return _view;
  }
}

/// Installs the bridge without the native library for one test.
_Bridge _bridge(_Catalog catalog) {
  final bridge = _Bridge(catalog);
  RustLib.initMock(api: bridge);
  return bridge;
}

LiveWorkbenchModel _model(_Catalog catalog) => LiveWorkbenchModel(
  store: catalog,
  paletteLoader: () async => const PaletteShortcutView(
    vaultScope: 'fixture-vault',
    revision: 'fixture-revision',
    enabled: false,
    key: 'KeyP',
    modifiers: 5,
    applicationInTerminal: false,
  ),
  columnPreferenceLoader: () async => [],
  sortPreferenceLoader: () async => [],
);

Future<LiveWorkbenchModel> _mount(
  WidgetTester tester,
  _Bridge bridge,
  Size size,
) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  final model = _model(bridge.catalog);
  await model.load();
  addTearDown(model.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(body: HostManager(model: model)),
    ),
  );
  await tester.pumpAndSettle();
  return model;
}

List<String> _ids(WorkbenchModel model) =>
    model.hosts.map((h) => h.id).toList();

Finder _row(String id) => find.byKey(ValueKey('host-row-$id'));

/// The lower half of the row: dropping there inserts after it.
Offset _lowerHalf(WidgetTester tester, String id) {
  final rect = tester.getRect(_row(id));
  return Offset(rect.center.dx, rect.bottom - 4);
}

Future<void> _swipeUp(WidgetTester tester) async {
  await tester.drag(
    find.byKey(const ValueKey('host-list')),
    const Offset(0, -400),
  );
  await tester.pumpAndSettle();
}

void main() {
  tearDown(RustLib.dispose);
  tearDown(() => touchShellOverride = null);

  testWidgets(
    'touch: the host list scrolls to its last row under a finger and keeps the order',
    (tester) async {
      touchShellOverride = true;
      final bridge = _bridge(_Catalog());
      final model = await _mount(tester, bridge, _portrait);
      final order = _ids(model);
      final list = find.byKey(const ValueKey('host-list'));
      expect(list, findsOneWidget);
      // One scrollable from the controls to the bottom of the page: no blank
      // band under it, and the last host starts below the fold.
      final page = tester.getRect(find.byType(HostManager));
      expect(tester.getRect(list).bottom, closeTo(page.bottom, .5));
      expect(
        tester.getRect(list).height,
        greaterThan(page.height * .6),
        reason: 'the list keeps most of the page',
      );
      final last = find.byKey(ValueKey('host-row-host-${_count - 1}'));
      expect(
        last.hitTestable(),
        findsNothing,
        reason: 'the last host starts below the fold',
      );
      // Finger swipes on the rows (each row is a drag source) scroll.
      final position = tester
          .state<ScrollableState>(
            find.descendant(of: list, matching: find.byType(Scrollable)).first,
          )
          .position;
      expect(position.maxScrollExtent, greaterThan(0));
      for (
        var i = 0;
        i < 8 && position.pixels < position.maxScrollExtent - .5;
        i++
      ) {
        await _swipeUp(tester);
      }
      expect(
        last.hitTestable(),
        findsOneWidget,
        reason: 'the last row is reached',
      );
      expect(position.pixels, closeTo(position.maxScrollExtent, .5));
      expect(
        tester.getRect(last).bottom,
        lessThanOrEqualTo(tester.getRect(list).bottom + .5),
        reason: 'the last row shows whole',
      );
      expect(_ids(model), order, reason: 'a swipe never reorders');
      expect(bridge.loads, 0, reason: 'no drag started, nothing was read');
      expect(bridge.applied, isEmpty, reason: 'no ordering write');
      expect(
        find.text('Fixture ${_count - 1}'),
        findsOneWidget,
        reason: 'no floating label left over',
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'touch: a long press on a host picks it up; the drag onto another row reorders',
    (tester) async {
      touchShellOverride = true;
      final bridge = _bridge(_Catalog());
      final model = await _mount(tester, bridge, _portrait);
      final before = _ids(model);
      // Plain press-and-move: no drag (the list scrolls instead).
      final swipe = await tester.startGesture(tester.getCenter(_row('host-3')));
      await swipe.moveBy(const Offset(0, -30));
      await tester.pump();
      expect(bridge.loads, 0);
      await swipe.up();
      await tester.pumpAndSettle();
      expect(bridge.applied, isEmpty);
      // The long press: the row dims, a label follows the finger.
      final hold = await tester.startGesture(tester.getCenter(_row('host-2')));
      await tester.pump(kLongPressTimeout + kPressTimeout);
      expect(bridge.loads, 1, reason: 'the pickup reads the ordering once');
      expect(
        find.text('Fixture 2'),
        findsNWidgets(2),
        reason: 'row + floating label',
      );
      await hold.moveTo(_lowerHalf(tester, 'host-5'));
      await tester.pump();
      await hold.up();
      await tester.pumpAndSettle();
      expect(
        find.text('Fixture 2'),
        findsOneWidget,
        reason: 'the label is gone',
      );
      // host-2 now follows host-5; everything else keeps its relative order.
      final expected = [
        for (final id in before)
          if (id != 'host-2') id,
      ]..insert(5, 'host-2');
      expect(bridge.applied.single, expected);
      expect(
        _ids(model),
        expected,
        reason: 'the catalog was rewritten and reloaded',
      );
      // The visible rows are drawn in the new order (the rest is below the fold).
      var top = double.negativeInfinity;
      for (final id in expected.take(8)) {
        final next = tester.getRect(_row(id)).top;
        expect(next, greaterThan(top), reason: '$id is drawn in the new order');
        top = next;
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'desktop: the mouse drag on a host row still starts at once and reorders',
    (tester) async {
      touchShellOverride = false;
      final bridge = _bridge(_Catalog());
      final model = await _mount(tester, bridge, const Size(1280, 1000));
      final before = _ids(model);
      final press = await tester.startGesture(
        tester.getCenter(_row('host-1')),
        kind: PointerDeviceKind.mouse,
      );
      await press.moveBy(const Offset(0, 12));
      await tester.pump();
      expect(bridge.loads, 1, reason: 'no long press on the desktop');
      expect(find.text('Fixture 1'), findsNWidgets(2));
      await press.moveTo(_lowerHalf(tester, 'host-4'));
      await tester.pump();
      await press.up();
      await tester.pumpAndSettle();
      final expected = [
        for (final id in before)
          if (id != 'host-1') id,
      ]..insert(4, 'host-1');
      expect(bridge.applied.single, expected);
      expect(_ids(model), expected);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'touch: a short landscape window keeps the list most of the column',
    (tester) async {
      touchShellOverride = true;
      final bridge = _bridge(_Catalog());
      await _mount(tester, bridge, _landscape);
      final list = tester.getRect(find.byKey(const ValueKey('host-list')));
      final controls = tester.getRect(
        find.byKey(const ValueKey('host-search')),
      );
      final column = tester.getRect(find.byType(HostManager));
      expect(controls.top, greaterThanOrEqualTo(50));
      expect(
        list.top - 50,
        lessThanOrEqualTo(
          (column.height - 50) * touchListControlsMaxFraction + .5,
        ),
        reason: 'the controls take at most their share of the column',
      );
      expect(list.bottom, closeTo(column.bottom, .5));
      expect(list.height, greaterThanOrEqualTo((column.height - 50) * .6 - .5));
      expect(tester.takeException(), isNull);
    },
  );
}
