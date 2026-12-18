package dev.hspterm.hspterm

import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.Settings
import android.util.Log
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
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
/// Downloads and the "本地文件" panel: on Android 11+ the user is sent to the
/// system settings page (`ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION`) to
/// turn on "所有文件访问权限" (`MANAGE_EXTERNAL_STORAGE`); once granted,
/// `Environment.isExternalStorageManager()` is true and the Dart side reads
/// `/storage/emulated/0` — the root and its first-level folders, which the
/// `ACTION_OPEN_DOCUMENT_TREE` picker refuses to grant — with plain file
/// I/O. Without the grant (and on Android 10 and below, where the setting
/// does not exist) the panel keeps the Storage Access Framework: the user
/// picks shared-storage folders through `ACTION_OPEN_DOCUMENT_TREE`
/// (persisted grants, no storage permission). Folders open in the system
/// file manager (DocumentsUI, which handles `ACTION_VIEW` of a
/// `vnd.android.document/directory` document); documents open by their
/// tree-scoped URI so the grant travels with the intent; a downloaded file
/// on shared storage opens through the FileProvider.
///
/// [UNVERIFIED device]: written and built on Linux, verified on an x86_64
/// emulator (API 35) only.
class MainActivity : FlutterActivity() {
    private var pendingCreate: MethodChannel.Result? = null
    private var pendingTree: MethodChannel.Result? = null

    /** The system verification prompt of "信任本机", to end it when the activity goes. */
    private var pendingPrompt: UnlockPrompt? = null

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
                "viewDirectory" -> result.success(viewDirectory(call.argument<String>("path")!!))
                "viewDocument" -> result.success(viewDocument(call, result))
                "pickTree" -> pickTree(result)
                "allFilesAccess" -> result.success(allFilesAccess())
                "requestAllFilesAccess" -> result.success(requestAllFilesAccess())
                "listRoots" -> result.success(LocalDocuments.roots(this).map { it.toMap() })
                // The removable volumes (USB / OTG drives, SD cards) mounted
                // now: roots of their own under "所有文件访问权限".
                "listVolumes" -> result.success(LocalDocuments.volumes(this).map { it.toMap() })
                "listTree" -> listTree(call, result)
                "releaseTree" -> releaseTree(call, result)
                "copyDocumentToCache" -> copyDocumentToCache(call, result)
                "createTreeDirectory" -> treeMutation(call, result) { tree, parent, arguments ->
                    LocalDocuments.createDirectory(this, tree, parent, arguments.argument<String>("name")!!)?.toString()
                }
                "writeTreeDocument" -> writeTreeDocument(call, result)
                "renameTreeDocument" -> treeMutation(call, result) { tree, parent, arguments ->
                    LocalDocuments.rename(this, Uri.parse(arguments.argument<String>("uri")!!), arguments.argument<String>("name")!!)?.toString()
                }
                "deleteTreeDocument" -> treeMutation(call, result) { _, _, arguments ->
                    if (LocalDocuments.delete(this, Uri.parse(arguments.argument<String>("uri")!!))) "deleted" else null
                }
                else -> result.notImplemented()
            }
        }
        // "信任本机": the master password sealed by an Android Keystore key
        // (see TrustedUnlock.kt). The Dart side owns the switch; this channel
        // only stores, reads back and deletes the material under a vault token.
        // The system prompt (UnlockPrompt) blocks until the user answers, so
        // the channel runs on its own worker instead of the platform thread.
        val unlockPrompt = UnlockPrompt(this)
        pendingPrompt = unlockPrompt
        val unlock = TrustedUnlockStore(
            File(filesDir, "hspterm/unlock"),
            AndroidUnlockKeys(this),
        ) { line -> Log.i(UnlockPrompt.TAG, line) }
        val unlockChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "hspterm/android_unlock",
            StandardMethodCodec.INSTANCE,
            flutterEngine.dartExecutor.binaryMessenger.makeBackgroundTaskQueue(),
        )
        unlockChannel.setMethodCallHandler { call, result ->
            val token = call.argument<String>("token")
            if (call.method != "secure" && call.method != "capabilities" && token == null) {
                result.error("bad_args", "缺少解锁标识", null)
                return@setMethodCallHandler
            }
            try {
                when (call.method) {
                    "secure" -> result.success(unlock.capabilities().lockScreen)
                    "capabilities" -> result.success(unlock.capabilities().toMap())
                    "available" -> result.success(unlock.available(token!!))
                    "mode" -> result.success(unlock.mode(token!!)?.wire)
                    "protect" -> {
                        val password = call.argument<ByteArray>("password")
                        if (password == null) {
                            result.error("bad_args", "缺少主密码", null)
                            return@setMethodCallHandler
                        }
                        val mode = UnlockMode.fromWire(call.argument<String>("mode"))
                        if (mode == null) {
                            result.error("bad_args", "缺少保护模式", null)
                            return@setMethodCallHandler
                        }
                        try {
                            unlock.protect(token!!, password, mode, unlockPrompt)
                        } finally {
                            // The copy the codec handed us; the message buffer itself is the engine's.
                            password.fill(0)
                        }
                        result.success(null)
                    }
                    "unprotect" -> result.success(unlock.unprotect(token!!, unlockPrompt))
                    "remove" -> {
                        unlock.remove(token!!)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: UnlockFailure) {
                Log.i(UnlockPrompt.TAG, "channel method=${call.method} reason=${error.code}")
                result.error(error.code, error.message, null)
            } catch (error: Exception) {
                // Keystore outage: a fixed code, the class name as detail, no payload.
                Log.w(TAG, "unlock cache unavailable: ${error.javaClass.simpleName}")
                result.error("keystore", "本机解锁存储不可用", error.javaClass.simpleName)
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

    /// `ACTION_OPEN_DOCUMENT_TREE`: the user picks a folder the app may
    /// browse from then on. The grant is persisted so the "本地文件" roots
    /// survive restarts; it is released only by the explicit "取消授权".
    private fun pickTree(result: MethodChannel.Result) {
        if (pendingTree != null) {
            result.error("busy", "目录授权选择器已打开", null)
            return
        }
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
        }
        try {
            pendingTree = result
            @Suppress("DEPRECATION")
            startActivityForResult(intent, REQUEST_OPEN_DOCUMENT_TREE)
        } catch (error: ActivityNotFoundException) {
            pendingTree = null
            result.error("unsupported", "此设备没有可用的目录授权选择器", null)
        }
    }

    /// Android 11+ "所有文件访问权限" (`MANAGE_EXTERNAL_STORAGE`): whether the
    /// setting exists on this Android version, whether it is on for this
    /// app, and the shared-storage root it unlocks (`/storage/emulated/0`).
    /// Android 10 and below have neither the setting nor the need: the
    /// caller keeps the Storage Access Framework.
    private fun allFilesAccess(): Map<String, Any?> {
        val supported = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R
        return mapOf(
            "supported" to supported,
            "granted" to (supported && Environment.isExternalStorageManager()),
            "root" to LocalDocuments.sharedStorageRoot(),
        )
    }

    /// Opens the system page where the user turns on "所有文件访问权限" for
    /// this app. The app-specific page is preferred; ROMs without it get the
    /// generic one. The page is a separate activity, so the caller re-checks
    /// [allFilesAccess] when it resumes. False when the device has neither.
    private fun requestAllFilesAccess(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return false
        val appPage = Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION).apply {
            data = Uri.parse("package:$packageName")
        }
        if (start(appPage)) return true
        return start(Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION))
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
        if (requestCode == REQUEST_OPEN_DOCUMENT_TREE) {
            val reply = pendingTree ?: return
            pendingTree = null
            val uri = if (resultCode == RESULT_OK) data?.data else null
            if (uri == null) {
                reply.success(null)
                return
            }
            try {
                // Take only what the picker offered; a provider that refuses
                // persistence still works for this launch and is listed again
                // only while the process lives (see listRoots: persisted only).
                contentResolver.takePersistableUriPermission(
                    uri,
                    Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
                )
            } catch (error: SecurityException) {
                Log.w(TAG, "tree grant is not persistable: ${uri.lastPathSegment}", error)
            }
            val root = LocalDocuments.TreeRoot(uri.toString(), LocalDocuments.treeName(this, uri), LocalDocuments.treePath(uri))
            reply.success(root.toMap())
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

    /// Opens a local file in another app. [mime] is one MIME pattern;
    /// [mimes] ("打开为") lists candidates in order of preference and the
    /// first with a handler wins. Without either the type is guessed from the
    /// name, falling back to `*/*` for unknown extensions (the user asked to
    /// open the file; a generic "no handler" for an unknown suffix would
    /// hide every app that accepts anything).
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
        val mimes = call.argument<List<String>>("mimes")
            ?: listOf(call.argument<String>("mime") ?: guessedMime(file.name))
        val uri = try {
            FileProvider.getUriForFile(this, "$packageName.fileprovider", file)
        } catch (error: IllegalArgumentException) {
            Log.e(TAG, "file outside the configured FileProvider paths: $path", error)
            result.error("outside_paths", "文件不在可共享的目录内", null)
            return
        }
        launch(uri, mimes, file.name, result)
    }

    private fun guessedMime(name: String): String {
        val mime = LocalDocuments.guessMime(name)
        return if (mime == "application/octet-stream") "*/*" else mime
    }

    /// Opens a directory in the system file manager: DocumentsUI handles
    /// `ACTION_VIEW` of a `vnd.android.document/directory` document on the
    /// external storage provider, so a downloaded folder on shared storage
    /// opens exactly there. Returns false when nothing opened — an
    /// app-private directory is invisible to every file manager, and
    /// DocumentsUI cannot read a FileProvider URI — so the caller shows the
    /// folder in the app's own "本地文件" panel instead.
    private fun viewDirectory(path: String): Boolean {
        if (!File(path).isDirectory) return false
        val exact = LocalDocuments.viewDirectoryIntent(path) ?: return false
        if (start(exact)) return true
        // The folder itself has no handler (gone, or a provider quirk):
        // its storage volume's root is still better than nothing.
        val root = LocalDocuments.viewVolumeRootIntent(path) ?: return false
        return start(root)
    }

    private fun viewDocument(call: MethodCall, result: MethodChannel.Result) {
        val uri = call.argument<String>("uri") ?: run {
            result.error("bad_args", "缺少文档", null)
            return
        }
        val name = call.argument<String>("name") ?: uri.substringAfterLast('/')
        val mimes = call.argument<List<String>>("mimes")
            ?: listOfNotNull(call.argument<String>("mime") ?: LocalDocuments.guessMime(name))
        launch(Uri.parse(uri), mimes, name, result)
    }

    /// Starts `ACTION_VIEW` for the first MIME pattern with a handler; the
    /// read grant travels as ClipData (the data URI alone is not enough for
    /// `content://` on API 16+).
    private fun launch(uri: Uri, mimes: List<String>, name: String, result: MethodChannel.Result) {
        for (mime in mimes.filter { it.isNotBlank() }.ifEmpty { listOf("*/*") }) {
            val intent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(uri, mime)
                clipData = ClipData.newRawUri(name, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            if (start(intent)) {
                result.success(true)
                return
            }
        }
        result.error("no_handler", "没有可打开此类型文件的应用", null)
    }

    /// Starts [intent] without throwing; false when nothing handles it.
    private fun start(intent: Intent): Boolean = try {
        startActivity(intent)
        true
    } catch (error: ActivityNotFoundException) {
        false
    }

    private fun listTree(call: MethodCall, result: MethodChannel.Result) {
        val tree = call.argument<String>("tree") ?: run {
            result.error("bad_args", "缺少目录授权", null)
            return
        }
        val parent = call.argument<String>("parent")
        try {
            val entries = LocalDocuments.list(
                this,
                Uri.parse(tree),
                parent?.let(Uri::parse),
            ).map { it.toMap() }
            result.success(entries)
        } catch (error: Exception) {
            result.error("list_failed", error.message ?: "无法读取所选目录", null)
        }
    }

    private fun releaseTree(call: MethodCall, result: MethodChannel.Result) {
        val tree = call.argument<String>("tree") ?: run {
            result.error("bad_args", "缺少目录授权", null)
            return
        }
        try {
            contentResolver.releasePersistableUriPermission(
                Uri.parse(tree),
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION,
            )
            result.success(true)
        } catch (error: SecurityException) {
            result.error("release_failed", error.message ?: "无法取消目录授权", null)
        }
    }

    private fun copyDocumentToCache(call: MethodCall, result: MethodChannel.Result) {
        val uri = call.argument<String>("uri") ?: run {
            result.error("bad_args", "缺少文档", null)
            return
        }
        try {
            val copied = LocalDocuments.copyToCache(this, Uri.parse(uri), "local-upload")
            result.success(mapOf("path" to copied.first.path, "name" to copied.second))
        } catch (error: Exception) {
            result.error("read_failed", error.message ?: "无法读取所选文档", null)
        }
    }

    /// Streams a local file into a new document of an authorized directory
    /// (download-to-local-files, export). The provider may rename on clash;
    /// the assigned display name is returned.
    private fun writeTreeDocument(call: MethodCall, result: MethodChannel.Result) {
        val tree = call.argument<String>("tree") ?: run {
            result.error("bad_args", "缺少目录授权", null)
            return
        }
        val source = call.argument<String>("path")?.let(::File) ?: run {
            result.error("bad_args", "缺少来源文件", null)
            return
        }
        if (!source.isFile) {
            result.error("missing", "来源文件已不可用", null)
            return
        }
        val name = call.argument<String>("name") ?: source.name
        try {
            val assigned = LocalDocuments.writeDocument(
                this,
                Uri.parse(tree),
                call.argument<String>("parent")?.let(Uri::parse),
                name,
                call.argument<String>("mime") ?: LocalDocuments.guessMime(name),
                source,
            )
            result.success(assigned)
        } catch (error: Exception) {
            result.error("write_failed", error.message ?: "写入所选目录失败", null)
        }
    }

    /// Shared plumbing for create/rename/delete: [mutate] returns the new
    /// document URI, or null when the provider refused.
    private fun treeMutation(
        call: MethodCall,
        result: MethodChannel.Result,
        mutate: (Uri, Uri?, MethodCall) -> String?,
    ) {
        val tree = call.argument<String>("tree")?.let(Uri::parse) ?: run {
            result.error("bad_args", "缺少目录授权", null)
            return
        }
        val parent = call.argument<String>("parent")?.let(Uri::parse)
        try {
            val outcome = mutate(tree, parent, call)
                ?: run {
                    result.error("refused", "目标目录不允许此操作", null)
                    return
                }
            result.success(outcome)
        } catch (error: Exception) {
            result.error("mutation_failed", error.message ?: "目录操作失败", null)
        }
    }

    override fun onDestroy() {
        // The Dart side of a pending picker is gone; nothing is answered.
        pendingCreate = null
        pendingTree = null
        // A system verification still open would otherwise outlive its caller.
        pendingPrompt?.cancel()
        pendingPrompt = null
        super.onDestroy()
    }

    companion object {
        private const val TAG = "HSPTerm"
        // Private request codes; every other result goes to the plugins.
        private const val REQUEST_CREATE_DOCUMENT = 0x4853
        private const val REQUEST_OPEN_DOCUMENT_TREE = 0x4854
    }
}

private fun LocalDocuments.TreeRoot.toMap(): Map<String, Any?> = mapOf(
    "uri" to uri,
    "name" to name,
    "path" to path,
)

private fun LocalDocuments.Volume.toMap(): Map<String, Any?> = mapOf(
    "path" to path,
    "name" to name,
    "state" to state,
    "removable" to removable,
)

private fun LocalDocuments.Entry.toMap(): Map<String, Any?> = mapOf(
    "uri" to uri,
    "name" to name,
    "directory" to directory,
    "size" to size,
    "modified" to modified,
    "mime" to mime,
    "path" to path,
)
