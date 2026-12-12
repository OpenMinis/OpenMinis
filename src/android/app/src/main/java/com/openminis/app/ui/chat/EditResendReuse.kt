package com.openminis.app.ui.chat

import android.net.Uri
import com.openminis.app.data.repository.AttachedFilesInventory
import org.json.JSONArray
import org.json.JSONObject
import java.io.File

/**
 * [FIX-261122-03] Edit and resend keeps the files the edited message already
 * stored instead of copying them again.
 *
 * Editing a message puts its attachments back into the composer
 * ([ChatViewModel.editMessage]) and the resend ingests them like any picked
 * file: each one was copied into the uploads folder a second time, under a
 * `_1` name ([ChatAttachmentIngest.uniqueUploadFileName]), an image also got a
 * second model copy, and since FIX-261121-10 rebuilds a file card from the
 * uploads name, the card of the resent message read `report5_1.pdf`.
 *
 * An attachment restored by an edit ([InputAttachment.fromMessageId]) now
 * reuses the stored file when it is still there:
 *  - the restored uri is a file directly inside THIS session's uploads folder
 *    (every record since FIX-261121-07/-11): that file. Checked on the
 *    canonical path, so a symlink in the folder that points elsewhere, a
 *    `..` name or another session's folder is not reused;
 *  - an older record restored from the media store: the uploads file the
 *    edited message's `<user-attached-files>` block names for it - a name the
 *    upload naming could have given this attachment, and the same size as the
 *    media-store file. Anything else is copied as before.
 * A reused image also reuses the model copy its stored part names, so no
 * second small copy is written either; without one (an older record, or a
 * resend that has no stored message to read) only that copy is written.
 *
 * A reused file is never added to the ingest's clean-up list: Stop during the
 * resend must not delete the only copy of a file the composer still holds.
 * Every attachment that cannot be reused (removed or renamed from the shell,
 * replaced in the composer, picked new) is copied exactly as before.
 *
 * The agent may have changed a stored file in place; the resend then sends
 * the file as it is now, which is also what the copy used to read.
 */
internal object EditResendReuse {

    /** A stored file the resend uses as it is. */
    class Plan(
        /** The uploads file. */
        val original: File,
        /** An image's stored `mediaRef` part (the model copy form) whose copy exists, else null. */
        val modelPart: JSONObject?,
        /** That part's model copy. */
        val modelFile: File?,
    )

    /**
     * What the edited message stored, read from its row(s) before the edit
     * deletes them: the lines of its `<user-attached-files>` block and the
     * model-copy parts of its images, by the uploads name of their original.
     */
    class Source(
        val entries: List<AttachedFilesInventory.Entry>,
        val modelParts: Map<String, JSONObject>,
    ) {
        companion object {
            fun of(partsJsons: List<String>): Source {
                val entries = ArrayList<AttachedFilesInventory.Entry>()
                val modelParts = HashMap<String, JSONObject>()
                for (json in partsJsons) {
                    val arr = try { JSONArray(json) } catch (_: Exception) { continue }
                    for (i in 0 until arr.length()) {
                        val part = arr.optJSONObject(i) ?: continue
                        when (part.optString("type")) {
                            "text" -> entries.addAll(AttachedFilesInventory.entries(part.optString("value", "")))
                            "mediaRef" -> {
                                val v = part.optJSONObject("value") ?: continue
                                if (!ModelImageRef.isModelCopy(v)) continue
                                val name = AttachedFilesInventory.uploadName(v.optString("linuxPath", "")) ?: continue
                                modelParts.putIfAbsent(name, part)
                            }
                        }
                    }
                }
                return Source(entries, modelParts)
            }
        }
    }

    /**
     * The stored file [attachment] can be sent as, or null to copy it as
     * before. [claimed] holds the files already given to an earlier
     * attachment of the same send; the one returned is added to it.
     */
    fun resolve(
        attachment: InputAttachment,
        uploadsDir: File,
        sessionsRoot: File,
        sessionId: String,
        source: Source?,
        claimed: MutableSet<File>,
    ): Plan? {
        if (attachment.fromMessageId == null) return null
        val restored = localFile(attachment.uri) ?: return null
        val original = directChild(restored, uploadsDir)
            ?: source?.let { fromInventory(attachment, restored, uploadsDir, it, claimed) }
            ?: return null
        if (!claimed.add(original)) return null
        if (!attachment.isImage) return Plan(original, null, null)
        val part = source?.modelParts?.get(original.name)
        val model = part?.optJSONObject("value")?.let { modelCopyOf(it, sessionsRoot, sessionId) }
        return if (part != null && model != null) Plan(original, part, model) else Plan(original, null, null)
    }

    /** The file behind a `file://` uri, else null. */
    internal fun localFile(uri: Uri?): File? {
        if (uri == null || uri.scheme != "file") return null
        val path = uri.path?.takeIf { it.isNotEmpty() } ?: return null
        return File(path)
    }

    /**
     * The file in [dir] that [file] is, when its canonical path is a regular
     * file directly inside [dir]'s canonical path, else null. The canonical
     * path is only the check (a symlink or `..` cannot pass it); the file
     * returned keeps [dir]'s own spelling, which is how every other path of
     * the app names it (`/data/user/0/...`, not the canonical `/data/data/...`).
     */
    internal fun directChild(file: File, dir: File): File? {
        val canonicalDir = runCatching { dir.canonicalFile }.getOrNull() ?: return null
        val canonical = runCatching { file.canonicalFile }.getOrNull() ?: return null
        if (canonical.parentFile != canonicalDir || !canonical.isFile) return null
        return File(dir, canonical.name)
    }

    /**
     * An older record: the attachment came back from the media store. The
     * uploads file its message listed for it, when one is still there with
     * the same size.
     */
    private fun fromInventory(
        attachment: InputAttachment,
        restored: File,
        uploads: File,
        source: Source,
        claimed: Set<File>,
    ): File? {
        val size = restored.takeIf { it.isFile }?.length() ?: return null
        for (e in source.entries) {
            val name = AttachedFilesInventory.uploadName(e.linuxPath) ?: continue
            if (!couldBeUploadNameOf(name, attachment.fileName)) continue
            val file = directChild(File(uploads, name), uploads) ?: continue
            if (file in claimed || file.length() != size) continue
            return file
        }
        return null
    }

    /**
     * True when [uploadName] is a name the upload naming could have given a
     * file called [fileName]: its sanitized form, or that with `_N` before
     * the extension ([ChatAttachmentIngest.uniqueUploadFileName]).
     *
     * [FIX-261203-02] OpenMinis#634. One naming, shared with the ingest
     * (this used to be a copy of the old sanitizer). A message sent before
     * #634 holds the old, ASCII-only name (`_______Mod.rar`), so that form
     * is still matched: re-sending such a message keeps reusing its file.
     */
    internal fun couldBeUploadNameOf(uploadName: String, fileName: String): Boolean =
        ChatAttachmentIngest.isUploadNameFor(uploadName, ChatAttachmentIngest.sanitizeUploadName(fileName)) ||
            ChatAttachmentIngest.isUploadNameFor(uploadName, ChatAttachmentIngest.legacySanitizeUploadName(fileName))

    /** The model copy a stored part names, when it is a regular file in its session's folder. */
    private fun modelCopyOf(value: JSONObject, sessionsRoot: File, sessionId: String): File? {
        val file = ModelImageRef.modelFile(value, sessionId, sessionsRoot) ?: return null
        val copy = directChild(file, File(sessionsRoot, "$sessionId/attachments")) ?: return null
        if (copy.length() > ModelImageRef.MAX_READ_BYTES) return null
        return copy
    }
}
