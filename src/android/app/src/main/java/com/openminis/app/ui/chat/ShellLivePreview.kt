package com.openminis.app.ui.chat

/**
 * [FIX-261027-18] What a running shell_execute card shows: its last [maxLines]
 * lines, each at most [maxLineChars] long.
 *
 * It replaces `"$current\n$line"` followed by
 * `lines().takeLast(50).joinToString("\n")` on every line, which copied the
 * whole window three times per line and kept lines of any length - so one
 * 28-million-character line became a 111 MB StringBuilder and crashed the app
 * (1.15 build 37). Here a line is cut once on the way in, the window is a
 * deque, and the text is built only when the card is republished.
 *
 * Thread-safe: lines arrive on the shell's reader thread, the text is read by
 * the publisher.
 */
internal class ShellLivePreview(
    private val maxLines: Int = MAX_LINES,
    private val maxLineChars: Int = MAX_LINE_CHARS,
) {
    private val lines = ArrayDeque<String>()

    /**
     * One line from the reader. A '\r' in it splits it the way the old
     * `lines()` re-split did, so progress output looks the same as before.
     */
    @Synchronized
    fun add(line: String) {
        for (part in line.lines()) {
            lines.addLast(if (part.length > maxLineChars) part.substring(0, maxLineChars) + ToolTextTail.ELLIPSIS else part)
        }
        while (lines.size > maxLines) lines.removeFirst()
    }

    @Synchronized
    fun text(): String = lines.joinToString("\n")

    companion object {
        /** The window the card always kept. */
        const val MAX_LINES = 50

        /** The reader's own cap, plus room for its "line truncated" note. */
        const val MAX_LINE_CHARS = com.openminis.app.sandbox.ShellLineFeeder.MAX_LINE_CHARS + 64
    }
}
