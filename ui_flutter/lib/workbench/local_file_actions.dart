import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

import '../platform/android_file.dart';

/// Filesystem paths stay paths until the platform boundary. In particular,
/// Windows shell APIs must never receive file:/// URLs as lpFile.
String normalizeLocalPath(String path, {bool? windows}) {
  final win = windows ?? Platform.isWindows;
  final context = p.Context(style: win ? p.Style.windows : p.Style.posix);
  return context.normalize(context.absolute(path));
}

Uri localFileUri(String path, {bool directory = false, bool? windows}) {
  final win = windows ?? Platform.isWindows;
  final normalized = normalizeLocalPath(path, windows: win);
  return directory
      ? Uri.directory(normalized, windows: win)
      : Uri.file(normalized, windows: win);
}

/// Opens a local file or folder with the system. Android has no `file://`
/// launches at all (rejected since API 24): [openAndroidLocalPath] routes a
/// file through the FileProvider and a folder to the system file manager.
Future<bool> openLocalUri(Uri uri, {bool? directory}) async {
  if (Platform.isWindows && uri.scheme == 'file') {
    // url_launcher_windows versions differ in file-URL handling. Use the
    // runner's Unicode filesystem path API for files and directories alike.
    await const MethodChannel('hspterm/prototype_window').invokeMethod<void>(
      'openLocal',
      {'path': normalizeLocalPath(uri.toFilePath(windows: true))},
    );
    return true;
  }
  if (androidSafSupported && uri.scheme == 'file') {
    return openAndroidLocalPath(
      uri.toFilePath(),
      directory: directory ?? _looksLikeDirectory(uri),
    );
  }
  return launchUrl(uri, mode: LaunchMode.externalApplication);
}

/// A `Uri.directory` keeps its trailing slash; a plain file URI has none.
bool _looksLikeDirectory(Uri uri) => uri.path.endsWith('/');

/// 打开所在位置 of a local file: Windows selects it in Explorer through the
/// runner's Unicode `reveal` (a filesystem path, never a file:/// URL);
/// elsewhere the system opens its folder — the best a desktop file manager
/// offers there. The platform ([windows]) is a parameter like
/// [normalizeLocalPath]'s, for the tests.
Future<bool> revealLocalFile(String path, {bool? windows}) async {
  final win = windows ?? Platform.isWindows;
  final normalized = normalizeLocalPath(path, windows: win);
  // A file that vanished since the listing has nowhere to be revealed.
  if (!File(normalized).existsSync()) return false;
  if (win) {
    await const MethodChannel('hspterm/prototype_window')
        .invokeMethod<void>('reveal', {'path': normalized});
    return true;
  }
  final context = p.Context(style: win ? p.Style.windows : p.Style.posix);
  return openLocalUri(
    Uri.directory(context.dirname(normalized), windows: win),
    directory: true,
  );
}

/// Shows the system's "打开方式" picker for a local file whose type has no
/// association the app can trust (an unknown suffix): Windows opens its
/// shell picker for the path; elsewhere there is no picker to summon, so the
/// plain system launch is the best available and reports its own failure.
Future<void> showSystemOpenWith(String path) async {
  if (!Platform.isWindows) {
    final opened = await launchUrl(
      Uri.file(normalizeLocalPath(path)),
      mode: LaunchMode.externalApplication,
    );
    if (!opened) throw StateError('没有可用的系统关联程序；可使用下载另存');
    return;
  }
  final result = await Process.run('rundll32', [
    'shell32.dll,OpenAs_RunDLL',
    normalizeLocalPath(path),
  ]);
  if (result.exitCode != 0) {
    throw StateError('系统未能显示“打开方式”选择；可使用下载另存');
  }
}

/// Android: a file is shared through the FileProvider `content://` URI and
/// opened with `ACTION_VIEW` ([mimes] for "打开为"; guessed from the name
/// otherwise). A folder opens in the system file manager when it is on
/// shared storage; an app-private folder is invisible to every file manager,
/// so false comes back and the caller shows it in "本地文件" instead.
Future<bool> openAndroidLocalPath(
  String path, {
  bool? directory,
  List<String>? mimes,
}) async {
  // A Uri.directory keeps its trailing slash; the native side compares
  // and maps plain paths.
  path = normalizeLocalPath(path);
  final isDirectory = directory ?? FileSystemEntity.isDirectorySync(path);
  try {
    if (isDirectory) return await viewAndroidDirectory(path);
    await viewAndroidFile(path, mimes: mimes);
    return true;
  } on PlatformException catch (error) {
    throw StateError(androidFileError(error));
  }
}
