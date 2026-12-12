package com.openminis.app.data.repository

import org.json.JSONArray

/**
 * [FIX-261121-10] (OpenMinis/OpenMinis#593) The file cards of a stored user
 * message, read from its `<user-attached-files>` text - as iOS does.
 *
 * A file attachment has ONE copy on disk, in the session's uploads folder,
 * and the message stores no part for it: the `<user-attached-files>` block
 * the model reads already names it,
 *
 * ```
 * <user-attached-files>
 *   <file path="/var/minis/attachments/uploads/notes.zip" url="minis://..." size="5000" modified="..." />
 * </user-attached-files>
 * ```
 *
 * and the chat rebuilds the card from that line when it is reopened. iOS has
 * always worked this way (RawMessage+Conversion: the tiles of a user message
 * come from `AttachmentFileTag.entries`), so a chat restored from the other
 * platform shows its file cards too.
 *
 * Messages stored before this are told apart by what they carry, never by
 * rewriting them:
 *  - a message with a `mediaRef` part for a file (a copy in the media store,
 *    T150; or the short-lived `store:"uploads"` form of FIX-261121-07) is an
 *    old record: its cards come from those parts, exactly as before, and its
 *    text is not consulted - the block lists the same files under their
 *    uploads names and would draw each a second time;
 *  - an image has a `mediaRef` part in every record and its line in the block
 *    is the same picture: lines whose path an image part names are left out.
 */
internal object AttachedFilesInventory {
    const val OPEN_TAG = "<user-attached-files>"
    const val CLOSE_TAG = "</user-attached-files>"
    const val UPLOADS_DIR = "/var/minis/attachments/uploads/"

    /** One `<file .../>` line. */
    class Entry(val linuxPath: String, val size: Long?) {
        /** The name on disk, which is also what the card shows (as on iOS). */
        val name: String get() = linuxPath.substringAfterLast('/')
    }

    private val FILE_LINE = Regex("""<file\s+path="([^"]*)"([^>]*)>""")
    private val SIZE_ATTR = Regex("""\bsize="(\d+)"""")

    /** Every `<file>` line inside the block(s) of [text], in order. */
    fun entries(text: String): List<Entry> {
        if (!text.contains(OPEN_TAG)) return emptyList()
        val out = ArrayList<Entry>()
        var from = 0
        while (true) {
            val start = text.indexOf(OPEN_TAG, from)
            if (start < 0) break
            val end = text.indexOf(CLOSE_TAG, start).let { if (it < 0) text.length else it }
            for (m in FILE_LINE.findAll(text.substring(start, end))) {
                val path = m.groupValues[1]
                if (path.isEmpty()) continue
                out.add(Entry(path, SIZE_ATTR.find(m.groupValues[2])?.groupValues?.get(1)?.toLongOrNull()))
            }
            from = end + 1
            if (from >= text.length) break
        }
        return out
    }

    /**
     * The name inside the uploads folder when [linuxPath] is a file directly
     * in it, else null. The text can come from a restored backup: a name that
     * is not one plain path component is never turned into a file to open.
     */
    fun uploadName(linuxPath: String): String? {
        if (!linuxPath.startsWith(UPLOADS_DIR)) return null
        val name = linuxPath.substring(UPLOADS_DIR.length)
        if (name.isEmpty() || name == "." || name == ".." || name.contains('/') || name.contains('\u0000')) return null
        return name
    }

    /**
     * The files of the user message [parts] that have no part of their own
     * and so get their card from the text. Empty for an old record (see the
     * class comment) and for a message with no block.
     */
    fun uploadedFiles(parts: JSONArray): List<Entry> {
        val pathsOfParts = HashSet<String>()
        var imageWithoutPath = false
        var texts: MutableList<String>? = null
        for (i in 0 until parts.length()) {
            val part = parts.optJSONObject(i) ?: continue
            when (part.optString("type")) {
                "mediaRef" -> {
                    val v = part.optJSONObject("value") ?: continue
                    val mime = v.optString("mimeType", "")
                    val linux = v.optString("linuxPath", "")
                    if (mime.startsWith("image/")) {
                        if (linux.isEmpty()) imageWithoutPath = true else pathsOfParts.add(linux)
                        continue
                    }
                    // A pasted block is content of the message, not an attached file.
                    if (com.openminis.app.ui.chat.PastedMedia.isPastedRef(mime, v.optString("originalFileName", "").ifEmpty { null })) continue
                    // A file with a part of its own: an old record.
                    return emptyList()
                }
                "text" -> {
                    val value = part.optString("value", "")
                    if (value.contains(OPEN_TAG)) (texts ?: ArrayList<String>().also { texts = it }).add(value)
                }
            }
        }
        val found = texts ?: return emptyList()
        val out = ArrayList<Entry>()
        for (text in found) {
            for (e in entries(text)) {
                if (uploadName(e.linuxPath) == null) continue
                if (e.linuxPath in pathsOfParts) continue
                // An image part stored without its path (its uploads copy
                // failed, or a row older than that field): its line, if there
                // is one, cannot be matched by path - matched by kind instead.
                if (imageWithoutPath && MediaPreviewLabel.isImageName(e.name)) continue
                out.add(e)
            }
        }
        return out
    }

    /** As [uploadedFiles], from the stored JSON; empty when it does not parse. */
    fun uploadedFiles(partsJson: String): List<Entry> {
        if (!partsJson.contains("user-attached-files")) return emptyList()
        return try { uploadedFiles(JSONArray(partsJson)) } catch (_: Exception) { emptyList() }
    }
}
