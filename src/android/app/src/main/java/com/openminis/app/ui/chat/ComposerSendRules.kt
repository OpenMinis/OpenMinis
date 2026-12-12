package com.openminis.app.ui.chat

/**
 * [PAR-261111-03] What the composer may send, from plain inputs (port of iOS
 * ComposerSendRules, 9ca4c7137, OpenMinis/OpenMinis#557).
 *
 * An attachment is content on its own: an image or a file with no text is a
 * whole message, idle or while a reply runs (it is queued then). The send
 * button already counted attachments; the swipe-up-to-send gesture (and the
 * voice panel's pull) asked for text only, so with just a photo in the tray a
 * swipe opened the keyboard instead of sending. Android attachments have no
 * loading / failed state (InputAttachment holds a ready Uri), so there is no
 * blocker to explain, unlike iOS.
 */
object ComposerSendRules {

    /** Something to send: text, an attachment, or speech voice input still owes as text. */
    fun hasSendable(text: String, attachmentCount: Int, voiceOwesText: Boolean = false): Boolean =
        text.isNotBlank() || attachmentCount > 0 || voiceOwesText

    /**
     * [PAR-261114-01] Whether a drag on the composer that has ended puts the
     * keyboard away: a vertical one, with the field focused, released under
     * the composer (on the keyboard) - iOS AIChatView+InputBar's
     * `isVertical && inputFocused && endY > inputBarHeight`. A drag that stays
     * inside a tall composer is left alone, as there.
     */
    fun dragDismissesKeyboard(
        claimed: Boolean,
        totalDx: Float,
        totalDy: Float,
        focused: Boolean,
        endY: Float,
        composerHeight: Float,
    ): Boolean = claimed && focused && totalDy > 0f &&
        kotlin.math.abs(totalDy) > kotlin.math.abs(totalDx) && endY > composerHeight

    /**
     * The first user message as the title model (and the fallback title) reads
     * it: the typed text without the `<user-attached-files>` manifest, on one
     * line. An attachments-only message gives its file names instead of an
     * empty "User:" line and no fallback title.
     */
    fun titleSubject(content: String, attachmentNames: List<String>): String {
        var text = content
        val start = text.indexOf("<user-attached-files>")
        if (start >= 0) {
            val endTag = "</user-attached-files>"
            val end = text.indexOf(endTag, start)
            text = if (end >= 0) text.substring(0, start) + text.substring(end + endTag.length) else text.substring(0, start)
        }
        val cleaned = text.replace(Regex("\\s+"), " ").trim()
        if (cleaned.isNotEmpty()) return cleaned
        return attachmentNames.map { it.trim() }.filter { it.isNotEmpty() }.joinToString(", ")
    }
}
