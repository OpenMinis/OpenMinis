package com.openminis.app.diagnostics

import com.openminis.app.util.countMatches
import java.util.concurrent.atomic.AtomicReference

/**
 * [T-android-content-perf-diag] Summary-level content-shape diagnostics for the
 * markdown render perf path. Given a message body, computes a cheap structural
 * fingerprint (length, lines, paragraphs, table / code-block / math markers)
 * that pinpoints *which content structure* is driving a render hang — without
 * ever logging the body itself (no perf overhead, no privacy leak).
 *
 * Used by:
 *  - ChatScreen cold-open summary — one line per large message.
 *  - LargeContentGuard — at streaming degrade + stream-end markdown swap.
 *  - HangDetector — attaches the currently-rendering message's fingerprint to
 *    each JankDiag stall sample (via [currentRender]) so a Matcher/Pattern
 *    stack maps straight to "this message, this structure" from the log alone.
 */
/** Below this length a message never drives a render hang, so skip the summary. */
const val CONTENT_DIAG_MIN_CHARS = 5_000

/**
 * Only this many leading characters are scanned for structure (GH #426). The
 * marker counts used to scan the whole body with Kotlin's findAll, which makes
 * one Matcher - and one native copy of the whole body - per match: opening a
 * session with 20 long math-heavy replies held 577 MB of copies (INV-261028-01
 * repro.md). The first 32K characters still show what shape a message has; the
 * log line says how much was scanned.
 */
const val CONTENT_DIAG_SCAN_CHARS = 32_000

/** ChatScreen's cold-open summary covers at most this many large messages, newest first. */
const val CONTENT_DIAG_COLD_OPEN_MAX = 20

object ContentDiag {

    data class Summary(
        val chars: Int,
        val lines: Int,
        val paragraphs: Int,
        val tableCount: Int,
        val codeBlockCount: Int,
        val mathCount: Int,
        /** Characters the counts above (except chars and lines) were taken from. */
        val scannedChars: Int = chars,
    ) {
        val hasTable: Boolean get() = tableCount > 0
        val hasCodeBlock: Boolean get() = codeBlockCount > 0
        val hasMath: Boolean get() = mathCount > 0

        /** Compact, greppable key=value fragment (no session/idx prefix). */
        fun asLogFields(): String =
            "chars=$chars lines=$lines paragraphs=$paragraphs " +
                "hasTable=$hasTable tableCount=$tableCount " +
                "hasCodeBlock=$hasCodeBlock codeBlockCount=$codeBlockCount " +
                "hasMath=$hasMath mathCount=$mathCount scanned=$scannedChars"
    }

    // Fenced code block opener/closer (``` or ~~~), start-of-line.
    private val FENCE = Regex("""(?m)^\s{0,3}(```|~~~)""")
    // A markdown table separator row: | --- | :---: | --- | (the load-bearing
    // line that turns pipe rows into a real table).
    private val TABLE_SEP = Regex("""(?m)^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)+\|?\s*$""")
    // Display math: $$…$$ or \[…\]. Counted as blocks (pairs → count via markers/2).
    private val DISPLAY_MATH_DOLLAR = Regex("""\$\$""")
    private val DISPLAY_MATH_BRACKET = Regex("""\\\[""")
    // Inline math: \(…\) or single-$…$ (rough — single-$ is only counted when it
    // is NOT part of a $$ run, to avoid double-counting display math).
    private val INLINE_MATH_PAREN = Regex("""\\\(""")
    private val PARAGRAPH_BREAK = Regex("\\n\\s*\\n")

    /**
     * Compute the structural summary. O(n) over the text with a handful of
     * regex scans — cheap enough to call on the cold-open path, but callers
     * should still gate on a size threshold to avoid summarizing tiny bodies.
     */
    fun summarize(text: String): Summary {
        if (text.isEmpty()) return Summary(0, 0, 0, 0, 0, 0)
        val lines = text.count { it == '\n' } + 1
        // [#426] Bounded input, one Matcher per count (RegexScan): never a native
        // copy of the body per match.
        val scan = if (text.length > CONTENT_DIAG_SCAN_CHARS) text.substring(0, CONTENT_DIAG_SCAN_CHARS) else text
        // Paragraphs: runs separated by one-or-more blank lines.
        val paragraphs = scan.split(PARAGRAPH_BREAK)
            .count { it.isNotBlank() }
            .coerceAtLeast(1)
        // Fenced code blocks = fence markers / 2 (round up an unclosed trailing fence).
        val fenceMarkers = FENCE.countMatches(scan)
        val codeBlockCount = (fenceMarkers + 1) / 2
        val tableCount = TABLE_SEP.countMatches(scan)
        val displayDollar = DISPLAY_MATH_DOLLAR.countMatches(scan) / 2
        val displayBracket = DISPLAY_MATH_BRACKET.countMatches(scan)
        val inlineParen = INLINE_MATH_PAREN.countMatches(scan)
        val mathCount = displayDollar + displayBracket + inlineParen
        return Summary(
            chars = text.length,
            lines = lines,
            paragraphs = paragraphs,
            tableCount = tableCount,
            codeBlockCount = codeBlockCount,
            mathCount = mathCount,
            scannedChars = scan.length,
        )
    }

    // ─── Current-render fingerprint for HangDetector correlation ───────────────

    data class RenderMarker(val sessionId: String, val messageId: String, val summary: Summary)

    private val current = AtomicReference<RenderMarker?>(null)

    /** Called by the render path when it begins rendering a large message body. */
    fun setCurrentRender(sessionId: String, messageId: String, summary: Summary) {
        current.set(RenderMarker(sessionId, messageId, summary))
    }

    /** Cleared when the large render completes / the block leaves composition. */
    fun clearCurrentRender(messageId: String) {
        val cur = current.get()
        if (cur != null && cur.messageId == messageId) current.set(null)
    }

    /** For HangDetector: a greppable fragment for the message on-screen, or "". */
    fun currentRenderLogFields(): String {
        val cur = current.get() ?: return ""
        return " renderSession=${cur.sessionId} renderMsg=${cur.messageId} ${cur.summary.asLogFields()}"
    }
}
