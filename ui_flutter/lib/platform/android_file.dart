import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';

/// Android storage hooks of the Kotlin side (MainActivity, channel
/// `hspterm/android_file`).
///
/// Modern Android (API 29+) has no general storage permission to request:
/// app-private directories need none, and a file the user keeps elsewhere is
/// created through the Storage Access Framework. `file_selector`'s save and
/// directory dialogs are unsupported on Android, so exports go through these
/// calls instead.
const androidFileChannel = MethodChannel('hspterm/android_file');

/// Test hook: forces the Android storage-access path on a non-Android host.
@visibleForTesting
bool? androidSafOverride;

/// True on Android, where exports create documents through the system picker.
bool get androidSafSupported =>
    androidSafOverride ?? (!kIsWeb && Platform.isAndroid);

/// `ACTION_CREATE_DOCUMENT`: asks the user where to keep [suggestedName].
/// Returns the chosen `content://` URI, or null when cancelled. The URI is
/// only good for this write (a transient grant); it is never a file path.
Future<String?> createAndroidDocument({
  required String suggestedName,
  String mimeType = 'application/octet-stream',
}) => androidFileChannel.invokeMethod<String>('createDocument', {
  'name': suggestedName,
  'mime': mimeType,
});

/// Replaces the content of a picked document with [bytes].
Future<void> writeAndroidDocument(String uri, Uint8List bytes) =>
    androidFileChannel.invokeMethod<void>('writeDocument', {
      'uri': uri,
      'bytes': bytes,
    });

/// Streams an app-private file ([sourcePath]) into a picked document without
/// loading it into memory. Returns the number of bytes written.
Future<int> copyAndroidDocument(String uri, String sourcePath) async =>
    await androidFileChannel.invokeMethod<int>('copyDocument', {
      'uri': uri,
      'path': sourcePath,
    }) ??
    0;

/// Opens an app-private [path] in another app: `ACTION_VIEW` over a
/// FileProvider `content://` URI (a `file://` URI would be rejected since API
/// 24). With several handlers the system shows its "打开方式" chooser.
/// [mimeType] is guessed from the file name when null.
Future<void> viewAndroidFile(String path, {String? mimeType}) =>
    androidFileChannel.invokeMethod<void>('viewFile', {
      'path': path,
      'mime': mimeType,
    });

/// Human-readable reason for a failed document write/open.
String androidFileError(PlatformException error) => switch (error.code) {
  'no_handler' => '没有可打开此类型文件的应用',
  'unsupported' => '此设备没有可用的文件保存位置选择器',
  'outside_paths' => '文件不在可共享的目录内',
  'missing' => '临时文件已不可用',
  'busy' => '文件保存位置选择器已打开',
  _ => error.message ?? '系统文件操作失败',
};
