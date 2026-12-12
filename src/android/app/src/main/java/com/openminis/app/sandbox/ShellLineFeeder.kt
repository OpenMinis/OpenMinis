package com.openminis.app.sandbox

/**
 * [FIX-261027-18] Splits a command's streamed output into lines for the live
 * preview, holding at most [maxLineChars] of any one line.
 *
 * The readers used to keep the unfinished line in a StringBuilder, search it
 * for '\n' from index 0 after every 8 KB read, and hand the whole line over
 * when it ended. A line with no newline for tens of MB (a minified bundle, a
 * base64 blob, `tr -d '\n'`) therefore cost O(n²) scanning, held the full line
 * twice, and the chat preview then concatenated it into its 50-line window:
 * the 111 MB allocation that crashed 1.15 build 37 (FreshProcessShell.feedLines
 * -> ChatViewModel's lineCallback, recovered from the R8 mapping).
 *
 * Each read is scanned once from where it starts. A line longer than
 * [maxLineChars] keeps its start and is delivered with a note of how much was
 * left out; the rest of it is counted, not stored. The preview is all a line
 * is used for - the tool result comes from [HeadTailCapture], untouched.
 *
 * Not thread-safe; each reader owns its feeder.
 */
internal class ShellLineFeeder(
    private val maxLineChars: Int = MAX_LINE_CHARS,
    /** ShellExecutor's behaviour: '\r' never reaches a line. */
    private val dropCarriageReturns: Boolean = false,
    private val callback: (String) -> Unit,
) {
    private val line = StringBuilder()
    private var dropped = 0L

    /** Delivers every line [text] completes; keeps the unfinished one. */
    fun feed(text: CharSequence) {
        var start = 0
        while (true) {
            val newline = text.indexOf('\n', start)
            take(text, start, if (newline < 0) text.length else newline)
            if (newline < 0) return
            emit()
            start = newline + 1
        }
    }

    /** Delivers the unfinished line, if there is one. */
    fun flush() {
        if (line.isNotEmpty() || dropped > 0) emit()
    }

    private fun take(text: CharSequence, start: Int, end: Int) {
        if (dropCarriageReturns) {
            for (i in start until end) {
                val c = text[i]
                if (c == '\r') continue
                if (line.length < maxLineChars) line.append(c) else dropped++
            }
            return
        }
        val room = maxLineChars - line.length
        val kept = minOf(room, end - start)
        if (kept > 0) line.append(text, start, start + kept)
        dropped += (end - start - kept)
    }

    private fun emit() {
        val text = if (dropped > 0) "$line$TRUNCATION_NOTE$dropped more characters]" else line.toString()
        line.setLength(0)
        dropped = 0
        callback(text)
    }

    companion object {
        /** Longest line delivered whole: well past what the tool card or detail sheet lays out. */
        const val MAX_LINE_CHARS = 8_192

        const val TRUNCATION_NOTE = " … [line truncated: "
    }
}
