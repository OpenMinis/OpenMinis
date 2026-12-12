package com.openminis.app.ui.chat

import org.json.JSONObject
import java.io.File

/**
 * Where a non-image attachment's one copy is, and how the `mediaRef` parts
 * of OLDER messages are resolved.
 *
 * [FIX-261121-07] (OpenMinis/OpenMinis#593) A non-image attachment has one
 * copy on disk: the file in the session's uploads folder
 * (`filesDir/minis-sessions/<sid>/attachments/uploads/<name>`, the shell's
 * `/var/minis/attachments/uploads/<name>`). Until then it was also copied
 * into the media store (`filesDir/media/yyyy/MM/dd/<sid>/<uuid>.<ext>`) for
 * the chat's file card (T150/T151, b66235575).
 *
 * [FIX-261121-10] A message stores no part for such a file any more: its card
 * is rebuilt from the `<user-attached-files>` text, as on iOS (see
 * [com.openminis.app.data.repository.AttachedFilesInventory]). What is left
 * here is read-only, for the two forms earlier builds wrote:
 *  - a `mediaRef` whose `relativePath` is a file in the media store - every
 *    message with a file attachment before FIX-261121-07, and every image and
 *    pasted block to this day;
 *  - a `mediaRef` marked `"store":"uploads"` with a `linuxPath` - written
 *    only by development builds between FIX-261121-07 and FIX-261121-10 and
 *    never released. It is still read (the file is found from `linuxPath`'s
 *    last name in the message's own session; its `relativePath` is ignored),
 *    and never written.
 */
object UploadedFileRef {
    const val STORE_KEY = "store"
    const val STORE_UPLOADS = "uploads"
    const val LINUX_DIR = "/var/minis/attachments/uploads/"

    /** The uploads folder of [sessionId] on the host. */
    fun uploadsDir(filesDir: File, sessionId: String): File =
        File(filesDir, "minis-sessions/$sessionId/attachments/uploads")

    /**
     * The file name inside the uploads folder when [value] (a `mediaRef`
     * part's value) is the `store:"uploads"` form, else null. A name that is
     * not one plain path component is refused: the part may come from a
     * restored backup, and nothing outside the uploads folder is ever opened
     * for it.
     */
    fun safeNameOf(value: JSONObject): String? {
        if (value.optString(STORE_KEY, "") != STORE_UPLOADS) return null
        val linux = value.optString("linuxPath", "")
        if (!linux.startsWith(LINUX_DIR)) return null
        val name = linux.substring(LINUX_DIR.length)
        if (name.isEmpty() || name == "." || name == ".." || name.contains('/') || name.contains('\u0000')) return null
        return name
    }

    /** Where a stored attachment's file is, and which form the part has. */
    class Resolved(val file: File, val isUploads: Boolean)

    /**
     * The file behind a `mediaRef` value of a message of [sessionId]: the
     * uploads file for the `store:"uploads"` form (whether or not it still
     * exists - the caller shows a card that says so), the media-store file
     * for every other part, or null when the part names no file.
     */
    fun resolve(value: JSONObject, sessionId: String, filesDir: File, mediaBaseDir: File): Resolved? {
        safeNameOf(value)?.let { return Resolved(File(uploadsDir(filesDir, sessionId), it), isUploads = true) }
        val rel = value.optString("relativePath", "")
        if (rel.isEmpty()) return null
        return Resolved(File(mediaBaseDir, rel), isUploads = false)
    }
}
