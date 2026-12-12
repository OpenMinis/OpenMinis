package com.openminis.app.ui.chat

import org.json.JSONObject
import java.io.File

/**
 * How an image attachment is stored since FIX-261121-11, and how its
 * `mediaRef` part is read back.
 *
 * [FIX-261121-11] (OpenMinis/OpenMinis#593) An image's ORIGINAL is kept once:
 * the file in the session's uploads folder
 * (`filesDir/minis-sessions/<sid>/attachments/uploads/<name>`, the shell's
 * `/var/minis/attachments/uploads/<name>`). The message's `mediaRef` points at
 * a second, small file: the exact bytes the model was sent (at most 2000 px,
 * usually a few hundred KB), at `minis-sessions/<sid>/attachments/<uuid>.<ext>`.
 * That is where iOS keeps the same file (ChatStore.saveMedia,
 * `<sid>/attachments/<uuid>.<ext>` under MinisChat/minis), so the record's
 * `relativePath` has the iOS shape, the file travels with the session folder
 * (backup export, chat duplicate, delete) and a backup restored on iOS finds
 * it where iOS looks.
 *
 * Until then the original was stored twice: in the dated media store
 * (`filesDir/media/yyyy/MM/dd/<sid>/<uuid>.<ext>`, which the `mediaRef`
 * named) and in uploads.
 *
 * The two forms are told apart by [COPY_KEY] = [COPY_MODEL], never by size or
 * path: a part with it holds the model's copy in its own session's folder; a
 * part without it is an older record whose `relativePath` is a media-store
 * original, read exactly as before. Nothing already stored is rewritten or
 * removed.
 *
 * Reading a marked part never trusts its paths further than one file name:
 * the file is looked up in the folder of the session the MESSAGE belongs to,
 * so a duplicated chat or a restored copy opens its own files, and a name
 * from a backup cannot reach outside that folder.
 */
object ModelImageRef {
    const val COPY_KEY = "copy"
    const val COPY_MODEL = "model"

    /** Set when the model's copy is a reduction: the original's and the copy's sizes, for the note. */
    const val DOWNSCALE_KEY = "downscale"

    fun isModelCopy(value: JSONObject?): Boolean = value?.optString(COPY_KEY, "") == COPY_MODEL

    /** The folder the model's copies of [sessionId] are written to. */
    fun modelDir(filesDir: File, sessionId: String): File = File(filesDir, "minis-sessions/$sessionId/attachments")

    /** The `relativePath` a new part records: iOS's `<sid>/attachments/<name>`. */
    fun relativePath(sessionId: String, name: String): String = "$sessionId/attachments/$name"

    /** One plain file name, or null. */
    internal fun safeName(name: String?): String? {
        if (name.isNullOrEmpty() || name == "." || name == "..") return null
        if (name.contains('/') || name.contains('\\') || name.contains('\u0000')) return null
        return name
    }

    /**
     * The model's copy behind a marked part of a message of [sessionId]
     * (whether or not it still exists), or null when the part is not marked
     * or names no usable file. [sessionsRoot] is `filesDir/minis-sessions`.
     */
    fun modelFile(value: JSONObject, sessionId: String, sessionsRoot: File): File? {
        if (!isModelCopy(value)) return null
        val parts = value.optString("relativePath", "").split('/')
        if (parts.size != 3 || parts[1] != "attachments") return null
        val name = safeName(parts[2]) ?: return null
        return File(sessionsRoot, "$sessionId/attachments/$name")
    }

    /**
     * The original in the uploads folder of [sessionId] that a marked part
     * names through its `linuxPath`, or null when there is none to name.
     */
    fun originalFile(value: JSONObject, sessionId: String, sessionsRoot: File): File? {
        if (!isModelCopy(value)) return null
        val linux = value.optString("linuxPath", "")
        if (!linux.startsWith(UploadedFileRef.LINUX_DIR)) return null
        val name = safeName(linux.substring(UploadedFileRef.LINUX_DIR.length)) ?: return null
        return File(sessionsRoot, "$sessionId/attachments/uploads/$name")
    }

    /** The sizes a new part records when the model got a reduced copy. */
    fun downscaleJson(d: com.openminis.app.provider.ImageBudget.Downscaled): JSONObject =
        JSONObject()
            .put("originalWidth", d.originalWidth)
            .put("originalHeight", d.originalHeight)
            .put("width", d.width)
            .put("height", d.height)

    /**
     * The "downscaled before sending" description of a marked part, rebuilt
     * from the sizes it recorded - the note the first send put after the
     * picture, so the rebuilt turn says the same thing. Null when it
     * recorded none (the image was sent as it was).
     */
    fun downscaleOf(value: JSONObject, bytes: ByteArray, mimeType: String): com.openminis.app.provider.ImageBudget.Downscaled? {
        val d = value.optJSONObject(DOWNSCALE_KEY) ?: return null
        val ow = d.optInt("originalWidth", 0)
        val oh = d.optInt("originalHeight", 0)
        val w = d.optInt("width", 0)
        val h = d.optInt("height", 0)
        if (ow <= 0 || oh <= 0 || w <= 0 || h <= 0) return null
        return com.openminis.app.provider.ImageBudget.Downscaled(bytes, mimeType, ow, oh, w, h)
    }

    /**
     * The file extension of a model copy whose bytes are of [mimeType]:
     * the four formats the model is sent, else the original's own extension,
     * else `bin`.
     */
    fun extensionFor(mimeType: String?, originalName: String): String = when (mimeType) {
        "image/jpeg" -> "jpg"
        "image/png" -> "png"
        "image/gif" -> "gif"
        "image/webp" -> "webp"
        else -> originalName.substringAfterLast('.', "")
            .takeIf { it.length in 1..10 && it.all { c -> c.isLetterOrDigit() } }
            ?.lowercase() ?: "bin"
    }

    /** The largest model copy a rebuild reads (a stored copy is a few MB at most). */
    const val MAX_READ_BYTES = 16L * 1024 * 1024

    /**
     * What the model reads on a rebuild when neither the stored copy nor the
     * original is on the device any more. English: model-facing text.
     */
    fun missingImagePlaceholder(linuxPath: String?): String {
        val where = if (!linuxPath.isNullOrBlank()) " It was attached as $linuxPath." else ""
        return "[Attached image omitted: it is missing from this device - neither the copy sent before nor the original is left.$where]"
    }
}
