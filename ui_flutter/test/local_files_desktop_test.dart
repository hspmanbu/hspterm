import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart';
import 'package:hspterm/platform/android_file.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/files.dart' show localFilesColumnKey;
import 'package:hspterm/prototype/local_files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/workbench/local_files_model.dart';

/// The 本地文件 panel on the desktop (the icon rail's entry): the SFTP
/// list's own mouse and keyboard — a press selects, a double click opens
/// with the system, a right click opens the file menu and the blank space
/// the folder menu, a drag on blank space sweeps a rubber band, Delete / F2
/// / Enter act on the selection — over the app's data directory, with the
/// touch shell's tap and long-press paths untouched.

const band = ValueKey('local-rubber-band');

Finder row(String name) => find.byKey(ValueKey('local-file-$name'));

bool selected(WidgetTester tester, String name) =>
    tester.widget<Container>(row(name)).color != null;

String? lastNotice() => quietNoticeNotifier.value?.message;

/// A desktop's storage: one root (the app's data directory, a real host
/// directory), the prototype's demo entries, and what the panel asked of
/// the system.
class DesktopStore extends MemoryLocalStorage {
  DesktopStore() {
    _dir = Directory.systemTemp.createTempSync('hspterm-local-desktop-');
  }
  late final Directory _dir;
  late final LocalRoot root = LocalRoot(
    id: 'app',
    name: '应用数据目录',
    kind: LocalRootKind.app,
    path: _dir.path,
  );
  final opened = <String>[], revealed = <String>[];
  int lists = 0;
  @override
  LocalRoot get appRoot => root;
  @override
  Future<List<LocalRoot>> roots() async => [root];

  /// The demo entries, standing on real paths the way the device backend
  /// lists them (a desktop's 打开所在位置 and 属性 need one).
  @override
  Future<List<LocalEntry>> list(LocalDirectory directory) async {
    lists++;
    final base = directory.path;
    return [
      for (final e in await super.list(directory))
        LocalEntry(
          name: e.name,
          directory: e.directory,
          path: base == null ? null : '$base/${e.name}',
          size: e.size,
          modifiedMillis: e.modifiedMillis,
          mime: e.mime,
        ),
    ];
  }

  @override
  Future<bool> open(LocalEntry entry, {List<String>? mimes}) async {
    opened.add(entry.name);
    return true;
  }

  @override
  Future<bool> reveal(LocalEntry entry) async {
    revealed.add(entry.name);
    return true;
  }

  void cleanup() {
    if (_dir.existsSync()) _dir.deleteSync(recursive: true);
  }
}

WorkbenchModel desktopModel(DesktopStore store) {
  final m = WorkbenchModel()..demo();
  m.localStore = LocalFilesController(backend: store);
  return m;
}

Future<void> mount(
  WidgetTester tester,
  WorkbenchModel m, {
  double width = 400,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: AnimatedBuilder(
        animation: Listenable.merge([m, m.localStore]),
        builder: (_, _) => Scaffold(
          body: SizedBox(
            width: width,
            child: LocalFilesPanel(model: m),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// A mouse press on a row: selects it, nothing else.
Future<void> press(WidgetTester tester, Finder at) async {
  await tester.tapAt(tester.getCenter(at), kind: PointerDeviceKind.mouse);
  await tester.pump();
}

/// A double click on a row.
Future<void> doubleClick(WidgetTester tester, Finder at) async {
  final point = tester.getCenter(at);
  await tester.tapAt(point, kind: PointerDeviceKind.mouse);
  await tester.pump(const Duration(milliseconds: 60));
  await tester.tapAt(point, kind: PointerDeviceKind.mouse);
  await tester.pumpAndSettle();
}

/// Right click on a row: the file menu opens there.
Future<void> rightClick(WidgetTester tester, Finder at) async {
  await tester.tapAt(
    tester.getCenter(at),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await tester.pumpAndSettle();
}

Finder menuItem(String action) => find.byKey(ValueKey('local-menu-$action'));

/// Records what the panel asks the model to remember, the way the live model
/// persists it under the 本地 key.
class _Recording extends WorkbenchModel {
  final layouts = <SftpColumnLayout>[];
  final sorts = <(String, int, bool)>[];
  @override
  bool get isMock => false;
  @override
  void rememberColumns(String hostId, SftpColumnLayout layout) =>
      layouts.add(layout);
  @override
  void rememberSort(String hostId, int column, bool ascending) =>
      sorts.add((hostId, column, ascending));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() {
    touchShellOverride = null;
    androidSafOverride = null;
    quietNoticeNotifier.value = null;
  });

  testWidgets(
    'desktop: a column grip drag and a header tap reach the model\'s 本地 width and sort memory',
    (tester) async {
      final store = DesktopStore();
      addTearDown(store.cleanup);
      final m = _Recording()..demo();
      m.localStore = LocalFilesController(backend: store);
      await mount(tester, m, width: 760);
      // The grip after 名称 widens that column by the drag's extent.
      final before = tester
          .getTopLeft(find.byKey(const ValueKey('local-column-size')))
          .dx;
      final resize = await tester.startGesture(
        tester.getCenter(find.byKey(const ValueKey('local-column-grip-name'))),
        kind: PointerDeviceKind.mouse,
      );
      await resize.moveBy(const Offset(10, 0));
      await tester.pump();
      await resize.moveBy(const Offset(30, 0));
      await tester.pump();
      await resize.up();
      await tester.pump();
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('local-column-size'))).dx,
        closeTo(before + 30, .01),
      );
      expect(m.layouts, hasLength(1));
      expect(m.layouts.single.widths['name'], 240);
      expect(m.layouts.single.order, ['name', 'size', 'modified', 'kind']);
      // A header tap sorts by that column and remembers it under 本地.
      await tester.tapAt(
        tester.getCenter(find.byKey(const ValueKey('local-column-size'))),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
      expect(find.text('大小  ↑'), findsOneWidget);
      expect(m.sorts, [(localFilesColumnKey, 1, true)]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  test(
    'the platform backend names the app root 应用数据目录 off Android, 应用内部存储 on it',
    () async {
      // Host tests: path_provider is absent, the system temp stands in.
      androidSafOverride = null;
      final desktop = PlatformLocalStorage();
      await desktop.prepare();
      expect(desktop.appRoot.name, '应用数据目录');
      androidSafOverride = true;
      final phone = PlatformLocalStorage();
      await phone.prepare();
      expect(phone.appRoot.name, '应用内部存储');
    },
  );

  testWidgets(
    'desktop header: computer icon and 本地文件; a single location shows no location pill',
    (tester) async {
      final store = DesktopStore();
      addTearDown(store.cleanup);
      final m = desktopModel(store);
      await mount(tester, m);
      expect(
        tester
            .widget<Icon>(find.byKey(const ValueKey('local-header-icon')))
            .icon,
        Icons.computer_outlined,
      );
      expect(find.byKey(const ValueKey('local-header-title')), findsOneWidget);
      expect(find.text('本地文件'), findsOneWidget);
      // One location: the dropdown would have nothing to pick; the
      // breadcrumb root names the directory and goes there.
      expect(find.byKey(const ValueKey('local-roots')), findsNothing);
      expect(find.text('/应用数据目录'), findsOneWidget);
      expect(m.localStore.directory?.path, store.root.path);
      // Two locations (the prototype's phone-shaped store) keep the pill.
      final phone = WorkbenchModel()..demo();
      await mount(tester, phone);
      expect(find.byKey(const ValueKey('local-roots')), findsOneWidget);
      // The touch shell keeps its phone icon.
      touchShellOverride = true;
      await mount(tester, phone);
      expect(
        tester
            .widget<Icon>(find.byKey(const ValueKey('local-header-icon')))
            .icon,
        Icons.phone_android_outlined,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
      phone.dispose();
    },
  );

  testWidgets(
    'a path asked for while the panel is up is revealed at once (the download notice\'s 打开所在位置 fallback)',
    (tester) async {
      final store = DesktopStore();
      addTearDown(store.cleanup);
      final m = desktopModel(store);
      await mount(tester, m);
      expect(m.localStore.directory?.relative, isEmpty);
      m.localFilesRequest = '${store.root.path}/Documents';
      m.changed();
      await tester.pumpAndSettle();
      expect(m.localFilesRequest, isNull);
      expect(m.localStore.directory?.relative, 'Documents');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'a press selects (Ctrl toggles, Shift spans), a double click opens with the system; a blank click clears',
    (tester) async {
      final store = DesktopStore();
      addTearDown(store.cleanup);
      final m = desktopModel(store);
      await mount(tester, m);
      final names = m.localStore.entries.map((e) => e.name).toList();
      expect(names, containsAll(['notes.txt', 'photo.jpg', 'Documents']));
      await press(tester, row('notes.txt'));
      expect(selected(tester, 'notes.txt'), isTrue);
      expect(selected(tester, 'photo.jpg'), isFalse);
      expect(store.opened, isEmpty, reason: 'a press opens nothing');
      // Ctrl+click adds, a Ctrl+click on the selected row toggles it off.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await press(tester, row('photo.jpg'));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(selected(tester, 'notes.txt'), isTrue);
      expect(selected(tester, 'photo.jpg'), isTrue);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await press(tester, row('photo.jpg'));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(selected(tester, 'photo.jpg'), isFalse);
      // Shift spans from the anchor (notes.txt) to the clicked row.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await press(tester, row('photo.jpg'));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(selected(tester, 'notes.txt'), isTrue);
      expect(selected(tester, 'photo.jpg'), isTrue);
      // A click on the blank space below the rows clears; Ctrl keeps it.
      final list = tester.getRect(find.byType(ListView));
      final below = Offset(list.left + 30, list.bottom - 20);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.tapAt(below, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(selected(tester, 'notes.txt'), isTrue);
      await tester.tapAt(below, kind: PointerDeviceKind.mouse);
      await tester.pump();
      expect(selected(tester, 'notes.txt'), isFalse);
      // Double click: a file goes to the system's default program, a
      // folder is listed.
      await doubleClick(tester, row('notes.txt'));
      expect(store.opened, ['notes.txt']);
      await doubleClick(tester, row('Documents'));
      expect(m.localStore.directory?.relative, 'Documents');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'the file menu: 打开所在位置, 复制 / 剪切 / 粘贴, 重命名, 删除, 新建, 刷新 and 属性 act on the row; the selection stays',
    (tester) async {
      final store = DesktopStore();
      addTearDown(store.cleanup);
      final m = desktopModel(store);
      await mount(tester, m);
      expect(selected(tester, 'notes.txt'), isFalse);
      // A right click selects the row it is on and opens the menu there.
      await rightClick(tester, row('notes.txt'));
      expect(selected(tester, 'notes.txt'), isTrue);
      for (final label in [
        '打开',
        '打开所在位置',
        '复制',
        '剪切',
        '粘贴',
        '重命名',
        '删除',
        '新建文件',
        '新建文件夹',
        '刷新目录',
        '属性',
        '发送到 SFTP',
      ]) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      // 打开所在位置 goes to the system file manager.
      await tester.tap(find.text('打开所在位置'));
      await tester.pumpAndSettle();
      expect(store.revealed, ['notes.txt']);
      expect(
        selected(tester, 'notes.txt'),
        isTrue,
        reason: 'a desktop keeps its selection',
      );
      // 复制 keeps the rows selected and puts them on the clipboard.
      await rightClick(tester, row('notes.txt'));
      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();
      expect(m.localStore.hasClipboard, isTrue);
      expect(selected(tester, 'notes.txt'), isTrue);
      expect(lastNotice(), '已复制 1 项，可粘贴');
      // 重命名 through the dialog.
      await rightClick(tester, row('notes.txt'));
      await tester.tap(menuItem('rename'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('local-rename-field')),
        'renamed.txt',
      );
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(m.localStore.entries.map((e) => e.name), contains('renamed.txt'));
      // 属性 shows what the listing knows.
      await rightClick(tester, row('renamed.txt'));
      await tester.tap(menuItem('properties'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local-properties-dialog')),
        findsOneWidget,
      );
      expect(find.text('renamed.txt 的属性'), findsOneWidget);
      expect(find.text('${store.root.path}/renamed.txt'), findsOneWidget);
      expect(find.text('修改时间'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('local-properties-close')));
      await tester.pumpAndSettle();
      // 刷新目录 lists again.
      final before = store.lists;
      await rightClick(tester, row('renamed.txt'));
      await tester.tap(menuItem('refresh'));
      await tester.pumpAndSettle();
      expect(store.lists, greaterThan(before));
      // 删除 asks, then removes.
      await rightClick(tester, row('renamed.txt'));
      await tester.tap(menuItem('delete'));
      await tester.pumpAndSettle();
      expect(find.text('删除“renamed.txt”？'), findsOneWidget);
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(
        m.localStore.entries.map((e) => e.name),
        isNot(contains('renamed.txt')),
      );
      expect(
        row('renamed.txt'),
        findsNothing,
        reason: 'a vanished row leaves the selection',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'the blank-space menu: 新建文件 / 新建文件夹 / 粘贴 / 刷新目录 need no selection; 复制 / 剪切 appear with one',
    (tester) async {
      final store = DesktopStore();
      addTearDown(store.cleanup);
      final m = desktopModel(store);
      await mount(tester, m);
      final list = tester.getRect(find.byType(ListView));
      final below = Offset(list.left + 30, list.bottom - 20);
      await tester.tapAt(
        below,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      expect(find.text('新建文件'), findsOneWidget);
      expect(find.text('新建文件夹'), findsOneWidget);
      expect(find.text('刷新目录'), findsOneWidget);
      expect(find.text('粘贴'), findsOneWidget);
      expect(find.text('复制'), findsNothing);
      expect(find.text('剪切'), findsNothing);
      // 新建文件夹 through the dialog.
      await tester.tap(find.byKey(const ValueKey('local-blank-new-folder')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('local-new-folder-field')),
        'ideas',
      );
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(m.localStore.entries.map((e) => e.name), contains('ideas'));
      // Copy a file, enter the empty folder, paste there through the
      // blank menu: the copy lands, nothing else is touched.
      await press(tester, row('notes.txt'));
      await rightClick(tester, row('notes.txt'));
      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();
      await doubleClick(tester, row('ideas'));
      expect(m.localStore.directory?.relative, 'ideas');
      expect(m.localStore.entries, isEmpty);
      await tester.tapAt(
        below,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('local-blank-paste')));
      await tester.pumpAndSettle();
      expect(m.localStore.entries.map((e) => e.name), ['notes.txt']);
      // With a selection the blank menu offers 复制 / 剪切 as well.
      await press(tester, row('notes.txt'));
      await tester.tapAt(
        below,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pumpAndSettle();
      expect(find.text('复制'), findsOneWidget);
      expect(find.text('剪切'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('local-blank-cut')));
      await tester.pumpAndSettle();
      expect(m.localStore.clipboardIsCut, isTrue);
      expect(selected(tester, 'notes.txt'), isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'Delete / F2 / Enter / Ctrl+A act on the selection from the list; the filter field keeps its own keys',
    (tester) async {
      final store = DesktopStore();
      addTearDown(store.cleanup);
      final m = desktopModel(store);
      await mount(tester, m);
      // Ctrl+A from the list selects every row.
      await press(tester, row('notes.txt'));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      for (final f in m.localStore.entries) {
        expect(selected(tester, f.name), isTrue, reason: f.name);
      }
      // F2 renames the single selected row.
      await press(tester, row('notes.txt'));
      await tester.sendKeyEvent(LogicalKeyboardKey.f2);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('local-rename-field')), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      // Enter opens it.
      await press(tester, row('notes.txt'));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(store.opened, ['notes.txt']);
      // Delete asks first.
      await press(tester, row('notes.txt'));
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();
      expect(find.text('删除“notes.txt”？'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(m.localStore.entries.map((e) => e.name), contains('notes.txt'));
      // The filter field owns its keys: with it focused, Delete edits text.
      await tester.tap(find.byKey(const ValueKey('local-view-options')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('筛选当前目录'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('local-filter-field')),
        'notes',
      );
      await tester.pump();
      await press(tester, row('notes.txt'));
      await tester.tap(find.byKey(const ValueKey('local-filter-field')));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pumpAndSettle();
      expect(find.text('删除“notes.txt”？'), findsNothing);
      expect(find.textContaining('删除'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'a drag on the blank list space sweeps a rubber band: the rows it crosses are selected, Ctrl adds, Shift spans from the anchor',
    (tester) async {
      final store = DesktopStore();
      addTearDown(store.cleanup);
      final m = desktopModel(store);
      // Wide enough for the four columns (560) to leave blank space to
      // their right inside the viewport, clear of the scrollbar strip.
      await mount(tester, m, width: 760);
      final list = tester.getRect(find.byType(ListView));
      expect(list.right + 30, lessThan(760 - 14));
      // Display order: the folder first, then the files by name.
      final order = [for (final f in m.localStore.entries) f.name]
        ..sort((a, b) {
          final fa = m.localStore.entries.firstWhere((e) => e.name == a);
          final fb = m.localStore.entries.firstWhere((e) => e.name == b);
          if (fa.directory != fb.directory) return fa.directory ? -1 : 1;
          return a.compareTo(b);
        });
      expect(order, [
        'Documents',
        'backup-2026-12-11.tar',
        'notes.txt',
        'photo.jpg',
      ]);
      Rect rowRect(int i) => tester.getRect(row(order[i]));
      expect(
        rowRect(3).bottom,
        lessThan(list.bottom - 40),
        reason: 'blank space below the rows',
      );
      // Below the rows: under the slop nothing, past it the rectangle
      // appears and the rows it crosses join the selection.
      final below = Offset(list.left + 30, list.bottom - 20);
      final gesture = await tester.startGesture(
        below,
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveBy(const Offset(0, -2));
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      await gesture.moveTo(Offset(list.left + 120, rowRect(1).center.dy));
      await tester.pump();
      expect(find.byKey(band), findsOneWidget);
      final rect = tester.getRect(find.byKey(band));
      expect(rect.left, closeTo(list.left + 30, .01));
      expect(rect.right, closeTo(list.left + 120, .01));
      expect(rect.top, closeTo(rowRect(1).center.dy, .01));
      expect(rect.bottom, closeTo(list.bottom - 20, .01));
      // The row whose centre the band reached counts, and everything below.
      expect(selected(tester, order[1]), isTrue);
      expect(selected(tester, order[2]), isTrue);
      expect(selected(tester, order[3]), isTrue);
      expect(selected(tester, order[0]), isFalse);
      await gesture.up();
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expect(selected(tester, order[1]), isTrue);
      // Ctrl adds the swept rows to the selection held when the band
      // appeared.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      final add = await tester.startGesture(
        Offset(list.right + 30, rowRect(0).center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await add.moveBy(const Offset(-10, 0));
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await add.moveTo(Offset(list.right + 30, rowRect(1).center.dy));
      await tester.pump();
      expect(selected(tester, order[0]), isTrue);
      expect(selected(tester, order[1]), isTrue);
      expect(
        selected(tester, order[2]),
        isTrue,
        reason: 'Ctrl keeps what was selected',
      );
      await add.up();
      await tester.pump();
      // Shift spans from the anchor (the last row the band set) to the
      // swept rows.
      await press(tester, row(order[3]));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      final span = await tester.startGesture(
        Offset(list.right + 30, rowRect(1).center.dy),
        kind: PointerDeviceKind.mouse,
      );
      await span.moveBy(const Offset(-10, 0));
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await span.moveTo(Offset(list.right + 30, rowRect(2).center.dy));
      await tester.pump();
      await span.up();
      await tester.pump();
      expect(selected(tester, order[1]), isTrue);
      expect(selected(tester, order[2]), isTrue);
      expect(selected(tester, order[3]), isTrue);
      expect(selected(tester, order[0]), isFalse);
      // A drag that starts on a row keeps the press-select and never
      // draws the rectangle.
      final start = tester.getCenter(row(order[0]));
      final onRow = await tester.startGesture(
        start,
        kind: PointerDeviceKind.mouse,
      );
      await onRow.moveTo(Offset(start.dx, list.bottom - 20));
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      expect(selected(tester, order[0]), isTrue);
      await onRow.up();
      await tester.pumpAndSettle();
      expect(find.byKey(band), findsNothing);
      expect(store.opened, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );

  testWidgets(
    'Android touch shell: a finger drag never bands and a tap still opens directly',
    (tester) async {
      touchShellOverride = true;
      final store = DesktopStore();
      addTearDown(store.cleanup);
      final m = desktopModel(store);
      await mount(tester, m);
      final list = tester.getRect(find.byType(ListView));
      final drag = await tester.startGesture(
        Offset(list.left + 30, list.bottom - 20),
        kind: PointerDeviceKind.touch,
      );
      await drag.moveBy(const Offset(0, -120));
      await tester.pump();
      expect(find.byKey(band), findsNothing);
      await drag.up();
      await tester.pumpAndSettle();
      // A tap opens at once, no selection first.
      await tester.tap(row('notes.txt'));
      await tester.pumpAndSettle();
      expect(store.opened, ['notes.txt']);
      expect(selected(tester, 'notes.txt'), isFalse);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    },
  );
}
