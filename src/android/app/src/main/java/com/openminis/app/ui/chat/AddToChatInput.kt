package com.openminis.app.ui.chat

import android.content.Context
import android.net.Uri
import android.widget.Toast
import com.openminis.app.R
import com.openminis.app.logging.AppLogger
import java.io.File

/**
 * [FEAT-261112-07] "Add to Chat Input" in a preview's menu: the previewed
 * file goes back into its chat's composer as an attachment, so the user can
 * ask about it again.
 *
 * - Offered only when the preview shows a local file (a sandbox file, a chat
 *   attachment, a download, a cached HTML page). A plain http(s) page has no
 *   file and no item.
 * - The attachment is a reference to that file (a `file://` uri), added
 *   through the composer's own [addAttachment]; the send path then treats it
 *   like a picked file (image fitting, uploads copy, size rules).
 * - The target is the chat the preview belongs to: [sessionId] when the
 *   preview knows it (a file preview, a managed player), otherwise the chat on
 *   screen - every other preview is drawn over its own chat, a floating item
 *   included (its icon only shows in its chat).
 *
 * Android's composer has no attachment cap and accepts attachments while a
 * reply is running (they queue with the message), so neither is refused here.
 */
object AddToChatInput {
    private const val TAG = "AddToChatInput"

    enum class Outcome { ADDED, ALREADY_THERE, FILE_MISSING, NO_CHAT }

    /**
     * The local file behind a preview's source (a File, a `file://` uri or
     * url, an absolute path), or null when it has none (http, content://,
     * a folder). A file that no longer exists is still returned: the item
     * stays, and tapping it says why nothing was added.
     */
    fun localFile(source: Any?): File? {
        val file = when (source) {
            is File -> source
            is Uri -> if (source.scheme == "file") source.path?.let(::File) else null
            is String -> when {
                source.startsWith("file://") -> runCatching { Uri.parse(source).path }.getOrNull()?.let(::File)
                source.startsWith("/") -> File(source)
                else -> null
            }
            else -> null
        } ?: return null
        if (file.path.isBlank() || file.isDirectory) return null
        return file
    }

    /** The chat a preview adds to: its own when it knows it, else the chat on screen. */
    fun targetSessionId(sessionId: String?): String? = sessionId ?: ChatViewModelStore.activeSessionId

    private fun target(sessionId: String?): ChatViewModel? =
        targetSessionId(sessionId)?.let { runCatching { ChatViewModelStore.existing(it) }.getOrNull() }

    /** Whether a preview of [source] shows the item. */
    fun available(source: Any?, sessionId: String? = null): Boolean =
        localFile(source) != null && target(sessionId) != null

    /**
     * A preview's menu action: null when the item is not shown; otherwise it
     * adds the file and, when that worked, runs [close] (the preview's own way
     * out, so a floating item goes back to its icon and stays).
     */
    fun action(
        context: Context,
        source: Any?,
        sessionId: String? = null,
        /** The file's name as the preview shows it, see [attachmentFor]. */
        displayName: String? = null,
        close: () -> Unit,
    ): (() -> Unit)? {
        if (!available(source, sessionId)) return null
        return { if (add(context, source, sessionId, displayName)) close() }
    }

    /**
     * The composer attachment for [file]: kinds as the file picker assigns
     * them. [displayName] is the name the preview showed: a sent attachment is
     * stored under an id, and the user (and the model, which gets the file
     * under this name) should see the name it was sent with. It is used only
     * when it is a file name of the same type; an image's alt text is not.
     */
    fun attachmentFor(file: File, displayName: String? = null): InputAttachment {
        val shown = displayName?.trim()?.substringAfterLast('/')?.substringAfterLast('\\').orEmpty()
        val sameType = shown.contains('.') &&
            shown.substringAfterLast('.').equals(file.extension, ignoreCase = true) &&
            shown.substringBeforeLast('.').isNotBlank()
        val name = if (sameType) shown else file.name
        val mime = mimeOf(name)
        return InputAttachment(
            fileName = name,
            uri = Uri.fromFile(file),
            mimeType = mime,
            kind = if (mime.startsWith("image/")) InputAttachment.Kind.IMAGE else InputAttachment.Kind.DOCUMENT,
        )
    }

    /** What adding [file] to a composer holding [existing] does. */
    fun plan(existing: List<InputAttachment>, file: File): Outcome {
        if (!file.isFile) return Outcome.FILE_MISSING
        val path = canonical(file)
        val held = existing.any { a -> a.uri.scheme == "file" && a.uri.path?.let { canonical(File(it)) } == path }
        return if (held) Outcome.ALREADY_THERE else Outcome.ADDED
    }

    /**
     * Adds [source]'s file to its chat's composer and asks the composer for
     * focus. True when the preview should close (the file was added); on any
     * other outcome a toast says why and the preview stays.
     */
    fun add(context: Context, source: Any?, sessionId: String? = null, displayName: String? = null): Boolean {
        val file = localFile(source)
        val viewModel = target(sessionId)
        val outcome = when {
            file == null -> Outcome.FILE_MISSING
            viewModel == null -> Outcome.NO_CHAT
            else -> plan(viewModel.attachments.value, file)
        }
        AppLogger.info(TAG, "add ${file?.name} session=${targetSessionId(sessionId)?.take(8)} -> $outcome")
        val message = when (outcome) {
            Outcome.ADDED -> {
                viewModel!!.addAttachment(attachmentFor(file!!, displayName))
                viewModel.requestComposerFocus()
                // Back in its chat the chip is the confirmation; elsewhere (a
                // preview opened from the file browser) say it.
                if (ChatViewModelStore.activeSessionId == targetSessionId(sessionId)?.let(ChatViewModelStore::resolvePersistedId)) {
                    null
                } else {
                    R.string.add_to_chat_input_added
                }
            }
            Outcome.ALREADY_THERE -> R.string.add_to_chat_input_already
            Outcome.FILE_MISSING -> R.string.add_to_chat_input_missing
            Outcome.NO_CHAT -> R.string.add_to_chat_input_failed
        }
        if (message != null) Toast.makeText(context, context.getString(message), Toast.LENGTH_SHORT).show()
        return outcome == Outcome.ADDED
    }

    private fun canonical(file: File): String = runCatching { file.canonicalPath }.getOrDefault(file.absolutePath)

    private fun mimeOf(name: String): String {
        val ext = name.substringAfterLast('.', "").lowercase()
        if (ext.isEmpty()) return "application/octet-stream"
        return runCatching { android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) }.getOrNull()
            ?: KNOWN_TYPES[ext]
            ?: "application/octet-stream"
    }

    /** Types the platform table may not know (Markdown, HEIC on older releases, code). */
    private val KNOWN_TYPES = mapOf(
        "png" to "image/png", "jpg" to "image/jpeg", "jpeg" to "image/jpeg", "gif" to "image/gif",
        "webp" to "image/webp", "bmp" to "image/bmp", "heic" to "image/heic", "heif" to "image/heif",
        "mp4" to "video/mp4", "m4v" to "video/mp4", "mov" to "video/quicktime", "webm" to "video/webm", "mkv" to "video/x-matroska",
        "mp3" to "audio/mpeg", "m4a" to "audio/mp4", "wav" to "audio/wav", "ogg" to "audio/ogg", "flac" to "audio/flac", "aac" to "audio/aac",
        "pdf" to "application/pdf", "json" to "application/json", "csv" to "text/csv",
        "md" to "text/markdown", "markdown" to "text/markdown", "txt" to "text/plain", "log" to "text/plain",
        "html" to "text/html", "htm" to "text/html", "xml" to "text/xml",
    )
}
