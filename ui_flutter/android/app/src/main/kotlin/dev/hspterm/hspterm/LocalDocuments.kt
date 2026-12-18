package dev.hspterm.hspterm

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.storage.StorageManager
import android.os.storage.StorageVolume
import android.provider.DocumentsContract
import android.system.ErrnoException
import android.system.Os
import android.webkit.MimeTypeMap
import java.io.File
import java.io.IOException

/**
 * Storage volume helpers for the "本地文件" panel and for opening downloaded
 * files: persisted directory trees (`ACTION_OPEN_DOCUMENT_TREE`), listing,
 * creating/renaming/deleting documents, the removable volumes mounted now
 * (USB / OTG drives, SD cards), and the mapping between the shared-storage
 * filesystem paths a download lands at and the document IDs the system file
 * manager (DocumentsUI) opens. On Android 11+ with "所有文件访问权限" the
 * Dart side reads the shared storage root and the removable volumes by path
 * instead ([sharedStorageRoot], [volumes]); the document-ID mapping still
 * serves the system file manager and the SAF fallback.
 *
 * [UNVERIFIED device]: verified on an x86_64 emulator (API 35) only.
 */
object LocalDocuments {
    const val EXTERNAL_AUTHORITY = "com.android.externalstorage.documents"
    const val DIRECTORY_MIME = "vnd.android.document/directory"
    const val ROOT_MIME = "vnd.android.document/root"

    /** The primary shared-storage volume (`/storage/emulated/0`): what
     * "所有文件访问权限" unlocks for direct file access and what the
     * external storage provider names `primary:`. */
    @Suppress("DEPRECATION")
    fun sharedStorageRoot(): String = Environment.getExternalStorageDirectory().path

    /** A persisted tree grant. [path] is the filesystem path when the tree is
     * on a storage volume the provider exposes by path (null otherwise). */
    data class TreeRoot(val uri: String, val name: String, val path: String?)

    data class Entry(
        /** Tree-scoped document URI: usable for view/rename/delete while the grant lasts. */
        val uri: String,
        val name: String,
        val directory: Boolean,
        /** Bytes; null for directories or when the provider reports none. */
        val size: Long?,
        /** Epoch milliseconds, or null. */
        val modified: Long?,
        val mime: String?,
        /** Filesystem path when the document maps to one (see [pathForDocumentId]). */
        val path: String?,
    )

    /** Every persisted tree grant, with its display name and path. */
    fun roots(context: Context): List<TreeRoot> =
        context.contentResolver.persistedUriPermissions
            .filter { it.isReadPermission && it.uri.pathSegments?.firstOrNull() == "tree" }
            .map { TreeRoot(it.uri.toString(), treeName(context, it.uri), treePath(it.uri)) }

    /** A removable storage volume mounted now: a USB / OTG drive or a
     * portable SD card. [path] is its mount point (`/storage/XXXX-XXXX`),
     * [name] the description the system shows for it. */
    data class Volume(val path: String, val name: String, val state: String, val removable: Boolean)

    /** The removable volumes mounted now — what "所有文件访问权限" lets the
     * Dart side read by path besides the emulated storage. Best effort on
     * every API level the app reaches, and no permission is needed to find
     * them:
     *
     *  - the system's own [StorageVolume]s that are not the primary one:
     *    their description is the name, their state tells whether they are
     *    mounted, and the path is the volume directory (API 30+) or
     *    `/storage/<uuid>` (API 26+, where the uuid became public);
     *  - the mount points under /storage the system did not name — before
     *    API 26, where the uuid stays private, or a volume without one —
     *    read from /proc/mounts (the directory listing of /storage as the
     *    fallback), named by their id.
     *
     * Only mounted volumes are returned: an unplugged drive is gone from
     * the list at once, which is how the panel notices it left.
     */
    fun volumes(context: Context): List<Volume> {
        val manager = context.getSystemService(Context.STORAGE_SERVICE) as? StorageManager
        val primary = sharedStorageRoot()
        val result = LinkedHashMap<String, Volume>()
        for (volume in manager?.storageVolumes.orEmpty()) {
            val path = volumePath(volume) ?: continue
            if (path == primary || path.startsWith("$primary/") || path == "/storage/emulated") continue
            if (volume.state != Environment.MEDIA_MOUNTED) continue
            val name = volume.getDescription(context).trim().ifEmpty { volumeName(path) }
            result[path] = Volume(path, name, volume.state, volume.isRemovable())
        }
        for (path in mountPoints()) {
            if (path == primary || path.startsWith("$primary/") || result.containsKey(path)) continue
            if (path == "/storage/emulated" || path == "/storage/self") continue
            result[path] = Volume(path, volumeName(path), Environment.MEDIA_MOUNTED, true)
        }
        return result.values.toList()
    }

    /** `可移动存储 XXXX-XXXX`: a volume only its mount point names. */
    private fun volumeName(path: String): String = "可移动存储 ${path.substringAfterLast('/')}"

    /** The mount point of a system volume: the directory itself where the
     * API gives it (30+), else `/storage/<uuid>` (26+); null before that. */
    private fun volumePath(volume: StorageVolume): String? =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            volume.directory?.absolutePath
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            volume.uuid?.let { "/storage/$it" }
        } else {
            null
        }

    /** Mount points under /storage (other than the emulated storage's own),
     * from /proc/mounts; the directories of /storage that are mount points
     * stand in when that file cannot be read. */
    private fun mountPoints(): List<String> {
        val mounted = try {
            File("/proc/mounts").useLines { lines ->
                lines.mapNotNull { it.split(' ').getOrNull(1) }
                    .filter { it.startsWith("/storage/") && it != "/storage/emulated" && it != "/storage/self" }
                    .toList()
            }
        } catch (error: IOException) {
            emptyList()
        } catch (error: SecurityException) {
            emptyList()
        }
        if (mounted.isNotEmpty()) return mounted
        return File("/storage").listFiles()
            ?.filter { it.isDirectory && isMountPoint(it.absolutePath) }
            ?.map { it.absolutePath }
            .orEmpty()
            .filter { it != "/storage/emulated" && it != "/storage/self" }
    }

    /** Whether [path] is a mount point of its own (a different filesystem
     * than its parent): an unmounted volume's directory is not. */
    private fun isMountPoint(path: String): Boolean = try {
        Os.stat(path).st_dev != Os.stat(path.substringBeforeLast('/')).st_dev
    } catch (error: ErrnoException) {
        false
    }

    /** `手机内部存储/Download/HSPTerm` for `primary:Download/HSPTerm`; a
     * removable volume is named as the system names it where it is mounted. */
    fun treeName(context: Context, tree: Uri): String {
        val id = try {
            DocumentsContract.getTreeDocumentId(tree)
        } catch (error: IllegalArgumentException) {
            return "已授权目录"
        }
        val volume = id.substringBefore(':', "")
        val relative = id.substringAfter(':', "")
        val volumeName = if (volume == "primary") {
            "手机内部存储"
        } else {
            // The external storage provider names a removable volume by its
            // uuid; mounted, the system knows its description.
            val mounted = volumes(context).firstOrNull { it.path == "/storage/$volume" }
            mounted?.name ?: volume.ifEmpty { "存储" }
        }
        return if (relative.isEmpty()) volumeName else "$volumeName/$relative"
    }

    fun treePath(tree: Uri): String? = try {
        pathForDocumentId(DocumentsContract.getTreeDocumentId(tree))
    } catch (error: IllegalArgumentException) {
        null
    }

    /**
     * `primary:Download/a` → `/storage/emulated/0/Download/a`;
     * `1234-5678:Music` → `/storage/1234-5678/Music`; null for other
     * providers or unparseable IDs.
     */
    fun pathForDocumentId(documentId: String): String? {
        val volume = documentId.substringBefore(':', "")
        val relative = documentId.substringAfter(':', "")
        if (volume.isEmpty()) return null
        val root = if (volume == "primary") sharedStorageRoot() else "/storage/$volume"
        return if (relative.isEmpty()) root else "$root/$relative"
    }

    /**
     * The inverse mapping: a path on a storage volume to the external storage
     * provider's document ID. App-private paths (under /data or the app's
     * external-files directory, which DocumentsUI cannot browse) give null.
     */
    fun documentIdForPath(path: String): String? {
        val external = sharedStorageRoot()
        val absolute = File(path).absolutePath
        return when {
            absolute == external -> "primary:"
            absolute.startsWith("$external/") ->
                "primary:" + absolute.removePrefix(external).trimStart('/')
            // /sdcard is the conventional alias of the primary volume.
            absolute == "/sdcard" -> "primary:"
            absolute.startsWith("/sdcard/") ->
                "primary:" + absolute.removePrefix("/sdcard/").trimStart('/')
            absolute.startsWith("/storage/") -> {
                val rest = absolute.removePrefix("/storage/")
                val volume = rest.substringBefore('/', "")
                val relative = rest.substringAfter('/', "")
                if (volume.isEmpty() || volume == "emulated" || volume == "self" || volume == "encsdcard") {
                    null
                } else {
                    "$volume:$relative"
                }
            }
            else -> null
        }
    }

    /** Whether a path is on a storage volume the system file manager can show. */
    fun isSharedStoragePath(path: String): Boolean = documentIdForPath(path) != null

    /** Opens a shared-storage directory in the system file manager, at that
     * folder when the volume provider is the external storage one. Null when
     * the path is not on a volume DocumentsUI can show. */
    fun viewDirectoryIntent(path: String): Intent? {
        val id = documentIdForPath(path) ?: return null
        val uri = DocumentsContract.buildDocumentUri(EXTERNAL_AUTHORITY, id)
        return Intent(Intent.ACTION_VIEW).setDataAndType(uri, DIRECTORY_MIME)
    }

    /** The same volume's root folder, for when the exact folder cannot be
     * shown (the document no longer exists, or a provider quirk). */
    fun viewVolumeRootIntent(path: String): Intent? {
        val id = documentIdForPath(path) ?: return null
        val volume = id.substringBefore(':', "")
        val uri = DocumentsContract.buildRootUri(EXTERNAL_AUTHORITY, volume)
        return Intent(Intent.ACTION_VIEW).setDataAndType(uri, ROOT_MIME)
    }

    /** Lists the children of a directory inside [tree]: the tree's own root
     * when [parentDocumentUri] is null, else that document. */
    fun list(context: Context, tree: Uri, parentDocumentUri: Uri?): List<Entry> {
        val resolver = context.contentResolver
        val parentId = if (parentDocumentUri == null) {
            DocumentsContract.getTreeDocumentId(tree)
        } else {
            DocumentsContract.getDocumentId(parentDocumentUri)
        }
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(tree, parentId)
        val projection = arrayOf(
            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
            DocumentsContract.Document.COLUMN_MIME_TYPE,
            DocumentsContract.Document.COLUMN_SIZE,
            DocumentsContract.Document.COLUMN_LAST_MODIFIED,
        )
        val result = mutableListOf<Entry>()
        resolver.query(children, projection, null, null, null)?.use { cursor ->
            val idColumn = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DOCUMENT_ID)
            val nameColumn = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_DISPLAY_NAME)
            val mimeColumn = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_MIME_TYPE)
            val sizeColumn = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_SIZE)
            val modifiedColumn = cursor.getColumnIndexOrThrow(DocumentsContract.Document.COLUMN_LAST_MODIFIED)
            while (cursor.moveToNext()) {
                if (cursor.isNull(idColumn)) continue
                val id = cursor.getString(idColumn)
                val mime = if (cursor.isNull(mimeColumn)) null else cursor.getString(mimeColumn)
                val directory = mime == DocumentsContract.Document.MIME_TYPE_DIR
                result.add(
                    Entry(
                        uri = DocumentsContract.buildDocumentUriUsingTree(tree, id).toString(),
                        name = if (cursor.isNull(nameColumn)) id else cursor.getString(nameColumn),
                        directory = directory,
                        size = if (directory || cursor.isNull(sizeColumn)) null else cursor.getLong(sizeColumn),
                        modified = if (cursor.isNull(modifiedColumn)) null else cursor.getLong(modifiedColumn),
                        mime = mime,
                        path = pathForDocumentId(id),
                    ),
                )
            }
        }
        return result.sortedWith(compareByDescending<Entry> { it.directory }.thenBy { it.name.lowercase() })
    }

    /** The tree-scoped URI of a directory document inside [tree]: the root
     * for null, else the document itself. */
    fun directoryUri(tree: Uri, parentDocumentUri: Uri?): Uri =
        if (parentDocumentUri == null) {
            DocumentsContract.buildDocumentUriUsingTree(tree, DocumentsContract.getTreeDocumentId(tree))
        } else {
            parentDocumentUri
        }

    fun createDirectory(context: Context, tree: Uri, parentDocumentUri: Uri?, name: String): Uri? =
        DocumentsContract.createDocument(
            context.contentResolver,
            directoryUri(tree, parentDocumentUri),
            DocumentsContract.Document.MIME_TYPE_DIR,
            name,
        )

    fun createDocument(context: Context, tree: Uri, parentDocumentUri: Uri?, name: String, mime: String): Uri? =
        DocumentsContract.createDocument(context.contentResolver, directoryUri(tree, parentDocumentUri), mime, name)

    fun rename(context: Context, documentUri: Uri, displayName: String): Uri? =
        DocumentsContract.renameDocument(context.contentResolver, documentUri, displayName)

    fun delete(context: Context, documentUri: Uri): Boolean =
        try {
            DocumentsContract.deleteDocument(context.contentResolver, documentUri)
        } catch (error: Exception) {
            false
        }

    /** Copies a document into a private cache file (the Rust core uploads
     * filesystem paths, not content URIs). Returns the cache file and the
     * document's display name. */
    @Throws(IOException::class)
    fun copyToCache(context: Context, documentUri: Uri, subdirectory: String): Pair<File, String> {
        val directory = File(context.cacheDir, subdirectory).apply { mkdirs() }
        val name = queryDisplayName(context, documentUri) ?: "document"
        val target = File(directory, "${System.nanoTime()}-${safeName(name)}")
        val input = context.contentResolver.openInputStream(documentUri)
            ?: throw IOException("无法读取所选文档")
        input.use { source -> target.outputStream().use { source.copyTo(it, 256 * 1024) } }
        return target to name
    }

    /** Streams [source] into a new document inside the directory. Returns the
     * display name the provider assigned (it may de-duplicate). */
    @Throws(IOException::class)
    fun writeDocument(context: Context, tree: Uri, parentDocumentUri: Uri?, name: String, mime: String, source: File): String {
        val created = createDocument(context, tree, parentDocumentUri, name, mime)
            ?: throw IOException("目标目录无法创建文件")
        val out = context.contentResolver.openOutputStream(created, "w")
            ?: throw IOException("无法写入所选目录")
        out.use { sink -> source.inputStream().use { it.copyTo(sink, 256 * 1024) } }
        return queryDisplayName(context, created) ?: name
    }

    fun queryDisplayName(context: Context, documentUri: Uri): String? =
        context.contentResolver.query(
            documentUri,
            arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
            null,
            null,
            null,
        )?.use { cursor -> if (cursor.moveToFirst()) cursor.getString(0) else null }

    fun guessMime(name: String): String {
        val dot = name.lastIndexOf('.')
        if (dot < 0 || dot == name.length - 1) return "application/octet-stream"
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(
            name.substring(dot + 1).lowercase(),
        ) ?: "application/octet-stream"
    }

    /** Path separators and NUL never reach a provider; the display name keeps its Unicode. */
    fun safeName(name: String): String =
        name.replace('/', '_').replace('\\', '_').replace("\u0000", "_").ifEmpty { "file" }
}
