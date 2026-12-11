import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hspterm/platform/android_file.dart';
import 'package:hspterm/workbench/file_kinds.dart';
import 'package:hspterm/workbench/file_preview.dart';

/// Android has no storage permission and no `file://` sharing: a cached
/// preview opens in another app through the FileProvider `content://` URI the
/// Kotlin side builds from the app-private path.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channel = MethodChannel('hspterm/android_file');
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test(
    'Android: a cached copy is shared by path, never launched as file://',
    () async {
      androidSafOverride = true;
      final file = File(
        '${Directory.systemTemp.createTempSync('hspterm-view-').path}/预览.txt',
      )..writeAsStringSync('x');
      try {
        final calls = <MethodCall>[];
        messenger.setMockMethodCallHandler(channel, (call) async {
          calls.add(call);
          return true;
        });
        await openCachedFile(file.path);
        expect(calls.single.method, 'viewFile');
        expect(calls.single.arguments['path'], file.absolute.path);
        expect(
          calls.single.arguments['mime'],
          isNull,
          reason: 'the Kotlin side guesses it from the name',
        );
      } finally {
        androidSafOverride = null;
        file.parent.deleteSync(recursive: true);
      }
    },
  );

  test(
    'Android: no handler for the type is reported in the user\'s terms',
    () async {
      androidSafOverride = true;
      final file = File(
        '${Directory.systemTemp.createTempSync('hspterm-view-').path}/a.bin',
      )..writeAsStringSync('x');
      try {
        messenger.setMockMethodCallHandler(channel, (call) async {
          throw PlatformException(code: 'no_handler', message: 'raw');
        });
        await expectLater(
          openCachedFile(file.path),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              '没有可打开此类型文件的应用',
            ),
          ),
        );
      } finally {
        androidSafOverride = null;
        file.parent.deleteSync(recursive: true);
      }
    },
  );

  test('a missing cached copy is refused before any share', () async {
    androidSafOverride = true;
    var shared = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      shared++;
      return true;
    });
    try {
      await expectLater(
        openCachedFile('${Directory.systemTemp.path}/hspterm-missing.bin'),
        throwsA(isA<StateError>()),
      );
      expect(shared, 0);
    } finally {
      androidSafOverride = null;
    }
  });

  test(
    'text-like kinds open in the built-in editor; media and unknown do not',
    () {
      for (final name in [
        'a.txt',
        'README.md',
        'notes.log',
        'config.json',
        'main.py',
        'Dockerfile',
        'server.conf',
        'index.html',
        'data.csv',
      ]) {
        final kind = sftpFileKind(name, folder: false, symlink: false);
        expect(isTextFileKind(kind), isTrue, reason: '$name → $kind');
      }
      for (final name in [
        'photo.jpg',
        'clip.mp4',
        'doc.pdf',
        'sheet.xlsx',
        'archive.zip',
        'app.apk',
        'font.ttf',
        'data.bin',
        'lib.so',
        'image.iso',
        'db.sqlite',
        'id.pem',
        'noextension',
      ]) {
        final kind = sftpFileKind(name, folder: false, symlink: false);
        expect(isTextFileKind(kind), isFalse, reason: '$name → $kind');
      }
      expect(isTextFileKind('文件夹'), isFalse);
      expect(isTextFileKind('符号链接'), isFalse);
    },
  );
}
