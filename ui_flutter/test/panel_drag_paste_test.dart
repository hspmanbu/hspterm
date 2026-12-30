import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/app_notice.dart';
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/design.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/local_files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/workbench/local_directory_memory.dart';
import 'package:hspterm/workbench/local_files_model.dart';

/// 本地面板 ↔ SFTP 联动 on the desktop (one panel slot: the two lists are
/// never both visible): a drag of SFTP rows onto the icon rail's 本地文件
/// entry downloads them into the local panel's directory through the queue;
/// a drag of local rows onto the SFTP entry uploads them into the current
/// remote directory; the rail entry lights while the drag hovers it; the
/// SFTP list's 复制 pastes into the local panel as a download and the local
/// panel's 复制 / 剪切 pastes into the SFTP panel as an upload; and without a
/// connection the upload is refused with a notice, nothing queued.

/// The demo workspace without its transfer tiles (they overflow their fixed
/// height in the test font — a pre-existing prototype issue unrelated to the
/// rail).
WorkbenchModel _demo() {
  final m = WorkbenchModel()..demo();
  m.transfers.clear();
  m.focus!.disconnected = false;
  return m;
}

Finder rail(String id) => find.byKey(ValueKey('side-rail-$id'));

Color highlight(WidgetTester tester, String id) => tester
    .widget<ColoredBox>(find.byKey(ValueKey('side-rail-$id-drop-highlight')))
    .color;

Finder row(DemoFile f) => find.byKey(ValueKey('file-${f.name}'));

Finder localRow(String name) => find.byKey(ValueKey('local-file-$name'));

DemoFile firstFile(TerminalSession source) =>
    source.files.firstWhere((f) => !f.folder && !f.name.startsWith('.'));

/// A point inside a row's name cell: the rows are wider than the viewport,
/// so their centre may lie under the scrollbar track.
Offset rowPoint(WidgetTester tester, Finder at) =>
    tester.getTopLeft(at) + const Offset(40, 16);

Future<void> mount(WidgetTester tester, WorkbenchModel model) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1200, 800);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    PrototypeApp(
      model: model,
      terminalBuilder: (_, _) =>
          const SizedBox.expand(key: ValueKey('fake-terminal')),
    ),
  );
  await tester.pumpAndSettle();
}

/// A primary mouse drag from [from] past the slop and onto [to], held there:
/// the drag is under way and the target under the pointer is told.
Future<TestGesture> dragOnto(
  WidgetTester tester,
  Offset from,
  Offset to,
) async {
  final gesture = await tester.startGesture(
    from,
    kind: PointerDeviceKind.mouse,
  );
  await gesture.moveBy(const Offset(-6, 20));
  await tester.pump();
  await gesture.moveTo(to);
  await tester.pump();
  return gesture;
}

Future<void> rightClick(WidgetTester tester, Offset at) async {
  await tester.tapAt(
    at,
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await tester.pumpAndSettle();
}

/// Blank space of the local list: below its few rows, inside the list.
Offset localBlank(WidgetTester tester) {
  final rect = tester.getRect(
    find.byKey(const ValueKey('local-parent-directory')),
  );
  return Offset(rect.left + 60, rect.bottom + 200);
}

/// Blank space of the SFTP list: under its rows, inside the list.
Offset sftpBlank(WidgetTester tester) {
  final rect = tester.getRect(find.byKey(const ValueKey('drop-current')));
  return Offset(rect.left + 60, rect.bottom - 20);
}

Future<void> settle(WidgetTester tester, WorkbenchModel m) async {
  expect(tester.takeException(), isNull);
  await tester.pumpWidget(const SizedBox());
  m.dispose();
}

void main() {
  tearDown(() => quietNoticeNotifier.value = null);

  testWidgets(
    'desktop: a drag of an SFTP row lights the rail\'s 本地文件 entry while it hovers and downloads into the local panel\'s directory on release',
    (tester) async {
      final m = _demo();
      await mount(tester, m);
      expect(highlight(tester, 'local').a, 0);
      final file = firstFile(m.focus!);
      final gesture = await dragOnto(
        tester,
        rowPoint(tester, row(file)),
        tester.getCenter(rail('local')),
      );
      // Hovering: the entry is lit, the tooltip says what a drop does.
      expect(highlight(tester, 'local').a, greaterThan(0));
      expect(highlight(tester, 'sftp').a, 0);
      expect(find.byTooltip('松手：下载到本地文件当前目录'), findsOneWidget);
      expect(m.transfers, isEmpty, reason: 'nothing queued before the release');
      await gesture.up();
      await tester.pumpAndSettle();
      expect(highlight(tester, 'local').a, 0);
      // The panel never opened this run: the default download directory, as
      // the menu item does it, through the queue (one task, a folder one).
      expect(m.transfers.map((t) => (t.name, t.upload)), [(file.name, false)]);
      expect(
        quietNoticeNotifier.value?.message,
        '本地文件面板未打开；已加入模拟下载队列 → 默认目录「应用内部存储」',
      );
      // The rail's own tap still switches the panel: the drag changed no
      // layout state.
      expect(m.localFiles, isFalse);
      await settle(tester, m);
    },
  );

  testWidgets(
    'desktop: a drag of local rows onto the rail\'s SFTP entry uploads them into the current remote directory',
    (tester) async {
      final m = _demo();
      await mount(tester, m);
      // The local panel in front (its rows are only mounted then).
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      expect(
        find.byKey(const ValueKey('local-drag-notes.txt')),
        findsOneWidget,
      );
      final gesture = await dragOnto(
        tester,
        rowPoint(tester, localRow('notes.txt')),
        tester.getCenter(rail('sftp')),
      );
      expect(highlight(tester, 'sftp').a, greaterThan(0));
      expect(find.byTooltip('松手：上传到当前 SFTP 目录'), findsOneWidget);
      expect(find.byKey(const ValueKey('local-drag-feedback')), findsOneWidget);
      expect(m.transfers, isEmpty);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(m.transfers.map((t) => (t.name, t.upload)), [('notes.txt', true)]);
      expect(
        quietNoticeNotifier.value?.message,
        '模拟：已加入 1 个上传任务 → ${m.focus!.host.name} › ${m.focus!.path}',
      );
      // A press on another row moves the selection to it: its drag carries
      // that row alone.
      await tester.tapAt(
        rowPoint(tester, localRow('photo.jpg')),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      final second = await dragOnto(
        tester,
        rowPoint(tester, localRow('photo.jpg')),
        tester.getCenter(rail('sftp')),
      );
      await second.up();
      await tester.pumpAndSettle();
      expect(m.transfers, hasLength(2));
      expect(quietNoticeNotifier.value?.message, startsWith('模拟：已加入 1 个上传任务'));
      await settle(tester, m);
    },
  );

  testWidgets(
    'desktop: a drag of local rows onto SFTP without a connection is refused with a notice, nothing queued',
    (tester) async {
      final m = _demo();
      await mount(tester, m);
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      m.focus!.disconnected = true;
      final gesture = await dragOnto(
        tester,
        rowPoint(tester, localRow('notes.txt')),
        tester.getCenter(rail('sftp')),
      );
      expect(highlight(tester, 'sftp').a, greaterThan(0));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(m.transfers, isEmpty);
      expect(quietNoticeNotifier.value?.message, '没有已连接且已打开 SFTP 的会话；不会自动连接');
      expect(quietNoticeNotifier.value?.level, AppNoticeLevel.warning);
      await settle(tester, m);
    },
  );

  testWidgets(
    'desktop: the SFTP list\'s 复制 pastes into the local panel as a download of the current directory',
    (tester) async {
      final m = _demo();
      await mount(tester, m);
      final file = firstFile(m.focus!);
      await rightClick(tester, rowPoint(tester, row(file)));
      await tester.tap(find.byIcon(Icons.copy));
      await tester.pumpAndSettle();
      expect(m.localStore.hasRemoteClipboard, isTrue);
      expect(m.localStore.remoteClipboard?.files.single.id, file.id);
      expect(m.transfers, isEmpty, reason: 'a copy queues nothing by itself');
      // Switch to the local panel: its blank-space menu offers 粘贴, which
      // downloads the copied rows there.
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      expect(find.byType(LocalFilesPanel), findsOneWidget);
      await rightClick(tester, localBlank(tester));
      final paste = find.byKey(const ValueKey('local-blank-paste'));
      expect(tester.widget<DeskMenuItem<String>>(paste).enabled, isTrue);
      await tester.tap(find.text('粘贴'));
      await tester.pumpAndSettle();
      expect(m.transfers.map((t) => (t.name, t.upload)), [(file.name, false)]);
      expect(quietNoticeNotifier.value?.message, '已加入模拟下载队列 → 本地文件 › /应用内部存储');
      // The remote copy stays on the clipboard: it may paste again.
      expect(m.localStore.hasRemoteClipboard, isTrue);
      await settle(tester, m);
    },
  );

  testWidgets(
    'desktop: the local panel\'s 复制 pastes into the SFTP panel as an upload after a confirmation; a 剪切 uploads a copy and keeps the local sources',
    (tester) async {
      final m = _demo();
      await mount(tester, m);
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      // Copy: a press selects the row, the blank-space menu takes it.
      await tester.tapAt(
        rowPoint(tester, localRow('notes.txt')),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await rightClick(tester, localBlank(tester));
      await tester.tap(find.byKey(const ValueKey('local-blank-copy')));
      await tester.pumpAndSettle();
      expect(m.localStore.hasClipboard, isTrue);
      expect(m.localStore.hasRemoteClipboard, isFalse);
      await tester.tap(rail('sftp'));
      await tester.pumpAndSettle();
      expect(find.byType(FilesPanel), findsOneWidget);
      await rightClick(tester, sftpBlank(tester));
      await tester.tap(find.byIcon(Icons.content_paste));
      await tester.pumpAndSettle();
      expect(find.text('上传到当前远端目录？'), findsOneWidget);
      expect(m.transfers, isEmpty, reason: 'nothing before the confirmation');
      await tester.tap(find.text('上传'));
      await tester.pumpAndSettle();
      expect(m.transfers.map((t) => (t.name, t.upload)), [('notes.txt', true)]);
      expect(
        quietNoticeNotifier.value?.message,
        '模拟：已加入 1 个上传任务 → ${m.focus!.host.name} › ${m.focus!.path}',
      );
      // Cut: pasted into SFTP it uploads a copy; the local source is still
      // listed and the clipboard still holds it.
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      await tester.tapAt(
        rowPoint(tester, localRow('photo.jpg')),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await rightClick(tester, localBlank(tester));
      await tester.tap(find.byKey(const ValueKey('local-blank-cut')));
      await tester.pumpAndSettle();
      expect(m.localStore.clipboardIsCut, isTrue);
      await tester.tap(rail('sftp'));
      await tester.pumpAndSettle();
      await rightClick(tester, sftpBlank(tester));
      await tester.tap(find.byIcon(Icons.content_paste));
      await tester.pumpAndSettle();
      expect(find.textContaining('剪切的项目以复制方式上传，本地源文件保留'), findsOneWidget);
      await tester.tap(find.text('上传'));
      await tester.pumpAndSettle();
      expect(m.transfers.map((t) => (t.name, t.upload)), [
        ('notes.txt', true),
        ('photo.jpg', true),
      ]);
      expect(m.localStore.clipboardIsCut, isTrue);
      expect(m.localStore.clipboard.single.name, 'photo.jpg');
      await settle(tester, m);
    },
  );

  testWidgets(
    'desktop: 粘贴 of a remote copy whose session is gone is refused with a notice, nothing queued',
    (tester) async {
      final m = _demo();
      await mount(tester, m);
      final file = firstFile(m.focus!);
      await rightClick(tester, rowPoint(tester, row(file)));
      await tester.tap(find.byIcon(Icons.copy));
      await tester.pumpAndSettle();
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      m.focus!.disconnected = true;
      quietNoticeNotifier.value = null;
      await rightClick(tester, localBlank(tester));
      await tester.tap(find.text('粘贴'));
      await tester.pumpAndSettle();
      expect(m.transfers, isEmpty);
      expect(quietNoticeNotifier.value?.message, '没有已连接且已打开 SFTP 的会话；不会自动连接');
      await settle(tester, m);
    },
  );

  testWidgets(
    'desktop: 发送到 SFTP… picks a remote directory (remembered per host) and uploads there; the picker opens at the remembered one next time',
    (tester) async {
      final m = _demo();
      final memory = MemoryLocalSendTargetMemory();
      m.localStore = LocalFilesController(
        backend: m.localStore.backend,
        sendTargetMemory: memory,
      );
      await mount(tester, m);
      await tester.tap(rail('local'));
      await tester.pumpAndSettle();
      await tester.tapAt(
        rowPoint(tester, localRow('notes.txt')),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await rightClick(tester, rowPoint(tester, localRow('notes.txt')));
      await tester.tap(find.byKey(const ValueKey('local-menu-send-to')));
      await tester.pumpAndSettle();
      expect(find.text('发送 1 项到…'), findsOneWidget);
      expect(
        find.textContaining('上传到 ${m.focus!.host.name} 的所选目录'),
        findsOneWidget,
      );
      expect(find.text('上传到此目录'), findsOneWidget);
      // The prototype's folders under the root: walk into documents.
      await tester.tap(find.text('documents'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('remote-move-target-confirm')),
      );
      await tester.pumpAndSettle();
      expect(m.transfers.map((t) => (t.name, t.upload)), [('notes.txt', true)]);
      expect(
        await m.localStore.rememberedSendTarget(m.focus!.host.id),
        '/documents',
      );
      expect(
        quietNoticeNotifier.value?.message,
        '模拟：已加入 1 个上传任务 → ${m.focus!.host.name} › /documents',
      );
      // The picker opens at the remembered directory next time.
      await rightClick(tester, rowPoint(tester, localRow('notes.txt')));
      await tester.tap(find.byKey(const ValueKey('local-menu-send-to')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('remote-move-target-path')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('remote-move-target-path')),
          matching: find.text('documents'),
        ),
        findsOneWidget,
        reason: 'the breadcrumb names the remembered folder',
      );
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(m.transfers, hasLength(1));
      await settle(tester, m);
    },
  );
}
