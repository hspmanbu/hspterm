package dev.hspterm.hspterm

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException

/// [FlutterActivity] with the Android-specific shell hooks HSPTerm needs.
///
/// The Flutter engine (and with it every running SSH session) lives as long
/// as this activity's engine. The system back gesture therefore must never
/// finish the activity: the second back press asks the task to move behind
/// the Home screen instead, keeping the process and its sessions alive.
/// Only the explicit "退出应用" action finishes the task, after the Dart side
/// confirmed and shut every session down.
///
/// Files: modern Android (API 29+) grants no general storage permission.
/// App-private directories need none, and anything the user keeps elsewhere
/// goes through the Storage Access Framework (`ACTION_CREATE_DOCUMENT`): an
/// export creates the document through the system picker and streams into the
/// returned `content://` URI. Opening a cached copy with another app shares a
/// FileProvider `content://` URI through `ACTION_VIEW` (`file://` URIs are
/// rejected since API 24).
///
/// [UNVERIFIED device]: written and built on Linux, verified on an x86_64
/// emulator (API 35) only.
class MainActivity : FlutterActivity() {
    private var pendingCreate: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "hspterm/android_task",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                // true only when the task really left the foreground.
                "moveTaskToBack" -> result.success(moveTaskToBack(true))
                // Explicit exit: the Dart side already confirmed and closed
                // every session; finishing here tears the engine down with it.
                "finish" -> {
                    result.success(true)
                    finishAndRemoveTask()
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "hspterm/android_file",
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "createDocument" -> createDocument(call, result)
                "writeDocument" -> writeDocument(call, result)
                "copyDocument" -> copyDocument(call, result)
                "viewFile" -> viewFile(call, result)
                else -> result.notImplemented()
            }
        }
    }

    private fun createDocument(call: MethodCall, result: MethodChannel.Result) {
        if (pendingCreate != null) {
            result.error("busy", "文件保存位置选择器已打开", null)
            return
        }
        val name = call.argument<String>("name") ?: "export"
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = call.argument<String>("mime") ?: "application/octet-stream"
            putExtra(Intent.EXTRA_TITLE, name)
        }
        try {
            pendingCreate = result
            // The picker is a separate task; this activity resumes with the
            // chosen document (or a cancellation) as the activity result.
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQUEST_CREATE_DOCUMENT)
        } catch (error: ActivityNotFoundException) {
            pendingCreate = null
            result.error("unsupported", "此设备没有可用的文件保存位置选择器", null)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQUEST_CREATE_DOCUMENT) {
            val reply = pendingCreate ?: return
            pendingCreate = null
            // A single create+write only needs the transient grant of the
            // result; nothing is persisted for later launches.
            val uri = if (resultCode == RESULT_OK) data?.data else null
            reply.success(uri?.toString())
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun writeDocument(call: MethodCall, result: MethodChannel.Result) {
        val uri = call.argument<String>("uri")
        val bytes = call.argument<ByteArray>("bytes")
        if (uri == null || bytes == null) {
            result.error("bad_args", "缺少文档或内容", null)
            return
        }
        try {
            // "wt" truncates; some providers keep the old tail with the
            // default mode.
            contentResolver.openOutputStream(Uri.parse(uri), "wt")?.use {
                it.write(bytes)
            } ?: throw IOException("无法打开所选文档进行写入")
            result.success(true)
        } catch (error: Exception) {
            result.error("write_failed", error.message ?: "写入所选文档失败", null)
        }
    }

    private fun copyDocument(call: MethodCall, result: MethodChannel.Result) {
        val uri = call.argument<String>("uri")
        val source = call.argument<String>("path")
        if (uri == null || source == null) {
            result.error("bad_args", "缺少文档或来源文件", null)
            return
        }
        val file = File(source)
        if (!file.isFile) {
            result.error("missing", "待导出的临时文件已不可用", null)
            return
        }
        try {
            contentResolver.openOutputStream(Uri.parse(uri), "wt")?.use { out ->
                file.inputStream().use { it.copyTo(out, 256 * 1024) }
                out.flush()
            } ?: throw IOException("无法打开所选文档进行写入")
            result.success(file.length())
        } catch (error: Exception) {
            result.error("write_failed", error.message ?: "写入所选文档失败", null)
        }
    }

    private fun viewFile(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path") ?: run {
            result.error("bad_args", "缺少文件路径", null)
            return
        }
        val file = File(path)
        if (!file.isFile) {
            result.error("missing", "临时文件已不可用", null)
            return
        }
        val mime = call.argument<String>("mime") ?: guessMime(file.name)
        val uri = try {
            FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        } catch (error: IllegalArgumentException) {
            Log.e(TAG, "file outside the configured FileProvider paths: $path", error)
            result.error("outside_paths", "文件不在可共享的目录内", null)
            return
        }
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime)
            // A content URI is only readable elsewhere through this grant.
            clipData = ClipData.newRawUri(file.name, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            // Several handlers: the system shows its "打开方式" chooser.
            startActivity(intent)
            result.success(true)
        } catch (error: ActivityNotFoundException) {
            result.error("no_handler", "没有可打开此类型文件的应用", null)
        }
    }

    private fun guessMime(name: String): String {
        val dot = name.lastIndexOf('.')
        if (dot < 0 || dot == name.length - 1) return "application/octet-stream"
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(
            name.substring(dot + 1).lowercase(),
        ) ?: "application/octet-stream"
    }

    override fun onDestroy() {
        // The Dart side of a pending picker is gone; nothing is answered.
        pendingCreate = null
        super.onDestroy()
    }

    companion object {
        private const val TAG = "HSPTerm"
        // Private request code; every other result goes to the plugins.
        private const val REQUEST_CREATE_DOCUMENT = 0x4853
    }
}
