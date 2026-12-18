/// Ephemeral queue metadata. PNG bytes remain on disk and in bounded SFTP chunks.
class ImageUploadTask {
  ImageUploadTask(this.session, this.host, {this.name, this.hostId});
  final String session, host;

  /// Saved host the pasted terminal belonged to; lets the finished task
  /// locate its remote file through any connected tab of that host once the
  /// original session is gone.
  final String? hostId;

  /// Display fallback before the remote path exists (clipboard file tasks
  /// know their file name up front; image tiles keep the generic label).
  final String? name;

  /// Local file feeding this task's in-flight upload; doubles as the
  /// progress/cancellation key. Null once the tile is finished.
  String? pendingLocal;
  String? path;
  String? localPath;
  int done = 0;
  int? total;
  String state = '读取剪贴板', error = '';
  bool ended = false, cancelRequested = false;
  Future<void> Function()? onCancel;
  Future<void> cancel() async {
    if (ended || cancelRequested) return;
    cancelRequested = true;
    state = '正在取消';
    await onCancel?.call();
  }

  bool get succeeded => ended && error.isEmpty && path != null;
  void apply(Map<String, dynamic> snapshot) {
    if (ended || snapshot.isEmpty) return;
    final remote = snapshot['path'],
        bytes = snapshot['done'],
        size = snapshot['total'];
    if (remote is! String ||
        !remote.startsWith('/') ||
        bytes is! int ||
        size is! int ||
        size < 0 ||
        bytes < 0 ||
        bytes > size) {
      throw const FormatException('图片上传进度无效');
    }
    path = remote;
    done = bytes;
    total = size;
    if (!cancelRequested) state = '上传中';
  }
}
