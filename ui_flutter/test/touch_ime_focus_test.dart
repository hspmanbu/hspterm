import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/local_storage.dart';
import 'package:hspterm/platform/touch_shell.dart';
import 'package:hspterm/prototype/app.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/view.dart';
import 'package:hspterm/workbench/local_files_model.dart';

import 'support/fake_backend.dart';

/// Memory storage whose app root maps to a real host directory, like the
/// phone's app storage: the download-location picker has a path to return.
class _PathedBackend extends MemoryLocalStorage {
  final dir = Directory.systemTemp.createTempSync('hspterm-ime-pick-');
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

/// Android touch shell, landscape (the rail, the SFTP side panel and the
/// terminal side by side): the soft keyboard belongs to the terminal alone,
/// and only a tap on the terminal raises it. Operating the SFTP panel — the
/// bookmark menu, the download-location picker, a dialog with its own text
/// field — must not bring the focus or the IME back to the terminal when
/// the menu or dialog closes, whether or not the keyboard was up before.
/// A dialog's own field still gets the IME, and the next tap on the
/// terminal raises it again.
void main() {
  Future<void> onAndroid(Future<void> Function() body) async {
    touchShellOverride = true;
    try {
      await body();
    } finally {
      touchShellOverride = null;
    }
  }

  /// The landscape workbench with a real terminal view (the demo model's
  /// sessions over fake cores) beside the SFTP panel.
  Future<({WorkbenchModel m, List<TerminalController> controllers})> mount(
    WidgetTester tester, {
    Size size = const Size(1100, 800),
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    tester.view.viewInsets = const FakeViewPadding();
    addTearDown(tester.view.reset);
    final m = WorkbenchModel()..demo();
    m.transfers.clear();
    // A local store whose app root has a real path: the download-location
    // picker can then return a directory the queue accepts.
    final backend = _PathedBackend();
    addTearDown(() => backend.dir.deleteSync(recursive: true));
    m.localStore = LocalFilesController(backend: backend);
    final controllers = <TerminalController>[];
    final bySession = <String, TerminalController>{};
    for (final session in m.sessions) {
      final c = TerminalController(FakeBackend());
      await c.start();
      c.phase = 'Connected';
      c.generation = 1;
      c.applyFrame(fixture(line: 'shell-prompt', cursorRow: 1));
      controllers.add(c);
      bySession[session.id] = c;
    }
    await tester.pumpWidget(
      PrototypeApp(
        model: m,
        terminalBuilder: (_, session) => TerminalView(
          key: ValueKey('term-${session.id}'),
          controller: bySession[session.id]!,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (m: m, controllers: controllers);
  }

  Future<void> unmount(
    WidgetTester tester,
    WorkbenchModel m,
    List<TerminalController> controllers,
  ) async {
    await tester.pumpWidget(const SizedBox());
    for (final c in controllers) {
      c.dispose();
    }
    m.dispose();
  }

  int keyboardShows(WidgetTester tester) => tester.testTextInput.log
      .where((call) => call.method == 'TextInput.show')
      .length;

  /// The terminal view of the focused session.
  Finder terminal(WorkbenchModel m) =>
      find.byKey(ValueKey('term-${m.focus!.id}'));

  /// Whether the focused session's terminal node holds the focus.
  bool terminalFocused(WidgetTester tester, WorkbenchModel m) => tester
      .widget<Focus>(
        find.descendant(of: terminal(m), matching: find.byType(Focus)).first,
      )
      .focusNode!
      .hasFocus;

  Future<void> tapTerminal(WidgetTester tester, WorkbenchModel m) async {
    await tester.tap(terminal(m));
    await tester.pumpAndSettle();
  }

  /// A tap on the terminal raised the keyboard exactly once, and nothing
  /// raised it before (connecting raises nothing on the touch shell). The
  /// keyboard is then put away like the system back key does, leaving the
  /// connection open.
  Future<void> tapAndDismissKeyboard(
    WidgetTester tester,
    WorkbenchModel m,
  ) async {
    expect(keyboardShows(tester), 0, reason: 'connecting raises nothing');
    await tapTerminal(tester, m);
    expect(keyboardShows(tester), 1);
    expect(tester.testTextInput.isVisible, isTrue);
    expect(terminalFocused(tester, m), isTrue);
    tester.testTextInput.hide();
    expect(tester.testTextInput.isVisible, isFalse);
  }

  Offset rowPoint(WidgetTester tester, Finder row) =>
      tester.getTopLeft(row) + const Offset(40, 16);

  Finder row(String name) => find.byKey(ValueKey('file-$name'));

  Future<void> longPressAt(WidgetTester tester, Offset at) async {
    final gesture = await tester.startGesture(
      at,
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(kLongPressTimeout + kPressTimeout);
    await gesture.up();
    await tester.pumpAndSettle();
  }

  testWidgets(
    'Android landscape: the bookmark menu closes without returning focus or IME to the terminal; the next tap raises it',
    (tester) => onAndroid(() async {
      final mounted = await mount(tester);
      final m = mounted.m;
      try {
        expect(find.byKey(const ValueKey('touch-rail')), findsOneWidget);
        expect(find.byType(TerminalView), findsOneWidget);
        expect(find.byType(FilesPanel), findsOneWidget);
        await tapAndDismissKeyboard(tester, m);
        await m.savePathBookmark(
          m.focus!,
          name: 'bookmark-var-log',
          path: '/var/log',
          global: false,
        );
        // The menu is a route: it takes the focus away from the terminal.
        await tester.tap(find.byKey(const ValueKey('sftp-tool-bookmarks')));
        await tester.pumpAndSettle();
        expect(find.text('收藏当前目录'), findsOneWidget);
        expect(terminalFocused(tester, m), isFalse);
        await tester.tap(find.text('bookmark-var-log'));
        await tester.pumpAndSettle();
        expect(find.text('收藏当前目录'), findsNothing);
        expect(m.focus!.path, '/var/log');
        expect(
          keyboardShows(tester),
          1,
          reason: 'the closed menu must not raise the keyboard',
        );
        expect(tester.testTextInput.isVisible, isFalse);
        expect(
          terminalFocused(tester, m),
          isFalse,
          reason: 'the focus must not return to the terminal',
        );
        // Dismissed without a choice either: the same.
        await tester.tap(find.byKey(const ValueKey('sftp-tool-bookmarks')));
        await tester.pumpAndSettle();
        expect(terminalFocused(tester, m), isFalse);
        await tester.tapAt(
          const Offset(1000, 700),
          kind: PointerDeviceKind.touch,
        );
        await tester.pumpAndSettle();
        expect(find.text('收藏当前目录'), findsNothing);
        expect(keyboardShows(tester), 1);
        expect(terminalFocused(tester, m), isFalse);
        // The bookmark manager (a dialog route without a field) opens from
        // the menu and closes with 关闭: nothing comes back either.
        await tester.tap(find.byKey(const ValueKey('sftp-tool-bookmarks')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('管理书签…'));
        await tester.pumpAndSettle();
        expect(find.text('关闭'), findsOneWidget);
        expect(terminalFocused(tester, m), isFalse);
        await tester.tap(find.text('关闭'));
        await tester.pumpAndSettle();
        expect(find.text('关闭'), findsNothing);
        expect(keyboardShows(tester), 1);
        expect(terminalFocused(tester, m), isFalse);
        // Only a tap on the terminal brings the keyboard back.
        await tapTerminal(tester, m);
        expect(keyboardShows(tester), 2);
        expect(tester.testTextInput.isVisible, isTrue);
        expect(terminalFocused(tester, m), isTrue);
        expect(tester.takeException(), isNull);
      } finally {
        await unmount(tester, m, mounted.controllers);
      }
    }),
  );

  testWidgets(
    'Android landscape: choosing the download location (the built-in 本地文件 picker) closes without focus or IME on the terminal',
    (tester) => onAndroid(() async {
      final mounted = await mount(tester);
      final m = mounted.m;
      try {
        await tapAndDismissKeyboard(tester, m);
        final file = m.focus!.files.firstWhere((f) => !f.folder);
        Future<void> openPicker() async {
          await longPressAt(tester, rowPoint(tester, row(file.name)));
          await tester.tap(find.byKey(const ValueKey('sftp-action-download')));
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey('local-directory-picker')),
            findsOneWidget,
          );
          expect(terminalFocused(tester, m), isFalse);
        }

        // Cancelled: nothing comes back to the terminal.
        await openPicker();
        await tester.tap(find.byKey(const ValueKey('local-picker-cancel')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('local-directory-picker')),
          findsNothing,
        );
        expect(keyboardShows(tester), 1);
        expect(tester.testTextInput.isVisible, isFalse);
        expect(terminalFocused(tester, m), isFalse);

        // Confirmed (the app storage's Documents folder, so the queue has a
        // path): the download is queued, the keyboard stays down and the
        // focus stays off the terminal.
        await openPicker();
        await tester.tapAt(
          rowPoint(tester, find.byKey(const ValueKey('local-file-Documents'))),
          kind: PointerDeviceKind.touch,
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('保存到：'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('local-picker-confirm')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('local-directory-picker')),
          findsNothing,
        );
        expect(m.transfers.where((t) => !t.upload).map((t) => t.name), [
          file.name,
        ]);
        expect(keyboardShows(tester), 1);
        expect(tester.testTextInput.isVisible, isFalse);
        expect(terminalFocused(tester, m), isFalse);
        // Only a tap on the terminal brings the keyboard back.
        await tapTerminal(tester, m);
        expect(keyboardShows(tester), 2);
        expect(terminalFocused(tester, m), isTrue);
        expect(tester.takeException(), isNull);
      } finally {
        await unmount(tester, m, mounted.controllers);
      }
    }),
  );

  testWidgets(
    'Android landscape: a dialog\'s own field gets the IME; the closed dialog returns neither focus nor IME to the terminal',
    (tester) => onAndroid(() async {
      final mounted = await mount(tester);
      final m = mounted.m;
      try {
        await tapAndDismissKeyboard(tester, m);
        // 新建文件夹 opens a dialog whose text field takes the focus and
        // the keyboard for itself.
        await tester.tap(find.byKey(const ValueKey('sftp-tool-new-folder')));
        await tester.pumpAndSettle();
        final field = find.widgetWithText(TextField, '文件夹名称');
        expect(field, findsOneWidget);
        expect(terminalFocused(tester, m), isFalse);
        expect(
          keyboardShows(tester),
          greaterThan(1),
          reason: 'the dialog field shows the keyboard',
        );
        await tester.enterText(field, 'dir');
        await tester.pumpAndSettle();
        expect(find.text('dir'), findsOneWidget);
        final raisedForField = keyboardShows(tester);
        // The field's own keyboard goes away with the dialog; the terminal
        // does not take either back.
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(field, findsNothing);
        expect(
          keyboardShows(tester),
          raisedForField,
          reason: 'the closed dialog must not raise the keyboard',
        );
        expect(tester.testTextInput.isVisible, isFalse);
        expect(terminalFocused(tester, m), isFalse);
        // Only a tap on the terminal brings the keyboard back.
        await tapTerminal(tester, m);
        expect(keyboardShows(tester), raisedForField + 1);
        expect(tester.testTextInput.isVisible, isTrue);
        expect(terminalFocused(tester, m), isTrue);
        expect(tester.takeException(), isNull);
      } finally {
        await unmount(tester, m, mounted.controllers);
      }
    }),
  );

  testWidgets(
    'Android landscape: with the keyboard up, a dialog closes and leaves it down until the terminal is tapped',
    (tester) => onAndroid(() async {
      final mounted = await mount(tester);
      final m = mounted.m;
      try {
        expect(keyboardShows(tester), 0);
        await tapTerminal(tester, m);
        expect(keyboardShows(tester), 1);
        // The keyboard is still up when the dialog opens: its field takes
        // the IME over, and closing the dialog puts it away — the terminal
        // does not take it back.
        await tester.tap(find.byKey(const ValueKey('sftp-tool-new-folder')));
        await tester.pumpAndSettle();
        final field = find.widgetWithText(TextField, '文件夹名称');
        final raised = keyboardShows(tester);
        expect(raised, greaterThan(1));
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(field, findsNothing);
        expect(keyboardShows(tester), raised);
        expect(terminalFocused(tester, m), isFalse);
        await tapTerminal(tester, m);
        expect(keyboardShows(tester), raised + 1);
        expect(tester.takeException(), isNull);
      } finally {
        await unmount(tester, m, mounted.controllers);
      }
    }),
  );
}
