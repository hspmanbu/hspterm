import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/prototype/queue.dart';
import 'package:hspterm/workbench/local_files_model.dart';

/// Android touch SFTP: the list scrolls with the finger, a long press starts
/// multi-select with an action bar, a tap opens; a lost connection shows a
/// banner whose button reconnects the same tab by hand; the queue is a page
/// behind the header button, never a strip under the list; the row being
/// renamed stays visible, keyboard included.
Future<void> onAndroid(Future<void> Function() body) async {
  touchShellOverride = true;
  try {
    await body();
  } finally {
    touchShellOverride = null;
  }
}

String? lastNotice() => quietNoticeNotifier.value?.message;

/// A demo session whose listing is long enough to scroll.
void longListing(TerminalSession source) {
  for (var i = 0; i < 60; i++) {
    source.files.add(
      DemoFile('extra-$i', 'extra-$i.txt', size: '1 KB', byteSize: 1024),
    );
  }
}

Future<void> mount(
  WidgetTester tester,
  WorkbenchModel m, {
  double width = 400,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: AnimatedBuilder(
        animation: m,
        builder: (_, _) => Scaffold(
          body: SizedBox(
            width: width,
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
    'Android: long press switches the toolbar row in place to 已选 + actions; the list does not move',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      longListing(m.focus!);
      m.transfers.clear();
      await mount(tester, m);
      final first = row('extra-0.txt'), second = row('extra-1.txt');
      // Idle row: 新建文件 / 新建文件夹 / 上传 / 书签 / 全局书签 / 更多 —
      // 粘贴 only once the clipboard has something.
      expect(find.byKey(const ValueKey('sftp-toolbar')), findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      for (final tool in ['new-file', 'new-folder', 'bookmarks', 'upload']) {
        expect(
          find.byKey(ValueKey('sftp-tool-$tool')),
          findsOneWidget,
          reason: tool,
        );
      }
      expect(find.byKey(const ValueKey('sftp-view-options')), findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-action-paste')), findsNothing);
      expect(find.textContaining('已选'), findsNothing);
      final list = find.byType(ListView);
      final listTop = tester.getTopLeft(list);
      final toolbarRect = tester.getRect(
        find.byKey(const ValueKey('sftp-toolbar')),
      );
      // A press without movement selects nothing until the long press fires.
      final press = await tester.startGesture(
        rowPoint(tester, first),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump();
      expect(find.textContaining('已选'), findsNothing);
      await press.cancel();
      await tester.pumpAndSettle();
      // Long press: the same row, at the same height, now 已选 + actions;
      // the list below did not move down for a separate bar.
      await longPressAt(tester, rowPoint(tester, first));
      await tester.pumpAndSettle();
      final selected = find.byKey(const ValueKey('sftp-selection-bar'));
      expect(selected, findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-toolbar')), findsNothing);
      expect(tester.getRect(selected), toolbarRect);
      expect(tester.getTopLeft(list), listTop);
      expect(find.text('已选 1'), findsOneWidget);
      // 复制 / 剪切 / 重命名 / 删除 / 下载 / 更多 — the same-host move
      // and 发送到本地文件 live in 更多 now.
      for (final action in [
        'copy',
        'cut',
        'rename',
        'delete',
        'download',
        'more',
      ]) {
        expect(
          find.byKey(ValueKey('sftp-action-$action')),
          findsOneWidget,
          reason: action,
        );
      }
      expect(find.byKey(const ValueKey('sftp-action-move')), findsNothing);
      expect(
        find.byKey(const ValueKey('sftp-action-download-local')),
        findsNothing,
      );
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
      // Cancel leaves multi-select: the idle row is back at the same place.
      await tester.tap(find.byKey(const ValueKey('sftp-action-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(find.textContaining('已选'), findsNothing);
      expect(find.byKey(const ValueKey('sftp-toolbar')), findsOneWidget);
      expect(
        tester.getRect(find.byKey(const ValueKey('sftp-toolbar'))),
        toolbarRect,
      );
      expect(tester.getTopLeft(list), listTop);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: both toolbar states fit a 360dp phone, clipboard or not',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      m.transfers.clear();
      await mount(tester, m, width: 360);
      expect(tester.takeException(), isNull, reason: 'idle row');
      final file = source.files.firstWhere((f) => !f.folder);
      await longPressAt(tester, rowPoint(tester, row(file.name)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'selected row');
      // A filled clipboard adds 粘贴 to both states.
      await tester.tap(find.byKey(const ValueKey('sftp-action-copy')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-toolbar')), findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-action-paste')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'idle row with 粘贴');
      await longPressAt(tester, rowPoint(tester, row(file.name)));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-action-paste')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'selected row with 粘贴');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 复制 closes the selection at once; 粘贴 sits in the idle toolbar and needs no selected file; 粘贴 copies into the directory shown',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      m.transfers.clear();
      await mount(tester, m);
      final file = source.files.firstWhere((f) => !f.folder);
      expect(find.byKey(const ValueKey('sftp-action-paste')), findsNothing);
      IconButton pasteButton() => tester.widget<IconButton>(
        find.descendant(
          of: find.byKey(const ValueKey('sftp-action-paste')),
          matching: find.byType(IconButton),
        ),
      );
      // 复制: the selection closes and the toolbar shows 粘贴 right away —
      // the user does not have to long-press a file again to reach it.
      await longPressAt(tester, rowPoint(tester, row(file.name)));
      await tester.tap(find.byKey(const ValueKey('sftp-action-copy')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(find.textContaining('已选'), findsNothing);
      expect(find.text('已复制 1 项，可粘贴（模拟剪贴板）'), findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-toolbar')), findsOneWidget);
      expect(pasteButton().onPressed, isNotNull);
      // Navigate to another mock folder by tapping it: 粘贴 stays put, no
      // file selected, and pasting there copies the clipboard.
      final folder = source.files.firstWhere((f) => f.folder);
      await tester.tapAt(
        rowPoint(tester, row(folder.name)),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(source.path, isNot('/home/ubuntu/project'));
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(find.byKey(const ValueKey('sftp-toolbar')), findsOneWidget);
      expect(pasteButton().onPressed, isNotNull);
      await tester.tap(find.byKey(const ValueKey('sftp-action-paste')));
      await tester.pumpAndSettle();
      expect(find.text('已粘贴 1 项（模拟；仅演示粘贴列表）'), findsOneWidget);
      expect(source.files.where((f) => f.name.contains(' 副本')), hasLength(1));
      // A copy may be pasted again.
      expect(pasteButton().onPressed, isNotNull);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 剪切 + 粘贴 moves the entry in the mock listing and uses the clipboard up',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      m.transfers.clear();
      await mount(tester, m);
      final file = source.files.firstWhere((f) => !f.folder);
      final name = file.name;
      IconButton pasteButton() => tester.widget<IconButton>(
        find.descendant(
          of: find.byKey(const ValueKey('sftp-action-paste')),
          matching: find.byType(IconButton),
        ),
      );
      await longPressAt(tester, rowPoint(tester, row(name)));
      await tester.tap(find.byKey(const ValueKey('sftp-action-cut')));
      await tester.pumpAndSettle();
      expect(find.text('已剪切 1 项，可粘贴（模拟剪贴板）'), findsOneWidget);
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(pasteButton().onPressed, isNotNull);
      final folder = source.files.firstWhere((f) => f.folder);
      await tester.tapAt(
        rowPoint(tester, row(folder.name)),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sftp-action-paste')));
      await tester.pumpAndSettle();
      expect(find.text('已粘贴 1 项（模拟；仅演示粘贴列表）'), findsOneWidget);
      expect(source.files.where((f) => f.name.contains(' 副本')), hasLength(1));
      expect(find.byKey(const ValueKey('sftp-action-paste')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 更多 offers 移动 to a folder of this host (mock) and moves there',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      source.directories['/'] = [
        DemoFile('/home', 'home', folder: true, kind: '文件夹'),
        DemoFile('/var', 'var', folder: true, kind: '文件夹'),
      ];
      await mount(tester, m);
      final file = source.files.firstWhere((f) => !f.folder);
      final name = file.name;
      await longPressAt(tester, rowPoint(tester, row(name)));
      await tester.pumpAndSettle();
      expect(find.byTooltip('移动到…'), findsNothing);
      expect(find.byTooltip('复制到…'), findsNothing);
      await tester.tap(find.byKey(const ValueKey('sftp-action-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('file-menu-move-local')));
      await tester.pumpAndSettle();
      // The picker starts at the remote root with its folders.
      expect(
        find.byKey(const ValueKey('remote-move-target-path')),
        findsOneWidget,
      );
      expect(find.text('移动 1 项到…'), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('remote-move-target-folder-var')),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('remote-move-target-confirm')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('remote-move-target-path')),
        findsNothing,
      );
      expect(lastNotice(), contains('模拟移动到 /var'));
      expect(source.files.where((f) => f.name == name), isEmpty);
      expect(
        source.directories['/var']!.where((f) => f.name == name),
        hasLength(1),
      );
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(find.byKey(const ValueKey('sftp-toolbar')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 更多 offers 打开为 under 打开, 发送到本地文件 and 下载',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      final source = m.focus!;
      await mount(tester, m);
      final file = source.files.firstWhere((f) => !f.folder);
      await longPressAt(tester, rowPoint(tester, row(file.name)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sftp-action-more')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('file-menu-open-as')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('file-menu-send-local')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('file-menu-move-local')),
        findsOneWidget,
      );
      // 打开为 sits right below 打开 in the menu column.
      final open = tester
          .getCenter(find.widgetWithText(MenuItemButton, '打开'))
          .dy;
      final openAs = tester.getCenter(find.text('打开为')).dy;
      final download = tester
          .getCenter(find.widgetWithText(MenuItemButton, '下载'))
          .dy;
      expect(open, lessThan(openAs));
      expect(openAs, lessThan(download));
      await tester.tap(find.byKey(const ValueKey('file-menu-open-as')));
      await tester.pumpAndSettle();
      for (final choice in ['text', 'media', 'package', 'other']) {
        expect(
          find.byKey(ValueKey('open-as-$choice')),
          findsOneWidget,
          reason: choice,
        );
      }
      // Mock: the choice names the MIME candidates it would offer.
      await tester.tap(find.byKey(const ValueKey('open-as-media')));
      await tester.pumpAndSettle();
      expect(lastNotice(), contains('作为 [audio/*, video/*] 打开'));
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 下载 picks the save location in the built-in 本地文件 list, never the system picker (mock)',
    (tester) => onAndroid(() async {
      final backend = _PathedBackend();
      addTearDown(() => backend.dir.deleteSync(recursive: true));
      final m = WorkbenchModel()..demo();
      m.transfers.clear();
      m.localStore = LocalFilesController(backend: backend);
      final source = m.focus!;
      await mount(tester, m);
      final file = source.files.firstWhere((f) => !f.folder);
      await longPressAt(tester, rowPoint(tester, row(file.name)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sftp-action-download')));
      await tester.pumpAndSettle();
      // The built-in list came up over the panel, starting at the app
      // storage; no file is downloaded yet.
      expect(
        find.byKey(const ValueKey('local-directory-picker')),
        findsOneWidget,
      );
      expect(find.text('选择保存位置'), findsOneWidget);
      expect(m.transfers.where((t) => !t.upload), isEmpty);
      // Cancel: nothing downloaded.
      await tester.tap(find.byKey(const ValueKey('local-picker-cancel')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local-directory-picker')),
        findsNothing,
      );
      expect(m.transfers.where((t) => !t.upload), isEmpty);
      // Cancelling closed the selection like any action; a new long press,
      // then into the Documents folder of the app storage.
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      await longPressAt(tester, rowPoint(tester, row(file.name)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sftp-action-download')));
      await tester.pumpAndSettle();
      await tester.tapAt(
        rowPoint(tester, find.byKey(const ValueKey('local-file-Documents'))),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('保存到：${backend.app.path}/Documents'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('local-picker-confirm')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local-directory-picker')),
        findsNothing,
      );
      expect(m.transfers.where((t) => !t.upload).map((t) => t.name), [
        file.name,
      ]);
      expect(
        lastNotice(),
        contains('已加入模拟下载队列 → ${backend.app.path}/Documents'),
      );
      // The selection closed with the action.
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      // The 更多 menu's 下载 goes through the same picker.
      await longPressAt(tester, rowPoint(tester, row(file.name)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sftp-action-more')));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(MenuItemButton, '下载'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('local-directory-picker')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('local-picker-cancel')));
      await tester.pumpAndSettle();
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

  testWidgets(
    'Android: no queue strip under the file list; the header button opens the queue page',
    (tester) => onAndroid(() async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(480, 900);
      tester.view.viewInsets = const FakeViewPadding();
      addTearDown(tester.view.reset);
      final m = WorkbenchModel()..demo();
      // The demo tiles overflow their fixed height in the test font
      // (pre-existing prototype issue); the queue page itself is what
      // matters here.
      m.transfers.clear();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AnimatedBuilder(
              animation: m,
              builder: (_, _) => SftpSidebar(model: m),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      // The file list owns the whole panel: no grip, no queue below it.
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(find.byKey(const ValueKey('queue-grip')), findsNothing);
      expect(find.byType(TransferQueue), findsNothing);
      expect(find.text('传输队列'), findsNothing);
      expect(tester.getSize(find.byType(FilesPanel)).height, 900);
      // The header button is the entry to the queue.
      expect(find.byKey(const ValueKey('sftp-queue')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('sftp-queue')));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isTrue);
      expect(find.byType(TransferQueue), findsOneWidget);
      expect(find.text('传输队列'), findsOneWidget);
      expect(find.byType(FilesPanel), findsNothing);
      expect(tester.getSize(find.byType(TransferQueue)).height, 900);
      // The queue's own restore button returns to the list, again without a
      // strip.
      await tester.tap(find.byKey(const ValueKey('maximize-queue')));
      await tester.pumpAndSettle();
      expect(m.queueMaximized, isFalse);
      expect(find.byType(FilesPanel), findsOneWidget);
      expect(find.byType(TransferQueue), findsNothing);
      expect(find.byKey(const ValueKey('queue-grip')), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: the renamed row is revealed, again once the keyboard is up',
    (tester) => onAndroid(() async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(480, 900);
      tester.view.viewInsets = const FakeViewPadding();
      addTearDown(tester.view.reset);
      final m = WorkbenchModel()..demo();
      longListing(m.focus!);
      await mount(tester, m);
      final position = listPosition(tester);
      Rect viewport() => tester.getRect(find.byType(ListView));
      bool inside(Finder finder, Rect rect) {
        final box = tester.getRect(finder);
        return box.top >= rect.top - 0.5 && box.bottom <= rect.bottom + 0.5;
      }

      // Select a row near the top, then scroll it far out of the list's
      // lazy cache window before asking for the rename.
      final target = row('extra-19.txt');
      await longPressAt(tester, rowPoint(tester, target));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsOneWidget);
      final drag = await tester.startGesture(
        const Offset(200, 700),
        kind: PointerDeviceKind.touch,
      );
      for (var i = 1; i <= 75; i++) {
        await drag.moveBy(const Offset(0, -14));
        await tester.pump();
      }
      await drag.up();
      await tester.pumpAndSettle();
      expect(position.pixels, greaterThan(1000));
      expect(target, findsNothing, reason: 'the row left the cache window');

      // The editor opens on a row that is not even built at that moment.
      await tester.tap(find.byKey(const ValueKey('sftp-action-rename')));
      await tester.pumpAndSettle();
      final editor = find.byKey(const ValueKey('inline-rename-field'));
      expect(editor, findsOneWidget);
      expect(find.text('extra-19.txt'), findsWidgets);
      // Centred in the list viewport (row centre 643 minus half of ~830).
      expect(position.pixels, closeTo(228, 40), reason: 'scrolled back up');
      expect(inside(editor, viewport()), isTrue);
      // Centred in the list viewport, not merely peeking over an edge.
      expect(
        (tester.getRect(editor).center.dy - viewport().center.dy).abs(),
        lessThan(120),
      );

      // The soft keyboard takes the lower 520px of the screen; the list
      // shrinks with it and the row is brought back into what is left.
      final before = viewport();
      tester.view.viewInsets = const FakeViewPadding(bottom: 520);
      await tester.pumpAndSettle();
      final shrunk = viewport();
      expect(shrunk.height, lessThan(before.height - 500));
      expect(shrunk.bottom, lessThanOrEqualTo(900 - 520));
      expect(editor, findsOneWidget);
      expect(inside(editor, shrunk), isTrue, reason: 'not under the keyboard');
      // Comfortably above the keyboard, not just its last pixels: the whole
      // row sits near the middle of what the list has left.
      expect(
        shrunk.bottom - tester.getRect(editor).bottom,
        greaterThan(60),
        reason: 'clear of the keyboard edge',
      );
      // Editing still works there.
      await tester.enterText(editor, 'renamed.txt');
      await tester.pumpAndSettle();
      expect(inside(editor, shrunk), isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets('desktop: the queue strip stays and rename does not scroll', (
    tester,
  ) async {
    expect(touchShellOverride, isNull);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.viewInsets = const FakeViewPadding();
    addTearDown(tester.view.reset);
    final m = WorkbenchModel()..demo();
    longListing(m.focus!);
    m.transfers.clear();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AnimatedBuilder(
            animation: m,
            builder: (_, _) => SftpSidebar(model: m),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    // Desktop keeps the resizable queue strip under the file list.
    expect(find.byKey(const ValueKey('queue-grip')), findsOneWidget);
    expect(find.byType(TransferQueue), findsOneWidget);
    expect(find.byType(FilesPanel), findsOneWidget);
    expect(find.byKey(const ValueKey('sftp-queue')), findsNothing);
    // Desktop rename leaves the scroll position alone: the reveal belongs
    // to the touch shell only.
    final position = listPosition(tester);
    position.jumpTo(300);
    await tester.pumpAndSettle();
    final pixels = position.pixels;
    await tester.tapAt(rowPoint(tester, row('extra-12.txt')));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inline-rename-field')), findsOneWidget);
    expect(position.pixels, pixels);
    await tester.pumpWidget(const SizedBox());
    m.dispose();
  });
  testWidgets(
    'Android: both bookmarks sit at the right end of the toolbar, directly left of 更多; 新建文件 and 新建文件夹 are tools of the bar on every width, 360dp included',
    (tester) => onAndroid(() async {
      final m = WorkbenchModel()..demo();
      m.transfers.clear();
      const tools = [
        'sftp-tool-new-file',
        'sftp-tool-new-folder',
        'sftp-tool-upload',
        'sftp-tool-bookmarks',
        'sftp-tool-global-bookmarks',
        'sftp-view-options',
      ];
      await mount(tester, m, width: 400);
      double right(String key) =>
          tester.getRect(find.byKey(ValueKey(key))).right;
      double left(String key) => tester.getRect(find.byKey(ValueKey(key))).left;
      // A wide row: everything on the bar. The actions on the left — the
      // two 新建 entries first — the two bookmark entries at the right end
      // right before 更多.
      for (final tool in tools) {
        expect(find.byKey(ValueKey(tool)), findsOneWidget, reason: tool);
      }
      expect(
        right('sftp-tool-new-file'),
        lessThanOrEqualTo(left('sftp-tool-new-folder')),
      );
      expect(
        right('sftp-tool-new-folder'),
        lessThanOrEqualTo(left('sftp-tool-upload')),
      );
      expect(
        right('sftp-tool-upload'),
        lessThanOrEqualTo(left('sftp-tool-bookmarks')),
      );
      expect(left('sftp-tool-bookmarks'), greaterThanOrEqualTo(200));
      expect(
        right('sftp-tool-bookmarks'),
        lessThanOrEqualTo(left('sftp-tool-global-bookmarks')),
      );
      expect(
        right('sftp-tool-global-bookmarks'),
        lessThanOrEqualTo(left('sftp-view-options')),
      );
      // The menu carries no copy of the 新建 entries: the bar has them.
      await tester.tap(find.byKey(const ValueKey('sftp-view-options')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('sftp-menu-global-bookmarks')),
        findsNothing,
      );
      expect(find.byKey(const ValueKey('sftp-menu-new-folder')), findsNothing);
      expect(find.text('新建文件夹'), findsNothing);
      expect(find.text('新建文件'), findsNothing);
      await tester.tapAt(const Offset(760, 560));
      await tester.pumpAndSettle();

      // A 360dp phone: the two 新建 entries stay on the bar like the rest —
      // nothing gives way. Every tool is shrunk to its target (never under
      // 32dp), on screen, enabled and tappable; the order is the same.
      await mount(tester, m, width: 360);
      expect(find.byKey(const ValueKey('sftp-tool-new-file')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('sftp-tool-new-folder')),
        findsOneWidget,
      );
      // Everything fits: the toolbar itself does not scroll.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('sftp-toolbar')),
          matching: find.byType(SingleChildScrollView),
        ),
        findsNothing,
      );
      for (final tool in tools) {
        final finder = find.byKey(ValueKey(tool));
        expect(finder, findsOneWidget, reason: tool);
        expect(finder.hitTestable(), findsOneWidget, reason: '$tool taps');
        final rect = tester.getRect(finder);
        expect(rect.width, greaterThanOrEqualTo(32), reason: '$tool width');
        expect(rect.width, lessThanOrEqualTo(40), reason: '$tool width');
        expect(rect.left, greaterThanOrEqualTo(0), reason: '$tool left');
        expect(rect.right, lessThanOrEqualTo(360), reason: '$tool right');
        expect(
          tester
              .widget<IconButton>(
                find.descendant(of: finder, matching: find.byType(IconButton)),
              )
              .onPressed,
          isNotNull,
          reason: '$tool is enabled',
        );
      }
      for (var i = 1; i < tools.length; i++) {
        expect(
          right(tools[i - 1]),
          lessThanOrEqualTo(left(tools[i])),
          reason: '${tools[i - 1]} precedes ${tools[i]}',
        );
      }
      expect(tester.takeException(), isNull, reason: 'the narrow row fits');
      // 更多 on the narrow row: the column settings, and still no 新建
      // entries — they are on the bar.
      await tester.tap(find.byKey(const ValueKey('sftp-view-options')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('sftp-menu-column-widths')),
        findsOneWidget,
      );
      expect(find.text('新建文件夹'), findsNothing);
      expect(find.text('新建文件'), findsNothing);
      await tester.tapAt(const Offset(760, 560));
      await tester.pumpAndSettle();
      // 新建文件夹 on the narrow row opens the same dialog as before.
      await tester.tap(find.byKey(const ValueKey('sftp-tool-new-folder')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.textContaining('新建文件夹'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 新建文件 on the toolbar creates an empty remote file in the directory shown; the list reveals it',
    (tester) => onAndroid(() async {
      final m = _RecordingModel()..demo();
      m.transfers.clear();
      final source = m.focus!;
      source.files.addAll(
        List.generate(40, (i) => DemoFile('f-$i', 'z-file-$i', size: '1 KB')),
      );
      await mount(tester, m, width: 360);
      final before = source.files.length;
      expect(find.byKey(const ValueKey('file-aaa-created.txt')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('sftp-tool-new-file')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('模拟：新建文件'), findsOneWidget);
      await tester.enterText(
        find.widgetWithText(TextField, '文件名称'),
        'aaa-created.txt',
      );
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      // The same entry the desktop toolbar's 新建文件 uses: the model's
      // createRemoteFile (never createRemoteDirectory), in the directory
      // shown, and the new entry is selected and scrolled into view.
      expect(m.created, ['file:aaa-created.txt']);
      expect(source.files.length, before + 1);
      final created = source.files.firstWhere(
        (f) => f.name == 'aaa-created.txt',
      );
      expect(created.folder, isFalse);
      expect(created.byteSize, 0);
      final newRow = find.byKey(const ValueKey('file-aaa-created.txt'));
      expect(newRow, findsOneWidget);
      // Scrolled into the list's visible tail (the row is wider than the
      // phone, so its centre lies under the scrollbar track; the list
      // viewport is what proves it is on screen).
      final list = find.ancestor(of: newRow, matching: find.byType(ListView));
      expect(
        tester.getRect(newRow).bottom,
        closeTo(tester.getRect(list).bottom, 1),
      );
      expect(tester.widget<Container>(newRow).color, isNotNull);
      expect(find.byKey(const ValueKey('sftp-selection-bar')), findsNothing);
      // 新建文件夹 goes through the folder entry, as before.
      await tester.tap(find.byKey(const ValueKey('sftp-tool-new-folder')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, '文件夹名称'),
        'aaa-folder',
      );
      await tester.tap(find.text('创建'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(m.created, ['file:aaa-created.txt', 'folder:aaa-folder']);
      expect(find.byKey(const ValueKey('file-aaa-folder')), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: the header draws a divider line on every column boundary; the resize zones through it and the adjust mode handles over it still work',
    (tester) => onAndroid(() async {
      final m = _RecordingModel()..demo();
      m.transfers.clear();
      await mount(tester, m, width: 400);
      Rect cell(String id) =>
          tester.getRect(find.byKey(ValueKey('sftp-column-$id')));
      Finder divider(String id) =>
          find.byKey(ValueKey('sftp-column-divider-$id'));
      final header = tester.getRect(
        find.byKey(const ValueKey('sftp-column-name')),
      );
      // A divider after every column but the last, on the boundary between
      // it and the next column, 1dp wide and through the header's height.
      final columns = fileColumnIds;
      for (final id in columns) {
        expect(
          divider(id),
          id == columns.last ? findsNothing : findsOneWidget,
          reason: 'divider after $id',
        );
      }
      for (final id in columns.take(columns.length - 1)) {
        final line = tester.getRect(divider(id));
        expect(line.width, 1, reason: id);
        expect(line.right, closeTo(cell(id).right, .01), reason: id);
        expect(line.left, closeTo(cell(id).left + cell(id).width - 1, .01));
        expect(line.top, closeTo(header.top, .01), reason: '$id top');
        expect(line.bottom, closeTo(header.bottom, .01), reason: '$id bottom');
        expect(
          divider(id).hitTestable(),
          findsNothing,
          reason: '$id paints only',
        );
      }
      // The divider takes no touches: the name column's trailing zone (the
      // last 12dp, where the line sits) still resizes from a press right
      // on it.
      final name = cell('name');
      expect(name.width, 210);
      final gesture = await tester.startGesture(
        Offset(name.right - 1, name.center.dy),
        kind: PointerDeviceKind.touch,
      );
      await gesture.moveBy(const Offset(20, 0));
      await tester.pump();
      expect(find.byKey(const ValueKey('touch-column-guide')), findsOneWidget);
      await gesture.moveBy(const Offset(30, 0));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(cell('name').width, closeTo(240, 1));
      expect(find.text('名称  ↓'), findsNothing, reason: 'no sort');
      // The divider followed the new boundary.
      expect(
        tester.getRect(divider('name')).right,
        closeTo(cell('name').right, .01),
      );
      // The adjust mode: the handle sits over the divider, on top of it
      // and tappable; dragging it resizes too.
      await longPressAt(tester, cell('name').center);
      await tester.pumpAndSettle();
      final handle = find.byKey(const ValueKey('touch-column-handle-name'));
      expect(handle, findsOneWidget);
      expect(handle.hitTestable(), findsOneWidget);
      expect(divider('name'), findsOneWidget, reason: 'the line stays');
      expect(
        tester.getRect(handle).center.dx,
        closeTo(tester.getRect(divider('name')).center.dx, 1),
      );
      final drag = await tester.startGesture(
        tester.getCenter(handle),
        kind: PointerDeviceKind.touch,
      );
      // The touch slop comes first (consumed), then the real 20dp.
      await drag.moveBy(const Offset(-20, 0));
      await tester.pump();
      await drag.moveBy(const Offset(-20, 0));
      await drag.up();
      await tester.pumpAndSettle();
      expect(cell('name').width, closeTo(220, 1));
      expect(
        tester.getRect(divider('name')).right,
        closeTo(cell('name').right, .01),
        reason: 'the line followed the handle drag',
      );
      expect(handle, findsOneWidget, reason: 'still adjusting');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: the 12dp zone at a column boundary resizes (guide line through the list, saved per host); the middle of the cell still sorts',
    (tester) => onAndroid(() async {
      final m = _RecordingModel()..demo();
      m.transfers.clear();
      await mount(tester, m, width: 400);
      Rect cell(String id) =>
          tester.getRect(find.byKey(ValueKey('sftp-column-$id')));
      final name = cell('name');
      expect(name.width, 210);
      expect(cell('size').left, name.right);
      final boundary = name.right, y = name.center.dy;
      expect(
        find.byKey(const ValueKey('file-column-name')),
        findsNothing,
        reason: 'no desktop grip on the touch shell',
      );
      // Press 6dp left of the boundary (the name column's trailing zone)
      // and drag right: the guide line appears while dragging, at the
      // boundary's new position, and runs through the whole list.
      // Like a finger, the movement crossing the touch slop comes first
      // (the recognizers consume it), then the real 40dp.
      Future<void> fingerDrag(Offset from, Offset by) async {
        final gesture = await tester.startGesture(
          from,
          kind: PointerDeviceKind.touch,
        );
        await gesture.moveBy(Offset(by.dx.sign * 20.0, 0));
        await tester.pump();
        await gesture.moveBy(by);
        await tester.pump();
        await gesture.up();
        await tester.pumpAndSettle();
      }

      final drag = await tester.startGesture(
        Offset(boundary - 6, y),
        kind: PointerDeviceKind.touch,
      );
      await drag.moveBy(const Offset(20, 0));
      await tester.pump();
      final guide = find.byKey(const ValueKey('touch-column-guide'));
      expect(guide, findsOneWidget);
      await drag.moveBy(const Offset(40, 0));
      await tester.pump();
      expect(guide, findsOneWidget);
      final line = tester.getRect(guide);
      expect(line.left, greaterThan(boundary + 20));
      expect(line.top, lessThan(y));
      expect(line.bottom, greaterThan(y + 200));
      expect(cell('size').left, closeTo(line.left + 1, 1));
      expect(find.text('名称  ↓'), findsNothing, reason: 'no sort');
      expect(find.text('大小  ↑'), findsNothing, reason: 'no sort');
      await drag.moveBy(const Offset(10, 0));
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();
      expect(guide, findsNothing);
      final saved = m.columns[m.focus!.host.id]!.widths['name']!;
      // The 20dp that crossed the touch slop are consumed; 40 + 10 applied.
      expect(saved, 260);
      expect(cell('size').width, 90, reason: 'only the left column moved');
      expect(cell('size').left, closeTo(name.right + (saved - 210), .5));
      // Dragging from the size column's leading zone (6dp right of the
      // boundary) also adjusts the name column: a boundary belongs to the
      // column on its left, from either side.
      await fingerDrag(Offset(cell('size').left + 6, y), const Offset(-30, 0));
      final shrunk = m.columns[m.focus!.host.id]!.widths['name']!;
      // The slop move is consumed, the 30dp applied.
      expect(shrunk, 230);
      expect(cell('name').width, 230);
      // The middle of a cell sorts as before, and never resizes.
      final sizeCell = cell('size');
      await tester.tapAt(sizeCell.center, kind: PointerDeviceKind.touch);
      await tester.pumpAndSettle();
      expect(find.text('大小  ↑'), findsOneWidget);
      expect(cell('size').width, 90);
      // A tap right in the zone is a resize area: it sorts nothing.
      await tester.tapAt(
        Offset(cell('size').right - 4, y),
        kind: PointerDeviceKind.touch,
      );
      await tester.pumpAndSettle();
      expect(find.text('修改时间  ↑'), findsNothing);
      expect(find.text('大小  ↑'), findsOneWidget, reason: 'unchanged');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: a long press on the header enters the adjust mode with handles; dragging a handle resizes, tapping outside or 完成 leaves it',
    (tester) => onAndroid(() async {
      final m = _RecordingModel()..demo();
      m.transfers.clear();
      await mount(tester, m, width: 400);
      Rect cell(String id) =>
          tester.getRect(find.byKey(ValueKey('sftp-column-$id')));
      Finder handle(String id) =>
          find.byKey(ValueKey('touch-column-handle-$id'));
      expect(handle('name'), findsNothing);
      final name = cell('name');
      // Long press the name header: every column boundary shows its handle.
      await longPressAt(tester, name.center);
      await tester.pumpAndSettle();
      for (final id in ['name', 'size', 'modified', 'kind']) {
        expect(handle(id), findsOneWidget, reason: id);
      }
      expect(find.byKey(const ValueKey('touch-column-done')), findsOneWidget);
      expect(handle('name').hitTestable(), findsOneWidget);
      // The handle sits on the name/size boundary.
      expect(tester.getRect(handle('name')).center.dx, closeTo(name.right, .5));
      // A tap on the header in this mode sorts nothing (名称 ascending is
      // the default sort; a tap would turn it descending).
      await tester.tapAt(name.center, kind: PointerDeviceKind.touch);
      await tester.pumpAndSettle();
      expect(find.text('名称  ↓'), findsNothing);
      expect(handle('name'), findsOneWidget, reason: 'still adjusting');
      // Drag the handle left: the name column narrows, the guide follows,
      // and the settled width is saved.
      // The touch slop comes first (consumed), then the real 30dp.
      final handleDrag = await tester.startGesture(
        tester.getCenter(handle('name')),
        kind: PointerDeviceKind.touch,
      );
      await handleDrag.moveBy(const Offset(-20, 0));
      await tester.pump();
      expect(find.byKey(const ValueKey('touch-column-guide')), findsOneWidget);
      await handleDrag.moveBy(const Offset(-30, 0));
      await tester.pump();
      await handleDrag.up();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('touch-column-guide')), findsNothing);
      expect(cell('name').width, closeTo(180, 1));
      expect(m.columns[m.focus!.host.id]!.widths['name'], closeTo(180, 1));
      expect(handle('name'), findsOneWidget);
      // A press outside the header (the blank part of the list) leaves the
      // mode; the handles are gone, the widths stay.
      await tester.tapAt(const Offset(200, 520), kind: PointerDeviceKind.touch);
      await tester.pumpAndSettle();
      expect(handle('name'), findsNothing);
      expect(find.byKey(const ValueKey('touch-column-done')), findsNothing);
      expect(cell('name').width, closeTo(180, 1));
      // Back in: 完成 leaves it as well.
      await longPressAt(tester, cell('name').center);
      await tester.pumpAndSettle();
      expect(handle('name'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('touch-column-done')));
      await tester.pumpAndSettle();
      expect(handle('name'), findsNothing);
      // Sorting works again.
      await tester.tapAt(cell('name').center, kind: PointerDeviceKind.touch);
      await tester.pumpAndSettle();
      expect(find.text('名称  ↓'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );

  testWidgets(
    'Android: 更多 → 列设置 adjusts every column with − / + and a slider, and 应用 saves the widths',
    (tester) => onAndroid(() async {
      final m = _RecordingModel()..demo();
      m.transfers.clear();
      await mount(tester, m, width: 400);
      Rect cell(String id) =>
          tester.getRect(find.byKey(ValueKey('sftp-column-$id')));
      await tester.tap(find.byKey(const ValueKey('sftp-view-options')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sftp-menu-column-widths')));
      await tester.pumpAndSettle();
      expect(find.text('列设置'), findsOneWidget);
      String value(String id) => tester
          .widget<Text>(find.byKey(ValueKey('column-width-value-$id')))
          .data!;
      expect(value('name'), '210');
      expect(value('size'), '90');
      await tester.tap(find.byKey(const ValueKey('column-width-plus-size')));
      await tester.pump();
      expect(value('size'), '110');
      await tester.tap(find.byKey(const ValueKey('column-width-minus-size')));
      await tester.pump();
      expect(value('size'), '90');
      // The slider moves in 10dp steps.
      final slider = find.byKey(const ValueKey('column-width-slider-size'));
      await tester.tapAt(tester.getCenter(slider));
      await tester.pump();
      final moved = int.parse(value('size'));
      expect(moved % 10, 0);
      expect(moved, greaterThan(90));
      // Cancel keeps the list as it was.
      await tester.tap(find.byKey(const ValueKey('column-widths-cancel')));
      await tester.pumpAndSettle();
      expect(cell('size').width, 90);
      expect(m.columns, isEmpty);
      // Apply writes the widths.
      await tester.tap(find.byKey(const ValueKey('sftp-view-options')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('sftp-menu-column-widths')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('column-width-plus-size')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('column-width-plus-size')));
      await tester.pump();
      expect(value('size'), '130');
      await tester.tap(find.byKey(const ValueKey('column-widths-apply')));
      await tester.pumpAndSettle();
      expect(cell('size').width, 130);
      expect(m.columns[m.focus!.host.id]!.widths['size'], 130);
      expect(cell('name').width, 210);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      m.dispose();
    }),
  );
}

/// Memory storage whose app root maps to a real host directory, like the
/// phone's app storage: the download-location picker has a path to return.
class _PathedBackend extends MemoryLocalStorage {
  final dir = Directory.systemTemp.createTempSync('hspterm-sftp-pick-');
  late final Directory app = Directory('${dir.path}/app')..createSync();
  @override
  LocalRoot get appRoot => LocalRoot(
    id: 'app',
    name: '应用内部存储',
    kind: LocalRootKind.app,
    path: app.path,
  );
  @override
  Future<List<LocalRoot>> roots() async => [appRoot];
}

/// A mock that keeps column layouts in memory like the live model's
/// device-local record, so remembered widths can be checked, and notes
/// which 新建 entry the toolbar sent a name through.
class _RecordingModel extends WorkbenchModel {
  final columns = <String, SftpColumnLayout>{};
  final created = <String>[];
  @override
  SftpColumnLayout? rememberedColumns(String hostId) => columns[hostId];
  @override
  void rememberColumns(String hostId, SftpColumnLayout layout) {
    columns[hostId] = layout;
  }

  @override
  Future<void> createRemoteFile(TerminalSession session, String name) {
    created.add('file:$name');
    return super.createRemoteFile(session, name);
  }

  @override
  Future<void> createRemoteDirectory(TerminalSession session, String name) {
    created.add('folder:$name');
    return super.createRemoteDirectory(session, name);
  }
}
