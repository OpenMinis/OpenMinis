package com.openminis.app.ui.chat

/**
 * [PAR-261111-03] Whether an assistant text block draws nothing at all, so the
 * list gives it no row: no content, only whitespace, or only empty Markdown
 * links (`[]()`). Port of iOS AssistantTextVisibility (369ab25d9,
 * FIX-261107-17).
 *
 * Some models end every reply with a signature like "⚡[]()". When that is all
 * the text before a tool call, the block is just "[]()": the Markdown renderer
 * draws nothing, but the block was not empty, so it kept a text row and its
 * spacing - a blank gap between two tool capsules. A signature after real
 * text ("Pika~ ⚡[]()") still shows.
 */
object AssistantTextVisibility {
    /** Longer text always has something to show; keeps the check cheap on every list build. */
    const val MAX_INVISIBLE_LENGTH = 256

    private val emptyLink = Regex("""\[\s*]\(\s*\)""")

    fun rendersNothing(content: String): Boolean {
        if (content.isEmpty()) return true
        if (content.toByteArray(Charsets.UTF_8).size > MAX_INVISIBLE_LENGTH) return false
        return emptyLink.replace(content.trim(), "").isBlank()
    }
}
