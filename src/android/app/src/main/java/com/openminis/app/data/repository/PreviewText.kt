package com.openminis.app.data.repository

import com.openminis.app.ui.markdown.InlineHtmlTags
import com.openminis.app.util.ReusedRegex
import java.util.concurrent.atomic.AtomicInteger

/**
 * [PERF-261107-01] The session list's one-line preview of a message: internal
 * envelopes, inline HTML and markdown markers out, whitespace folded, the first
 * [LENGTH] characters kept.
 *
 * Why this is not just a chain of `replace(Regex(...))` over the whole text
 * any more: it runs every time a message is stored, on every live tool-call
 * preview and for every message of a restore. The old chain built 11 Regex
 * objects per call and ran each over the WHOLE reply; on Android each run is a
 * java.util.regex.Matcher holding a native ICU copy of its input until a GC,
 * one small Scudo mapping each, and a long session ran the process out of
 * memory mappings (vm.max_map_count, GH #426 / #518 / #453 - the same family
 * as FIX-261104-06). An 80K-character reply cost up to 18 such copies of
 * itself per preview.
 *
 * Now:
 *  - the patterns are constants behind [ReusedRegex] (one Matcher per thread);
 *  - the envelopes (InternalTags) are stripped from the whole text, but only
 *    when a literal pre-check finds one, so a reply without them builds no
 *    Matcher at all;
 *  - the markdown chain runs on a HEAD of the text, cut where the result is
 *    provably the same as for the whole text (see [headPreview]); when no
 *    such cut gives [LENGTH] characters, the head grows, and at worst the
 *    whole text is cleaned exactly as before.
 *
 * The output is identical to the old chain for every input;
 * PreviewTextEquivalenceTest keeps a copy of it as the oracle.
 */
internal object PreviewText {

    const val LENGTH = 100

    /** The first head is about this long (up to twice it); each retry is 4x. */
    private const val FIRST_BUDGET = 1024

    // The old chain's patterns, in its order. None can match a letter except
    // through the bracket classes of LINK / IMAGE - [headPreview] relies on it.
    private val NEWLINES = ReusedRegex("[\r\n]+")
    private val HEADING = ReusedRegex("#{1,6}\\s")
    private val EMPHASIS = ReusedRegex("\\*{1,3}|_{1,3}")
    private val STRIKE = ReusedRegex("~~")
    private val CODE_TICKS = ReusedRegex("`{1,3}")
    private val BULLET = ReusedRegex("^\\s*[-*+]\\s", setOf(RegexOption.MULTILINE))
    private val ORDERED = ReusedRegex("^\\s*\\d+\\.\\s", setOf(RegexOption.MULTILINE))
    private val QUOTE = ReusedRegex("^>\\s?", setOf(RegexOption.MULTILINE))
    private val LINK = ReusedRegex("\\[([^]]+)]\\([^)]+\\)")
    private val IMAGE = ReusedRegex("!\\[([^]]*)]\\([^)]+\\)")
    private val SPACES = ReusedRegex("\\s{2,}")

    /** Longest input the markdown chain has run on, for tests. */
    val longestChainInput = AtomicInteger()

    fun clean(raw: String): String {
        val text = InternalTags.stripForPreview(raw)
        // InlineHtmlTags.stripForPreview returns its input when it holds
        // neither; then any cut of the text is a cut of its output.
        val inlineIdentity = text.indexOf('<') < 0 && text.indexOf('&') < 0
        var budget = FIRST_BUDGET
        while (budget * 2 < text.length) {
            headPreview(text, budget, inlineIdentity)?.let { return it }
            budget *= 4
        }
        val whole = if (inlineIdentity) text else InlineHtmlTags.stripForPreview(text)
        return chain(whole, strict = false)!!.trim().take(LENGTH)
    }

    /**
     * The preview from a head of [text], or null when no head of about
     * [budget] characters is provably enough.
     *
     * 1. InlineHtmlTags.stripForPreview works line by line, its state flowing
     *    only forward, and never reads past a line's end to decide that line
     *    (every look-ahead is bounded by it). So for a head that ends right
     *    before a newline, its output is a prefix of the whole text's.
     * 2. Cut that output T between two letters, at c. No pattern of the chain
     *    can match a letter except the bracket classes of LINK / IMAGE, so no
     *    other match can straddle c, and each step's output for T[0, c) is a
     *    prefix of its output for T (`^` cannot fire at c: a letter precedes
     *    it). The `\s`/`\d` of either engine (JVM or ICU) never match a letter.
     * 3. LINK / IMAGE: an attempt at a `[` is decided by the first `]` after
     *    it, the character after that, and - after `](` - the first `)`. When
     *    all of those lie inside the head for every `[` ([bracketsSettled]),
     *    each attempt ends the same way for the head and for the whole text.
     *    Earlier steps never add or remove a bracket, but they can make `]`
     *    and `(` adjacent, so this is checked on each step's own input.
     * 4. Then the whole text's preview starts with the head's, which ends in a
     *    letter (no trailing trim); [LENGTH] characters of it are the answer.
     */
    private fun headPreview(text: String, budget: Int, inlineIdentity: Boolean): String? {
        val end = minOf(text.length, budget * 2)
        val t = if (inlineIdentity) {
            text.substring(0, end)
        } else {
            val nl = text.indexOf('\n', budget)
            if (nl < 0 || nl >= end) return null
            InlineHtmlTags.stripForPreview(text.substring(0, nl))
        }
        val c = cutPoint(t)
        if (c <= 0) return null
        val out = chain(t.substring(0, c), strict = true) ?: return null
        val kept = out.trimStart()
        return if (kept.length >= LENGTH) kept.take(LENGTH) else null
    }

    /**
     * The last index c of [t] with letters on both sides (c < t.length, so the
     * character after the cut is known), preferring one where the raw text's
     * brackets are already settled; 0 when there is none.
     */
    private fun cutPoint(t: String): Int {
        val settledUpTo = settledPrefixes(t)
        var fallback = 0
        for (c in t.length - 1 downTo 1) {
            if (!t[c - 1].isLetter() || !t[c].isLetter()) continue
            if (settledUpTo[c]) return c
            if (fallback == 0) fallback = c
        }
        return fallback
    }

    /**
     * settled[p]: every `[` in t[0, p) is decided inside t[0, p) - a cheap
     * guess at where [bracketsSettled] will hold, so the head is cut before an
     * open link rather than retried at 4x.
     */
    private fun settledPrefixes(t: String): BooleanArray {
        val n = t.length
        val nextClose = IntArray(n + 1) { Int.MAX_VALUE }
        val nextParen = IntArray(n + 1) { Int.MAX_VALUE }
        for (i in n - 1 downTo 0) {
            nextClose[i] = if (t[i] == ']') i else nextClose[i + 1]
            nextParen[i] = if (t[i] == ')') i else nextParen[i + 1]
        }
        val settled = BooleanArray(n + 1)
        var need = 0
        for (p in 0..n) {
            settled[p] = need <= p
            if (p == n) break
            if (t[p] == '[') need = maxOf(need, decidedBy(t, p, nextClose, nextParen))
        }
        return settled
    }

    /** Length of the prefix that decides a link attempt at the `[` at [i]. */
    private fun decidedBy(t: String, i: Int, nextClose: IntArray, nextParen: IntArray): Int {
        val j = nextClose[i + 1]
        if (j == Int.MAX_VALUE || j + 1 >= t.length) return Int.MAX_VALUE
        if (t[j + 1] != '(') return j + 2
        val k = if (j + 2 <= t.length) nextParen[j + 2] else Int.MAX_VALUE
        return if (k == Int.MAX_VALUE) Int.MAX_VALUE else k + 1
    }

    /** True when every `[` of [s] is decided inside [s] (see [headPreview] 3). */
    private fun bracketsSettled(s: String): Boolean {
        var close = -1
        var i = s.indexOf('[')
        while (i >= 0) {
            if (close <= i) {
                close = s.indexOf(']', i + 1)
                if (close < 0 || close + 1 >= s.length) return false
                if (s[close + 1] == '(' && s.indexOf(')', close + 2) < 0) return false
            }
            i = s.indexOf('[', i + 1)
        }
        return true
    }

    /**
     * The old chain, up to and excluding its trim. With [strict], null when a
     * link or image attempt is not decided inside [s].
     */
    private fun chain(s: String, strict: Boolean): String? {
        longestChainInput.accumulateAndGet(s.length, ::maxOf)
        var x = NEWLINES.replaceAll(s, " ")       // newlines → space
        x = HEADING.replaceAll(x, "")             // headings: ## Title → Title
        x = EMPHASIS.replaceAll(x, "")            // bold/italic markers
        x = STRIKE.replaceAll(x, "")              // strikethrough
        x = CODE_TICKS.replaceAll(x, "")          // inline/fenced code markers
        x = BULLET.replaceAll(x, "")              // list bullets
        x = ORDERED.replaceAll(x, "")             // ordered list
        x = QUOTE.replaceAll(x, "")               // blockquote
        if (strict && !bracketsSettled(x)) return null
        x = LINK.replaceAll(x, "$1")              // [text](url) → text
        if (strict && !bracketsSettled(x)) return null
        x = IMAGE.replaceAll(x, "$1")             // ![alt](url) → alt
        return SPACES.replaceAll(x, " ")          // collapse whitespace
    }
}
