import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'android_file.dart';

/// Destination of a "save as" export.
///
/// Desktop: a filesystem path chosen in the native save dialog. Android: a
/// Storage Access Framework document (`ACTION_CREATE_DOCUMENT`) that has no
/// usable path, written through its `content://` URI.
class SaveDocument {
  const SaveDocument._({this.path, this.uri});

  /// A filesystem destination (desktop save dialog, or an injected test
  /// path).
  const SaveDocument.path(String this.path) : uri = null;
  final String? path;
  final String? uri;

  /// Desktop only: the directory of the picked file, for the export-memory
  /// preference. Android documents have no directory to remember.
  String? get directory {
    final value = path;
    return value == null ? null : File(value).parent.path;
  }

  Future<void> writeBytes(Uint8List bytes) async {
    final document = uri;
    if (document != null) {
      await writeAndroidDocument(document, bytes);
      return;
    }
    await File(path!).writeAsBytes(bytes, flush: true);
  }

  Future<void> writeString(String text) => writeBytes(utf8.encode(text));

  /// Produces the content through [write], a producer that needs a
  /// filesystem path (the Rust core exports). Desktop: the picked path.
  /// Android: an app-private temporary that is then streamed into the picked
  /// document and removed.
  Future<void> produce(Future<void> Function(String path) write) async {
    final document = uri;
    if (document == null) {
      await write(path!);
      return;
    }
    final cache = await getTemporaryDirectory();
    final file = File('${cache.path}/$_temporaryName');
    void remove() {
      try {
        if (file.existsSync()) file.deleteSync();
      } on FileSystemException {
        // The system cleans the cache; the export itself is complete.
      }
    }

    remove();
    try {
      await write(file.path);
      await copyAndroidDocument(document, file.path);
    } finally {
      remove();
    }
  }

  /// Name of the temporary an Android export is produced into.
  static const _temporaryName = 'hspterm-export.tmp';
}

/// Picks a destination for [suggestedName]; null when the user cancelled.
///
/// Desktop keeps the `file_selector` save dialog (its Android implementation
/// is unsupported and throws). Android creates the document through the
/// system picker up front, so the caller knows before producing the content
/// that there is somewhere to write it.
Future<SaveDocument?> pickSaveDocument({
  required String suggestedName,
  required String mimeType,
  String? initialDirectory,
  List<XTypeGroup> acceptedTypeGroups = const [],
}) async {
  if (androidSafSupported) {
    final uri = await createAndroidDocument(
      suggestedName: suggestedName,
      mimeType: mimeType,
    );
    return uri == null ? null : SaveDocument._(uri: uri);
  }
  final location = await getSaveLocation(
    initialDirectory: initialDirectory,
    suggestedName: suggestedName,
    acceptedTypeGroups: acceptedTypeGroups,
  );
  final path = location?.path;
  if (path == null || path.isEmpty) return null;
  return SaveDocument._(path: path);
}

/// Picks a destination, then produces into it through [write]. Returns false
/// when the user cancelled; a failed [write] propagates.
Future<bool> produceDocument({
  required String suggestedName,
  required String mimeType,
  required Future<void> Function(String path) write,
  String? initialDirectory,
  List<XTypeGroup> acceptedTypeGroups = const [],
}) async {
  final document = await pickSaveDocument(
    suggestedName: suggestedName,
    mimeType: mimeType,
    initialDirectory: initialDirectory,
    acceptedTypeGroups: acceptedTypeGroups,
  );
  if (document == null) return false;
  await document.produce(write);
  return true;
}
