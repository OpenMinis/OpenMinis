package com.openminis.app.ui.chat

import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import java.io.IOException
import java.io.InputStream

/**
 * [FIX-261121-01] (OpenMinis/OpenMinis#593) How large an attachment may be,
 * in one place. Every read or copy of a user attachment is checked against
 * these BEFORE its first byte is read when the size is known, and while it
 * streams when it is not (a cloud document often reports no size).
 *
 * Why these numbers:
 *  - [MAX_IMAGE_BYTES] 100 MB. An image is read whole into memory (it is
 *    decoded and downscaled for the model), and the heap is about 512 MB with
 *    largeHeap. A 450 MB .jpg killed the process with OutOfMemoryError on a
 *    Pixel 4a; 100 MB leaves room for the read and the decode.
 *  - [MAX_DOCUMENT_BYTES] 512 MB. Any other file is stream-copied into the
 *    session's uploads directory. The number dates from when it was copied
 *    a second time into the media store ([FIX-261121-07] removed that copy);
 *    it is kept as it was.
 *  - [MAX_IMAGE_BYTES_HELD_PER_SEND] 200 MB. An image the decoder cannot read
 *    is kept as its raw bytes until the message's byte budget runs; several
 *    such files, each under the single-file limit, must not add up to the
 *    heap.
 *
 * iOS (AIChatViewModel+Attachments.swift, processAttachments) has no size
 * limit today: a file is copied with FileManager.copyItem without being
 * loaded, an image is loaded whole with Data(contentsOf:). These limits are
 * Android's own; iOS was left as it is.
 */
internal object AttachmentLimits {
    const val MB = 1024L * 1024L
    const val MAX_IMAGE_BYTES = 100L * MB
    const val MAX_DOCUMENT_BYTES = 512L * MB
    const val MAX_IMAGE_BYTES_HELD_PER_SEND = 200L * MB

    fun limitFor(isImage: Boolean): Long = if (isImage) MAX_IMAGE_BYTES else MAX_DOCUMENT_BYTES

    /** True when a size reported up front already rules the file out. Unknown (null, <= 0) never does. */
    fun declaredTooLarge(declaredBytes: Long?, isImage: Boolean): Boolean =
        declaredBytes != null && declaredBytes > limitFor(isImage)

    /**
     * [FIX-261126-07] A message with no text whose every attachment is ruled
     * out by its declared size: after the left-out notice there is nothing to
     * send. Each pair is (declared bytes, is image). An empty list is not
     * "all too large".
     */
    fun allDeclaredTooLarge(declared: List<Pair<Long?, Boolean>>): Boolean =
        declared.isNotEmpty() && declared.all { (bytes, isImage) -> declaredTooLarge(bytes, isImage) }

    /**
     * Sent to the model in place of a stored image that is not read back
     * because of its size, so the turn does not silently lose a picture.
     */
    fun oversizeImagePlaceholder(linuxPath: String?, bytes: Long): String {
        val where = if (linuxPath != null) " The file is at $linuxPath." else ""
        return "[Attached image omitted: it is ${bytes / MB} MB, over the ${MAX_IMAGE_BYTES / MB} MB limit for images.$where]"
    }

    /**
     * [PERF-261121-08] What the model reads, on a history rebuild, in place
     * of a stored image that cannot be decoded and is too large to pass on
     * as it is.
     */
    fun unreadableImagePlaceholder(linuxPath: String?): String {
        val where = if (linuxPath != null) " The file is at $linuxPath." else ""
        return "[Attached image omitted: it could not be decoded as an image.$where]"
    }

    /**
     * [PERF-261121-08] The line left in `<user-attached-files>` for an image
     * that was attached as a plain file. It goes inside an XML comment, so
     * it must not contain `--`.
     */
    fun undecodableImageNote(linuxPath: String): String =
        "$linuxPath was attached as an image but could not be decoded, so no picture was sent with this message. " +
            "It is available as a file at that path."
}

/** A stream went past its limit; nothing more is read from it. */
internal class AttachmentTooLargeException(val limitBytes: Long) :
    IOException("attachment larger than $limitBytes bytes")

/**
 * [FIX-261121-01] Reads through [source] but stops with
 * [AttachmentTooLargeException] once more than [limitBytes] have come out of
 * it - the backstop for a file whose size was not known up front - and calls
 * [check] before every read, so a long copy can be stopped (a cancelled
 * coroutine, the user's Stop). Whatever [check] throws goes to the reader.
 */
internal class GuardedInputStream(
    private val source: InputStream,
    private val limitBytes: Long,
    private val check: () -> Unit = {},
) : InputStream() {
    var bytesRead: Long = 0
        private set

    private fun count(n: Int): Int {
        if (n > 0) {
            bytesRead += n
            if (bytesRead > limitBytes) throw AttachmentTooLargeException(limitBytes)
        }
        return n
    }

    override fun read(): Int {
        check()
        val b = source.read()
        if (b >= 0) count(1)
        return b
    }

    override fun read(b: ByteArray, off: Int, len: Int): Int {
        check()
        return count(source.read(b, off, len))
    }

    override fun available(): Int = source.available()

    override fun close() = source.close()
}

/**
 * [FIX-261121-01] Which way a picked item goes when the system gave no usable
 * MIME type for it. The photo picker's items used to default to "image/jpeg",
 * which sent anything unclassified (a video included) down the path that
 * reads the whole file into memory. Now: a type the system did report is
 * trusted; otherwise the file's extension, then its first bytes, decide, and
 * only a recognised picture is treated as an image - a real picture is still
 * shown to the model, everything else is stream-copied as a file.
 */
internal object AttachmentKindSniffer {
    class Result(val mimeType: String, val isImage: Boolean)

    private val imageExtensions = mapOf(
        "jpg" to "image/jpeg", "jpeg" to "image/jpeg", "png" to "image/png", "gif" to "image/gif",
        "webp" to "image/webp", "heic" to "image/heic", "heif" to "image/heif", "avif" to "image/avif",
        "bmp" to "image/bmp", "tif" to "image/tiff", "tiff" to "image/tiff",
    )
    private val videoExtensions = mapOf(
        "mp4" to "video/mp4", "m4v" to "video/mp4", "mov" to "video/quicktime", "mkv" to "video/x-matroska",
        "webm" to "video/webm", "3gp" to "video/3gpp", "avi" to "video/x-msvideo",
    )

    /** How many leading bytes [classify] looks at. */
    const val HEAD_BYTES = 16

    /**
     * [reportedMime]: what the content resolver said (null when it said
     * nothing). [fileName]: the display name, for its extension. [head]: the
     * first [HEAD_BYTES] of the file, read only when the other two decide
     * nothing.
     */
    fun classify(reportedMime: String?, fileName: String?, head: () -> ByteArray?): Result {
        val mime = reportedMime?.lowercase()
        if (mime != null && mime.startsWith("image/")) return Result(mime, isImage = true)
        if (mime != null && mime != "application/octet-stream" && mime != "*/*") return Result(mime, isImage = false)
        val ext = fileName?.substringAfterLast('.', "")?.lowercase().orEmpty()
        imageExtensions[ext]?.let { return Result(it, isImage = true) }
        videoExtensions[ext]?.let { return Result(it, isImage = false) }
        val format = head()?.let { com.openminis.app.provider.ImageBudget.sniffFormat(it) }
        val sniffed = when (format) {
            null, com.openminis.app.provider.ImageBudget.ImageFormat.UNKNOWN -> null
            com.openminis.app.provider.ImageBudget.ImageFormat.HEIF -> "image/heic"
            com.openminis.app.provider.ImageBudget.ImageFormat.AVIF -> "image/avif"
            com.openminis.app.provider.ImageBudget.ImageFormat.BMP -> "image/bmp"
            com.openminis.app.provider.ImageBudget.ImageFormat.TIFF -> "image/tiff"
            else -> format.mimeType
        }
        if (sniffed != null) return Result(sniffed, isImage = true)
        return Result(mime ?: "application/octet-stream", isImage = false)
    }
}

/**
 * [FIX-261121-01] The size a source reports for [uri] without reading it:
 * a file's length, a provider's OpenableColumns.SIZE, else the length of its
 * file descriptor. Null when none of them gives one (the copy is then stopped
 * at the limit as it streams).
 */
internal object AttachmentSize {
    fun of(context: Context, uri: Uri): Long? {
        if (uri.scheme == "file") {
            return uri.path?.let { java.io.File(it).length() }?.takeIf { it > 0 }
        }
        val queried = runCatching {
            context.contentResolver.query(uri, arrayOf(OpenableColumns.SIZE), null, null, null)?.use { c ->
                val i = c.getColumnIndex(OpenableColumns.SIZE)
                if (i >= 0 && c.moveToFirst() && !c.isNull(i)) c.getLong(i) else null
            }
        }.getOrNull()?.takeIf { it > 0 }
        if (queried != null) return queried
        return runCatching {
            context.contentResolver.openAssetFileDescriptor(uri, "r")?.use { it.length }
        }.getOrNull()?.takeIf { it > 0 }
    }
}
