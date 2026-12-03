
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/terminal/controller.dart';
import 'package:hspterm/terminal/view.dart';
import 'package:hspterm/workbench/clipboard_file.dart';
import 'package:hspterm/workbench/model.dart';

import 'support/fake_backend.dart';
import 'support/terminal_cleanup.dart';
import 'transfer_connection_selection_test.dart' show session;
import 'terminal_paths_send_test.dart' show PathSessions;

class FileModel extends PathSessions {
  FileModel(super.items);
  LiveTerminalSession? selected;
  @override
  LiveTerminalSession? get focus => selected;
}

ClipboardFileEntry entry(Directory directory, int index, String name) {
  final file = File('${directory.path}${Platform.pathSeparator}$index-$name');
  file.writeAsBytesSync(List.filled(3 + index, 7));
  return ClipboardFileEntry(local: file, name: name);
}

void main() {
  test('file stream is bounded and refuses truncated, oversized and cancelled input', () async {
    final directory = await Directory.systemTemp.createTemp(
      'file-stream-test-',
    );
    try {
      final file = File('${directory.path}/one.bin');
      await writeClipboardFileStream(
        Stream.fromIterable([List.filled(10, 1), List.filled(20, 2)]),
        file,
        () => true,
        total: 30,
      );
      expect(await file.length(), 30);
      final empty = File('${directory.path}/empty.bin');
      await writeClipboardFileStream(
        const Stream.empty(),
        empty,
        () => true,
        total: 0,
      );
      expect(await empty.length(), 0);
      await expectLater(
        writeClipboardFileStream(
          Stream.value([1, 2, 3]),
          file,
          () => true,
          total: 30,
        ),
        throwsStateError,
      );
      await expectLater(
        writeClipboardFileStream(
          const Stream.empty(),
          file,
          () => true,
          total: maxClipboardFileBytes + 1,
        ),
        throwsStateError,
      );
      await expectLater(
        writeClipboardFileStream(
          Stream.value(List.filled(10, 1)),
          file,
          () => false,
        ),
        throwsStateError,
      );
    } finally {
      await directory.delete(recursive: true);
    }
  });

  test('clipboard file names keep their basename and reject unsafe input', () {
    expect(clipboardFileName(Uri.file('/tmp/报告 final.txt')), '报告 final.txt');
    expect(clipboardFileName(Uri.parse('file:///home/u/a%20b.txt')), 'a b.txt');
    for (final bad in [
      Uri.parse('file:///home/u/'),
      Uri.parse('file:///home/u/..'),
      Uri.parse('file:///home/u/.'),
      Uri.parse('file:///home/u/a\u0000b'),
      Uri.parse('file:///home/u/${'x' * 256}'),
    ]) {
      expect(() => clipboardFileName(bad), throwsStateError);
    }
  });

  testWidgets(
    'multi-file paste enqueues every file, uploads into the current SFTP directory and types the paths once',
    (tester) async {
      final source = session('Files', 1, 4);
      source.path = '/data/current';
      final model = FileModel([source])..selected = source;
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (c) {
                context = c;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      final uploads = <(String, String, String)>[];
      final pasted = <List<String>>[];
      Directory? tempDir;
      var handled = false;
      await tester.runAsync(
        () => pasteClipboardFiles(
          context,
          model,
          source,
          uris: () async => [
            Uri.file('/tmp/one.txt'),
            Uri.file('/tmp/two.txt'),
          ],
          read: (uris, directory, current) async {
            tempDir = directory;
            return [
              entry(directory, 0, 'one.txt'),
              entry(directory, 1, 'two.txt'),
            ];
          },
          upload: (id, generation, local, name, directory) async {
            expect((id, generation), (1, 4));
            uploads.add((name, directory, local));
            return '$directory/$name';
          },
          paste: (id, generation, paths) async {
            pasted.add(List.of(paths));
          },
        ).then((value) => handled = value),
      );
      await tester.pumpAndSettle();
      expect(handled, true);
      // Every file owns a finished tile carrying its own name.
      final tasks = model.imageUploads
          .where((task) => task.session == source.id)
          .toList();
      expect(tasks.length, 2);
      expect(tasks.map((task) => task.name), ['one.txt', 'two.txt']);
      expect(tasks.every((task) => task.ended && task.succeeded), isTrue);
      expect(tasks.map((task) => task.path), [
        '/data/current/one.txt',
        '/data/current/two.txt',
      ]);
      // The upload target is the session's current SFTP directory, not /tmp.
      expect(uploads.map((value) => (value.$1, value.$2)), [
        ('one.txt', '/data/current'),
        ('two.txt', '/data/current'),
      ]);
      expect(
        uploads.map((value) => value.$3.contains('hspterm-clipboard-file-')),
        everyElement(true),
      );
      expect(pasted, [
        ['/data/current/one.txt', '/data/current/two.txt'],
      ]);
      // The private temp copies always go away; no reveal/delete kept files.
      expect(tempDir!.existsSync(), false);
      expect(tasks.every((task) => task.localPath == null), isTrue);
      expect(find.textContaining('文件已上传并填入路径'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await drainAsync(tester, model.shutdown());
      model.dispose();
    },
  );

  testWidgets('no files on the clipboard is a quiet fallback, not a paste', (
    tester,
  ) async {
    final source = session('Files', 1, 4);
    final model = FileModel([source])..selected = source;
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) {
              context = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    var handled = true;
    await tester.runAsync(
      () => pasteClipboardFiles(
        context,
        model,
        source,
        uris: () async => const [],
        read: (uris, directory, current) async {
          throw StateError('must not collect anything without file URIs');
        },
        upload: (id, generation, local, name, directory) async {
          throw StateError('must not upload without file URIs');
        },
      ).then((value) => handled = value),
    );
    await tester.pumpAndSettle();
    expect(handled, false);
    expect(model.imageUploads, isEmpty);
    expect(model.beginImagePaste(source.id), true);
    model.endImagePaste(source.id);
    await tester.pumpWidget(const SizedBox());
    await drainAsync(tester, model.shutdown());
    model.dispose();
  });

  testWidgets(
    'an injected probe failure stays observable for the collector chain',
    (tester) async {
      final source = session('Files', 1, 4);
      final model = FileModel([source])..selected = source;
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (c) {
                context = c;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      // The production probe swallows an unreadable system clipboard (text
      // paste must keep working); an injected collector keeps its errors.
      await tester.runAsync(
        () => expectLater(
          pasteClipboardFiles(
            context,
            model,
            source,
            uris: () async => throw StateError('clipboard unavailable'),
            read: (uris, directory, current) async {
              throw StateError('must not collect after a failed probe');
            },
          ),
          throwsStateError,
        ),
      );
      await tester.pumpAndSettle();
      expect(model.imageUploads, isEmpty);
      await tester.pumpWidget(const SizedBox());
      await drainAsync(tester, model.shutdown());
      model.dispose();
    },
  );

  testWidgets(
    'switching the terminal mid-batch finishes the uploads but types nothing',
    (tester) async {
      final original = session('Original', 1, 4),
          other = session('Other', 2, 7);
      original.path = '/data';
      final model = FileModel([original, other])..selected = original;
      late BuildContext context;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (c) {
                context = c;
                return const SizedBox();
              },
            ),
          ),
        ),
      );
      final pasted = <List<String>>[];
      await tester.runAsync(
        () => pasteClipboardFiles(
          context,
          model,
          original,
          uris: () async => [
            Uri.file('/tmp/one.txt'),
            Uri.file('/tmp/two.txt'),
          ],
          read: (uris, directory, current) async => [
            entry(directory, 0, 'one.txt'),
            entry(directory, 1, 'two.txt'),
          ],
          upload: (id, generation, local, name, directory) async {
            model.selected = other;
            return '$directory/$name';
          },
          paste: (id, generation, paths) async {
            pasted.add(List.of(paths));
          },
        ),
      );
      await tester.pumpAndSettle();
      // Focus left during the first upload: the batch still finishes (the
      // upload path is pinned to the original session), only the terminal
      // input is skipped and offered as a copy action instead.
      expect(pasted, isEmpty);
      final tasks = model.imageUploads
          .where((task) => task.session == original.id)
          .toList();
      expect(tasks.length, 2);
      expect(tasks.every((task) => task.succeeded), isTrue);
      expect(find.textContaining('未输入路径'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await drainAsync(tester, model.shutdown());
      model.dispose();
    },
  );

  testWidgets('cancelling a queued file skips it without touching the others', (
    tester,
  ) async {
    final source = session('Files', 1, 4);
    source.path = '/data';
    final model = FileModel([source])..selected = source;
    late BuildContext context;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) {
              context = c;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    final pasted = <List<String>>[];
    await tester.runAsync(
      () => pasteClipboardFiles(
        context,
        model,
        source,
        uris: () async => [Uri.file('/tmp/one.txt'), Uri.file('/tmp/two.txt')],
        read: (uris, directory, current) async => [
          entry(directory, 0, 'one.txt'),
          entry(directory, 1, 'two.txt'),
        ],
        upload: (id, generation, local, name, directory) async {
          // Cancel the still-queued second file while the first uploads.
          final queued = model.imageUploads
              .where((task) => task.name == 'two.txt')
              .toList();
          if (queued.isNotEmpty && !queued.single.cancelRequested) {
            await queued.single.cancel();
          }
          return '$directory/$name';
        },
        cancel: (id, generation, local) async => true,
        paste: (id, generation, paths) async {
          pasted.add(List.of(paths));
        },
      ),
    );
    await tester.pumpAndSettle();
    final tasks = model.imageUploads
        .where((task) => task.session == source.id)
        .toList();
    expect(tasks.length, 2);
    expect(
      tasks.firstWhere((task) => task.name == 'one.txt').succeeded,
      isTrue,
    );
    final second = tasks.firstWhere((task) => task.name == 'two.txt');
    expect(second.cancelRequested, isTrue);
    expect(second.succeeded, isFalse);
    // Only the finished file reaches the terminal input.
    expect(pasted, [
      ['/data/one.txt'],
    ]);
    await tester.pumpWidget(const SizedBox());
    await drainAsync(tester, model.shutdown());
    model.dispose();
  });

  testWidgets(
    'right-click paste routes files before text and falls back cleanly',
    (tester) async {
      final backend = FakeBackend();
      final c = TerminalController(backend);
      await c.start();
      c.phase = 'Connected';
      c.generation = 1;
      var files = 0;
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: TerminalView(
                controller: c,
                onPasteFiles: () async {
                  files++;
                  return files == 1;
                },
                onPasteImage: () async {
                  throw StateError('the image fallback stays behind files');
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byType(TerminalView));
        await tester.pump();
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async => call.method == 'Clipboard.getData'
              ? {'text': 'plain text paste'}
              : null,
        );
        // First paste: files handled it, the text never pastes.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(files, 1);
        expect(backend.pastes, isEmpty);
        // Second paste: the file handler reports no files, so the ordinary
        // text paste continues unchanged.
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
        expect(files, 2);
        expect(backend.pastes, [('plain text paste', false)]);
      } finally {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
        await tester.pumpWidget(const SizedBox());
        await closeTerminal(tester, c);
      }
    },
  );
}
