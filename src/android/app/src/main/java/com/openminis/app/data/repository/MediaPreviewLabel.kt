package com.openminis.app.data.repository

import org.json.JSONObject

/**
 * [FIX-261111-06] The last-message preview for a row that carries attachments
 * and no text: "[Image]", "[Video]", "[Audio]", or "[File] name.pdf".
 *
 * Every attachment is persisted as a `mediaRef` part, images and files alike,
 * and the preview used to print "[Image]" for any of them - a lone PDF showed
 * as "[Image]" in the session list.
 *
 * The first attachment decides the label: it is the one the user picked first,
 * and adding more files to the same message does not change what the row says.
 * The type comes from `mimeType`; rows written without one fall back to the
 * extension of `originalFileName`, then of `relativePath`, then to "[File]".
 * The tokens stay English and bracketed, as "[Image]" always was: the preview
 * column is stored text shared with sync and backup, not a UI resource.
 */
internal object MediaPreviewLabel {
    const val IMAGE = "[Image]"
    const val VIDEO = "[Video]"
    const val AUDIO = "[Audio]"
    const val FILE = "[File]"

    /** Same ceiling as the text preview. */
    const val MAX_LENGTH = 100

    private val IMAGE_EXT = setOf("jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif", "svg")
    private val VIDEO_EXT = setOf("mp4", "m4v", "mov", "webm", "mkv", "avi", "3gp", "3g2", "mpeg", "mpg", "ts")
    private val AUDIO_EXT = setOf("mp3", "m4a", "aac", "wav", "ogg", "oga", "opus", "flac", "amr", "wma", "aiff", "aif", "caf", "mid", "midi")

    /** [value] is the `value` object of a `mediaRef` part; null reads as a file of unknown type. */
    fun of(value: JSONObject?): String {
        val mime = value?.optString("mimeType").orEmpty().trim().lowercase()
        val name = value?.optString("originalFileName").orEmpty().trim()
        val path = value?.optString("relativePath").orEmpty().trim()
        val kind = kindOfMime(mime) ?: kindOfName(name) ?: kindOfName(path) ?: FILE
        if (kind != FILE || name.isEmpty()) return kind
        val room = MAX_LENGTH - FILE.length - 1
        val shown = if (name.length <= room) name else name.take(room - 1) + "…"
        return "$FILE $shown"
    }

    /**
     * [FIX-261121-10] The preview of a file that has no `mediaRef` part: it
     * is named only in the message's `<user-attached-files>` text. Same
     * tokens as [of], by the name's extension.
     */
    fun ofName(name: String): String {
        val kind = kindOfName(name.trim()) ?: FILE
        if (kind != FILE || name.isBlank()) return kind
        val room = MAX_LENGTH - FILE.length - 1
        val shown = if (name.length <= room) name else name.take(room - 1) + "…"
        return "$FILE $shown"
    }

    fun isImageName(name: String): Boolean = kindOfName(name) == IMAGE

    /** [FIX-261112-01] What the session list shows for each stored token, in the UI language. */
    data class Shown(
        val photo: String,
        val video: String,
        val audio: String,
        val file: String,
        val fileNamed: (String) -> String,
    )

    /**
     * [FIX-261112-01] The session-list text for a stored preview: a bare
     * token reads as a word ("Photo", "图片") instead of "[Image]", and
     * "[File] a.pdf" as "File: a.pdf". The stored column keeps the English
     * token, since sync, backup and the other platforms read it; any other
     * preview, a text message that happens to start with "[File]" included
     * only when the name follows a space, is shown as it is.
     */
    fun display(raw: String, shown: Shown): String = when {
        raw == IMAGE -> shown.photo
        raw == VIDEO -> shown.video
        raw == AUDIO -> shown.audio
        raw == FILE -> shown.file
        raw.startsWith("$FILE ") && raw.length > FILE.length + 1 -> shown.fileNamed(raw.substring(FILE.length + 1))
        else -> raw
    }

    private fun kindOfMime(mime: String): String? = when {
        mime.startsWith("image/") -> IMAGE
        mime.startsWith("video/") -> VIDEO
        mime.startsWith("audio/") -> AUDIO
        mime.isEmpty() || mime == "application/octet-stream" -> null
        else -> FILE
    }

    private fun kindOfName(name: String): String? {
        val dot = name.lastIndexOf('.')
        if (dot < 0 || dot == name.length - 1 || name.lastIndexOf('/') > dot) return null
        val ext = name.substring(dot + 1).lowercase()
        return when (ext) {
            in IMAGE_EXT -> IMAGE
            in VIDEO_EXT -> VIDEO
            in AUDIO_EXT -> AUDIO
            else -> null
        }
    }
}
