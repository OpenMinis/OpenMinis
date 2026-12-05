package com.openminis.app.speech

/**
 * [T-android-tts-paragraph-pipeline] Cuts a reply into the units read-aloud
 * speaks one at a time: whole lines, not sentences.
 *
 * ## Why lines
 * The units used to be sentences, force-cut again at 60 characters. Every one
 * of them was a separate request, synthesized only once the previous one had
 * finished playing, so a reply was a sentence, a wait, a sentence, a wait —
 * measured at 3–4 s of silence between sentences on a cloud voice. A line is
 * the paragraph, list item or heading the model actually wrote, and it is long
 * enough (dozens of seconds of speech) that the next unit's synthesis hides
 * behind the one playing.
 *
 * ## Rules, in the order they apply
 *  - A unit closes at a blank line (a paragraph boundary), and at a line end
 *    once it has reached [SOFT_LIMIT] — that is how short list items and
 *    table rows are merged into one breath instead of one request each.
 *  - A line longer than [HARD_LIMIT] is closed at its next sentence end, past
 *    [HARD_LIMIT] + [PAUSE_SLACK] at the next clause pause, and at [MAX_UNIT]
 *    whether or not a boundary was found: no engine is handed more than that.
 *  - [eager] is the idle player's fast start. With nothing queued or playing,
 *    the FIRST unit closes at its first sentence end instead of waiting for a
 *    whole line to stream in; after that the player is no longer idle and
 *    units are whole lines again.
 *  - Numbers, URLs, link targets, entities, inline code and tags are never
 *    cut through, and a non-body block ([SpeechBlocks]) is stepped over whole
 *    — never spoken, never cut into pieces a sanitizer could no longer
 *    recognise.
 *
 * ## Streaming
 * [buffer] is a rolling buffer: the consumed prefix is removed, what is not
 * yet a complete unit stays for the next delta. While [streaming], anything
 * that might still change is left there rather than guessed at — an open
 * line, a block whose closer has not arrived, a `28.` that may become `28.98`.
 * A terminal pass ([streaming] = false, at the end of a reply or before a
 * tool runs) commits everything: the open line goes out as the last unit, and
 * a block that never closed takes what follows it with it.
 *
 * Port of the idea behind Operit's `TtsSegmenter` / `WaifuMessageProcessor`:
 * stable units only, body first. The number guards are shared with
 * [SpeechSentenceSplitter], which no longer drives read-aloud but still
 * decides where an over-long unit may be cut.
 */
object SpeechParagraphSplitter {

    /** Lines shorter than this are merged with the next one — list items, table rows. */
    const val SOFT_LIMIT = 100

    /** A unit past this length is closed at its next sentence end. */
    const val HARD_LIMIT = 300

    /** …and past [HARD_LIMIT] + this, at the next clause pause. */
    const val PAUSE_SLACK = 100

    /** Nothing is handed to an engine longer than this, boundary or not. */
    const val MAX_UNIT = 500

    /** An idle player closes its first unit at a sentence end, but not before this. */
    const val EAGER_MIN = 20

    /** [enderEnd]: the character is not a sentence end. */
    private const val NONE = 0

    /** [enderEnd]: this may yet turn out not to be a boundary — wait for more text. */
    private const val HOLD = -1

    private val ENDERS = charArrayOf('。', '！', '？', '!', '?', '…', '；', ';')
    private val PAUSES = charArrayOf('，', ',', '、')

    /** Belongs to the sentence that just ended: closing quotes and brackets, a closed emphasis. */
    private val CLOSERS = "\"'”’」』）)】》〉]*~"

    /** A URL ends at whitespace, at a closing bracket/quote, or at CJK punctuation. */
    private val URL_END = " \t\r\n<>\"'`*)]）)】」』，。！？；：、"

    /**
     * Scan [buffer] for complete units, returning each one trimmed and
     * removing the consumed prefix. What makes a unit is in the class notes.
     *
     * @param streaming true while the reply is arriving (hold back anything
     *   that may still change); false for the terminal pass.
     * @param eager the player has nothing queued or playing — get the first
     *   unit out at its first sentence end.
     */
    fun extract(
        buffer: StringBuilder,
        streaming: Boolean = true,
        eager: Boolean = false,
    ): List<String> {
        val units = mutableListOf<String>()
        val n = buffer.length
        var start = 0        // where the unit being built starts
        var lineStart = 0    // where the current line starts
        var i = 0
        // Eager is for ONE unit: once that is out the player is no longer idle.
        var greedy = eager

        fun emit(end: Int) {
            val unit = buffer.substring(start, end).trim()
            if (unit.isNotEmpty()) {
                units.add(unit)
                greedy = false
            }
            start = end
        }

        while (i < n) {
            val c = buffer[i]
            val len = i - start

            // A block that is never spoken, a code span, or a tag: stepped over whole.
            if (c == '`' || c == '<' || c == '$') {
                val blockEnd = SpeechBlocks.blockEnd(buffer, i)
                if (blockEnd == SpeechBlocks.UNCLOSED) {
                    if (streaming) break
                    if (!SpeechBlocks.startsInline(buffer, i, lineStart)) {
                        // It never closed, so it owns everything after it.
                        emit(i)
                        start = n
                        break
                    }
                    // A tag in the middle of a sentence is only a tag; the
                    // sanitizer drops that and keeps the words.
                    i = SpeechBlocks.parseTag(buffer, i)?.end ?: i + 1
                    continue
                }
                if (blockEnd > i) {
                    // On a line of its own the block ends the unit before it;
                    // mid-sentence only the block is stepped over.
                    if (SpeechBlocks.isBlank(buffer, lineStart, i)) {
                        emit(i)
                        start = blockEnd
                        lineStart = blockEnd
                    }
                    i = blockEnd
                    continue
                }
                if (c == '`') {
                    val spanEnd = SpeechBlocks.inlineCodeEnd(buffer, i)
                    if (spanEnd > i && fitsUnit(start, spanEnd)) {
                        i = spanEnd
                        continue
                    }
                    // No closer yet: the line is still open, so one may still
                    // come. A finished line cannot grow one — plain text then.
                    if (spanEnd == SpeechBlocks.UNCLOSED && streaming && buffer.indexOf('\n', i) < 0) break
                } else if (c == '<') {
                    // Any other tag (`<br>`, `<details>`) is never cut through either.
                    val tag = SpeechBlocks.parseTag(buffer, i)
                    if (tag != null && fitsUnit(start, tag.end)) {
                        i = tag.end
                        continue
                    }
                    if (streaming && tagStillStreaming(buffer, i)) break
                }
            }

            // URLs, link targets and entities: never cut inside one — unless it
            // is itself longer than a unit may be, which only a runaway URL is.
            val protected = protectedEnd(buffer, i)
            if (protected == SpeechBlocks.UNCLOSED) {
                if (streaming && buffer.indexOf('\n', i) < 0) break
            } else if (protected > i && fitsUnit(start, protected)) {
                i = protected
                continue
            }

            if (c == '\n') {
                val blankLine = SpeechBlocks.isBlank(buffer, lineStart, i)
                // The newline goes with the line it ends, so what is left in
                // the buffer starts clean at the next line.
                i++
                if (blankLine || greedy || len >= SOFT_LIMIT) emit(i)
                lineStart = i
                continue
            }

            val end = enderEnd(buffer, i, lineStart, streaming)
            if (end == HOLD) break
            if (end != NONE) {
                val unitLen = end - start
                val threshold = if (greedy) EAGER_MIN else HARD_LIMIT
                if (unitLen >= threshold) emit(end)
                i = end
                continue
            }

            if (c in PAUSES && len >= HARD_LIMIT + PAUSE_SLACK) {
                // "1," may still become "1,000".
                if (streaming && i == n - 1 && i > 0 && buffer[i - 1].isDigit()) break
                emit(i + 1)
                i++
                continue
            }

            if (len >= MAX_UNIT) {
                // No boundary turned up in time.
                emit(i)
                continue
            }
            i++
        }
        if (!streaming && start < n) emit(n)
        if (start > 0) buffer.delete(0, start)
        return units
    }

    /** Whether a run ending at [end] still leaves the unit within [MAX_UNIT]. */
    private fun fitsUnit(start: Int, end: Int): Boolean = end - start <= MAX_UNIT

    /**
     * End (exclusive) of the sentence-ending run at [i] — the ender, any ender
     * right behind it (`！！`, `？`), and the quotes/brackets that close the
     * sentence — [NONE] when [i] is not an ender, [HOLD] while streaming may
     * still turn this "boundary" into part of a number.
     */
    private fun enderEnd(text: CharSequence, i: Int, lineStart: Int, streaming: Boolean): Int {
        val c = text[i]
        if (c == '.') {
            if (!isSentencePeriod(text, i, lineStart)) return NONE
            // "28." at the very end may still become "28.98": the next delta decides.
            if (streaming && i == text.length - 1 && i > 0 && text[i - 1].isDigit()) return HOLD
        } else if (c !in ENDERS) {
            return NONE
        }
        var e = i + 1
        while (e < text.length) {
            val k = text[e]
            if (k in ENDERS || k in CLOSERS) {
                e++
                continue
            }
            if (k == '.') {
                var j = e
                while (j < text.length && text[j] == '.') j++
                // A digit before and after the dots is a number, not punctuation.
                if (e > 0 && text[e - 1].isDigit() && j < text.length && text[j].isDigit()) break
                if (j == text.length && streaming && e > 0 && text[e - 1].isDigit()) return HOLD
                e = j
                continue
            }
            break
        }
        return e
    }

    /**
     * Whether the `.` at [i] ends a sentence. A period is word-internal more
     * often than not in a model's prose — "node.js", "3.x", "v1.2",
     * "e.g.", and "3." opening a list line — and only one followed by
     * whitespace, a closing quote or the end of the text closes a sentence.
     */
    private fun isSentencePeriod(text: CharSequence, i: Int, lineStart: Int): Boolean {
        if (i == 0) return false
        val prev = text[i - 1]
        val hasNext = i + 1 < text.length
        val next = if (hasNext) text[i + 1] else ' '
        if (prev.isDigit() && next.isDigit()) return false                         // 3.14
        if (hasNext && (next.isLetterOrDigit() || next == '_' || next == '-' ||
                next == '/' || next == '@' || next == '.')
        ) return false                                                               // node.js, 1.2.3, a/b.c
        // "3. " opening a line is an ordered-list marker.
        if (prev.isDigit() && next.isWhitespace() &&
            (lineStart until i).all { text[it].isWhitespace() || text[it].isDigit() }
        ) return false
        // "e.g.", "i.e.", "U.S." — the period that ends an initialism.
        if (i >= 2 && text[i - 2] == '.') return false
        return true
    }

    /**
     * End (exclusive) of the run starting at [i] that must not be cut through:
     * a `http(s)://…` URL (its `?` and `.` are not sentence ends, and cutting
     * one in half breaks the spoken "link to host"), a Markdown link target
     * `](…)`, or an HTML entity. -1 when [i] starts none, [SpeechBlocks.UNCLOSED]
     * for a link target whose `)` has not arrived.
     */
    private fun protectedEnd(text: CharSequence, i: Int): Int {
        val c = text[i]
        if (c == 'h' || c == 'H') {
            val schemeLen = when {
                startsWithIgnoreCase(text, i, "https://") -> 8
                startsWithIgnoreCase(text, i, "http://") -> 7
                else -> return -1
            }
            var e = i + schemeLen
            while (e < text.length && text[e] !in URL_END) e++
            return e
        }
        if (c == ']' && i + 1 < text.length && text[i + 1] == '(') {
            var depth = 0
            for (e in i + 1 until text.length) {
                when (text[e]) {
                    '(' -> depth++
                    ')' -> {
                        depth--
                        if (depth == 0) return e + 1
                    }
                    '\n' -> return -1
                }
            }
            return SpeechBlocks.UNCLOSED
        }
        if (c == '&') {
            var e = i + 1
            while (e < text.length && e - i <= 10 && text[e] != ';') {
                if (!text[e].isLetterOrDigit() && text[e] != '#') return -1
                e++
            }
            return if (e < text.length && text[e] == ';') e + 1 else -1
        }
        return -1
    }

    /**
     * `<tag` with no `>` yet — a tag whose end is still streaming, so a cut
     * here could land inside it. Only a real tag shape counts: `a<b,` is prose
     * and must not be held for a `>` that is never coming.
     */
    private fun tagStillStreaming(text: CharSequence, i: Int): Boolean {
        var j = i + 1
        if (j < text.length && text[j] == '/') j++
        if (j >= text.length || !text[j].isAsciiLetter()) return false
        while (j < text.length && (text[j].isLetterOrDigit() || text[j] in "_-:.")) j++
        if (j < text.length && !text[j].isWhitespace() && text[j] != '/') return false
        // Complete already? Then it was something else and parseTag has handled it.
        return text.indexOf('>', j) < 0
    }

    private fun startsWithIgnoreCase(text: CharSequence, at: Int, literal: String): Boolean {
        if (at + literal.length > text.length) return false
        for (k in literal.indices) {
            if (text[at + k].lowercaseChar() != literal[k].lowercaseChar()) return false
        }
        return true
    }

    private fun Char.isAsciiLetter(): Boolean = this in 'a'..'z' || this in 'A'..'Z'
}
