import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/prototype/files.dart';
import 'package:hspterm/prototype/model.dart';
import 'package:hspterm/run_log.dart';
import 'package:hspterm/src/rust/api.dart' as rust;
import 'package:hspterm/terminal/backend.dart';
import 'package:hspterm/workbench/model.dart';

import 'native_bridge_test.dart' show waitFor;
import 'support/local_sshd.dart';

/// Records every batch the panel asks the live model to delete; the real
/// sshd behind the model decides whether anything actually happens.
class _Recording extends LiveWorkbenchModel {
  final batches = <List<String>>[];
  final settled = <Completer<void>>[];

  @override
  Future<RemoteDeleteResult> deleteRemotePaths(
    TerminalSession session,
    List<String> paths,
  ) {
    batches.add(List.unmodifiable(paths));
    final done = Completer<void>();
    settled.add(done);
    return super.deleteRemotePaths(session, paths).whenComplete(done.complete);
  }
}

/// Pumps the widget clock while the real event queue delivers the native
/// answer, so a widget test can observe real sshd work without FakeAsync
/// blocking it. Reports whether the work finished in time.
Future<bool> _deliver(WidgetTester tester, Future<void> work) async {
  var completed = false;
  Object? failure;
  unawaited(
    work.then(
      (_) => completed = true,
      onError: (Object error) => failure = error,
    ),
  );
  for (var n = 0; n < 400 && !completed && failure == null; n++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
  }
  expect(failure, isNull);
  return completed;
}

Finder _row(String name) => find.byKey(ValueKey('file-$name'));

Future<void> _ctrlTap(WidgetTester tester, Finder row) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.tap(row);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await tester.pump();
}

Future<void> _openMenu(WidgetTester tester, Finder row) async {
  await tester.tapAt(
    tester.getCenter(row),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryMouseButton,
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

IconButton? _deleteTool(WidgetTester tester, String tip) {
  for (final button in tester.widgetList<IconButton>(
    find.byWidgetPredicate(
      (widget) =>
          widget is IconButton &&
          widget.icon is Icon &&
          (widget.icon as Icon).icon == Icons.delete_outline,
    ),
  )) {
    if (button.tooltip == tip) return button;
  }
  return null;
}

/// One disposable sshd, one live model connected to it, with a loose file
/// and a non-empty nested folder in its home listing.
Future<(LocalSshd, _Recording, LiveTerminalSession, String)> _connect(
  WidgetTester tester,
) async {
  late LocalSshd server;
  late _Recording model;
  late LiveTerminalSession a;
  late String home;
  await tester.runAsync(() async {
    await initializeRust();
    server = await LocalSshd.start();
    model = _Recording();
    await rust.unlockVault(
      path: '${server.directory.path}/delete-e2e.vault',
      password: 'test-only-delete-e2e-master',
    );
    await rust.saveProfile(
      profile: rust.Profile(
        id: '',
        name: 'delete e2e fixture',
        address: '127.0.0.1',
        port: server.port,
        username: server.username,
        privateKey: true,
      ),
      secret: server.privateKey,
      passphrase: 'test-only-passphrase',
    );
    await model.load();
    model.confirmHostKey = (_, _) async => true;
    model.openHost(model.hosts.single);
    a = model.sessions[0] as LiveTerminalSession;
    await waitFor(() => a.controller.connected, 'delete e2e SSH');
    home = server.directory.path;
    await Directory('$home/folder/sub').create(recursive: true);
    await File('$home/folder/inner.txt').writeAsString('inner');
    await File('$home/folder/sub/deep.txt').writeAsString('deep');
    await File('$home/loose.txt').writeAsString('loose');
    await model.loadDirectory(a, home);
    expect(a.files.map((f) => f.name), containsAll(['folder', 'loose.txt']));
  });
  return (server, model, a, home);
}

Future<void> _mount(
  WidgetTester tester,
  _Recording model,
  LiveTerminalSession a,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SizedBox(
          width: 1000,
          height: 700,
          child: FilesPanel(model: model, pane: a),
        ),
      ),
    ),
  );
  // Preference and view loaders answer through the native bridge.
  await _deliver(tester, Future<void>.value());
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

/// Selects the loose file and the folder, opens the menu and answers the
/// dialog with [key]; returns once the dialog is gone.
Future<void> _confirmWith(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.tap(_row('loose.txt'));
  await tester.pump();
  await _ctrlTap(tester, _row('folder'));
  await _openMenu(tester, _row('folder'));
  expect(_deleteTool(tester, '删除')?.onPressed, isNotNull);
  await tester.tap(find.byTooltip('删除'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  expect(find.text('确认永久删除 2 个项目？'), findsOneWidget);
  expect(find.textContaining('将递归删除所选目录内的内容'), findsOneWidget);
  await tester.sendKeyEvent(key);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
  expect(find.byType(AlertDialog), findsNothing);
}

Future<void> _close(
  WidgetTester tester,
  LocalSshd server,
  _Recording model,
) async {
  await tester.pumpWidget(const SizedBox());
  await _deliver(tester, model.shutdown());
  model.dispose();
  // Retire the follow/animation timers the live session scheduled on the
  // widget clock before the binding checks for leaked timers.
  for (var n = 0; n < 5; n++) {
    await tester.pump(const Duration(seconds: 1));
  }
  await tester.runAsync(() => server.close());
}

/// Desktop delete flow end to end against a disposable sshd: a multi-selection
/// with a non-empty folder, confirmed with Enter on the dialog, must reach
/// `sftpRemoveBatch` as one batch and remove every entry on the server — the
/// user-visible "confirmed but nothing happened" state is what this pins.
void main() {
  testWidgets(
    'a multi-selection with a non-empty folder, confirmed with Enter, deletes every entry on the server',
    (tester) async {
      final (server, model, a, home) = await _connect(tester);
      try {
        await _mount(tester, model, a);
        expect(_row('loose.txt'), findsOneWidget);
        expect(_row('folder'), findsOneWidget);

        AppRunLog.instance.clear();
        await _confirmWith(tester, LogicalKeyboardKey.enter);
        expect(
          model.batches,
          hasLength(1),
          reason: 'exactly one batched request',
        );
        expect(
          model.batches.single,
          unorderedEquals(['$home/loose.txt', '$home/folder']),
          reason: 'files and folders travel in the same batch',
        );
        // In flight: the live session reports the batch instead of silence.
        expect(a.sftpActivity, '正在删除 2 项…');

        expect(await _deliver(tester, model.settled.single.future), isTrue);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('已删除 2 项'), findsOneWidget);
        expect(_row('loose.txt'), findsNothing);
        expect(_row('folder'), findsNothing);
        final event = AppRunLog.instance
            .export('')
            .split('\n')
            .lastWhere((line) => line.contains('ui.fileDelete'));
        expect(event, contains('kind=remote'));
        // Counts are the selected items, not the flattened tree entries.
        expect(event, contains('count=2'));
        expect(event, contains('succeeded=2'));
        expect(event, contains('failed=0'));
        expect(event, contains('result=ok'));

        // The server itself: every entry, including the nested folder, is gone.
        await tester.runAsync(() async {
          expect(await File('$home/loose.txt').exists(), isFalse);
          expect(await File('$home/folder/inner.txt').exists(), isFalse);
          expect(await File('$home/folder/sub/deep.txt').exists(), isFalse);
          expect(await Directory('$home/folder').exists(), isFalse);
        });
        expect(
          a.directoryCache.files.keys,
          isNot(contains('$home/folder')),
          reason: 'the retired folder leaves the cache',
        );
        expect(a.path, home);
        expect(a.files.map((f) => f.name), isNot(contains('folder')));
        expect(a.sftpActivity, isNull);
        expect(tester.takeException(), isNull);
      } finally {
        await _close(tester, server, model);
      }
    },
    skip: !Platform.isLinux,
    timeout: const Timeout(Duration(minutes: 2)),
  );

  testWidgets(
    'Escape on the confirmation sends no request and the server keeps every entry',
    (tester) async {
      final (server, model, a, home) = await _connect(tester);
      try {
        await _mount(tester, model, a);
        await _confirmWith(tester, LogicalKeyboardKey.escape);
        expect(model.batches, isEmpty, reason: 'no request leaves the panel');
        await tester.runAsync(() async {
          expect(await File('$home/loose.txt').exists(), isTrue);
          expect(await File('$home/folder/inner.txt').exists(), isTrue);
        });
        expect(_row('loose.txt'), findsOneWidget);
        expect(_row('folder'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await _close(tester, server, model);
      }
    },
    skip: !Platform.isLinux,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
