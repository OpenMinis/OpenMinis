package com.openminis.app.data.storage

import android.content.Context
import com.openminis.app.data.model.MediaRef
import com.openminis.app.logging.AppLogger
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID

class MediaStore(context: Context) {

    val mediaBaseDir: File = File(context.filesDir, "media")

    private companion object {
        const val TAG = "MediaStore"

        /** [FIX-261121-02] Largest file [loadMedia] reads whole (the image limit of AttachmentLimits). */
        const val MAX_LOAD_BYTES = 100L * 1024L * 1024L
    }

    /**
     * Save [data] and return its ref. Throws IOException when the file could
     * not be written (see [writeAtomically]); it never returns a ref without
     * a file.
     */
    fun saveMedia(
        data: ByteArray,
        mimeType: String,
        sessionId: String,
        originalFileName: String? = null,
    ): MediaRef {
        val id = UUID.randomUUID().toString()
        val dateDir = SimpleDateFormat("yyyy/MM/dd", Locale.US).format(Date())
        val originalExt = originalFileName
            ?.substringAfterLast('.', "")
            ?.takeIf { it.length in 1..10 && it.all { c -> c.isLetterOrDigit() } }
            ?.lowercase()
        val ext = originalExt ?: extensionFor(mimeType)
        val relativePath = "$dateDir/$sessionId/$id.$ext"
        val file = File(mediaBaseDir, relativePath)
        writeAtomically(file, relativePath, data.size.toLong()) { tmp -> tmp.writeBytes(data) }
        return MediaRef(
            id = id,
            relativePath = relativePath,
            mimeType = mimeType,
            originalFileName = originalFileName,
        )
    }

    /**
     * Streaming variant: copy from [source] InputStream into the same
     * dated path layout as [saveMedia], without loading the whole file
     * into memory. Used by non-image attachments (APKs, archives, large
     * binaries) where a `readBytes()` would OOM for anything over ~100MB
     * on low-RAM devices.
     *
     * Returns null on I/O failure; the caller treats this as "skip this
     * attachment" without aborting the send.
     */
    fun saveMediaStreamed(
        source: InputStream,
        mimeType: String,
        sessionId: String,
        originalFileName: String? = null,
    ): MediaRef? {
        val id = UUID.randomUUID().toString()
        val dateDir = SimpleDateFormat("yyyy/MM/dd", Locale.US).format(Date())
        val originalExt = originalFileName
            ?.substringAfterLast('.', "")
            ?.takeIf { it.length in 1..10 && it.all { c -> c.isLetterOrDigit() } }
            ?.lowercase()
        val ext = originalExt ?: extensionFor(mimeType)
        val relativePath = "$dateDir/$sessionId/$id.$ext"
        val file = File(mediaBaseDir, relativePath)
        return try {
            writeAtomically(file, relativePath, null) { tmp ->
                tmp.outputStream().use { out -> source.copyTo(out) }
            }
            MediaRef(
                id = id,
                relativePath = relativePath,
                mimeType = mimeType,
                originalFileName = originalFileName,
            )
        } catch (t: Throwable) {
            null
        }
    }

    /**
     * [PAR-261112-01] Write [file] through a temporary sibling and rename it
     * into place, so a write that fails half way (disk full) never leaves a
     * truncated file under the final name, and nothing is left behind at all
     * (iOS 119711a1f, OpenMinis/OpenMinis#253).
     *
     * A failure is logged where the app's log file keeps it, with what a
     * report needs: the relative path, the byte count when known, the error
     * and the free space on the volume. It is then thrown as an IOException
     * carrying the same line - no caller may build a MediaRef for a file that
     * was not written.
     */
    private fun writeAtomically(file: File, relativePath: String, bytes: Long?, write: (File) -> Unit) {
        val dir = file.parentFile
        val tmp = File(dir, file.name + ".tmp")
        try {
            if (dir == null || (!dir.isDirectory && !dir.mkdirs() && !dir.isDirectory)) {
                throw IOException("cannot create directory")
            }
            write(tmp)
            if (!tmp.renameTo(file)) throw IOException("cannot rename the temporary file into place")
        } catch (t: Throwable) {
            runCatching { tmp.delete() }
            val free = runCatching { (dir?.takeIf { it.isDirectory } ?: mediaBaseDir.parentFile)?.usableSpace }
                .getOrNull()?.toString() ?: "unknown"
            val line = "[MediaSave] failed path=$relativePath bytes=${bytes ?: "unknown"} " +
                "error=${t.javaClass.simpleName} freeBytes=$free ${t.message.orEmpty()}"
            AppLogger.error(TAG, line)
            throw IOException(line, t)
        }
    }

    /**
     * The whole stored file in memory, or null when there is none.
     *
     * [FIX-261121-02] (OpenMinis/OpenMinis#593) Nothing calls this today. It
     * read any file whole, and [saveMediaStreamed] stores files of hundreds
     * of megabytes, so the first caller to pass one of those would have run
     * out of memory. A file over [MAX_LOAD_BYTES] is now not read: it gives
     * null, like a missing file, with a log line that says why. Read such a
     * file as a stream from its path instead.
     */
    fun loadMedia(ref: MediaRef): ByteArray? {
        val file = File(mediaBaseDir, ref.relativePath)
        if (!file.exists()) return null
        val bytes = file.length()
        if (bytes > MAX_LOAD_BYTES) {
            AppLogger.warning(TAG, "[MediaLoad] not read whole: path=${ref.relativePath} bytes=$bytes limit=$MAX_LOAD_BYTES")
            return null
        }
        return try {
            file.readBytes()
        } catch (e: OutOfMemoryError) {
            AppLogger.warning(TAG, "[MediaLoad] out of memory: path=${ref.relativePath} bytes=$bytes")
            null
        }
    }

    fun deleteSessionMedia(sessionId: String) {
        mediaBaseDir.walkTopDown().forEach { dir ->
            if (dir.isDirectory && dir.name == sessionId) {
                dir.deleteRecursively()
            }
        }
    }

    private fun extensionFor(mimeType: String): String {
        return when {
            mimeType.contains("jpeg") || mimeType.contains("jpg") -> "jpg"
            mimeType.contains("png") -> "png"
            mimeType.contains("gif") -> "gif"
            mimeType.contains("webp") -> "webp"
            mimeType.contains("pdf") -> "pdf"
            else -> "bin"
        }
    }
}
