package com.openminis.app.sandbox

/**
 * [FIX-261027-18] A command's output, kept as its head and tail only.
 *
 * The shell readers used to append everything a command printed to one
 * StringBuilder and hand the whole string on, although
 * [TerminalSanitizer.sanitize] cuts its input down to
 * [TerminalSanitizer.PRE_SANITIZE_MAX_CHARS] first and only ~50k ever reaches
 * the model. A command printing tens of MB (a grep through minified bundles,
 * `yes | head -c 60000000`) therefore grew a char[] of hundreds of MB, doubled
 * it on every growth step and copied it again in toString() - an
 * OutOfMemoryError on a 512 MB heap (1.15 build 37 field crash).
 *
 * This keeps the first and last [maxChars] / 2 characters and the total count,
 * and [toString] returns exactly what
 * `TerminalSanitizer.truncateIfNeeded(<everything appended>, maxChars)` would:
 * the whole text when it fits, otherwise head + the same "omitted" marker +
 * tail. Callers pass the result to [TerminalSanitizer.sanitizeCaptured], which
 * skips the pre-trim this already did, so the tool result is unchanged.
 *
 * Synchronized: a timeout reads it (and appends its notice) from another
 * thread while the reader may still be appending a last chunk.
 */
internal class HeadTailCapture(
    private val maxChars: Int = TerminalSanitizer.PRE_SANITIZE_MAX_CHARS,
) {
    /** The head and tail [TerminalSanitizer.truncateIfNeeded] keeps. */
    private val keepEach = maxChars / 2

    /** Enough tail to rebuild the whole text while it still fits in [maxChars]. */
    private val tailMax = maxChars - keepEach

    private val head = StringBuilder()

    /** The last characters appended; trimmed back to [tailMax] once it doubles. */
    private val tail = StringBuilder()

    /** Every character ever appended. */
    @get:Synchronized
    var length: Long = 0L
        private set

    private var sawNonBlank = false

    fun isEmpty(): Boolean = length == 0L

    fun isNotEmpty(): Boolean = length > 0L

    /** Same answer as `isBlank()` on the whole text. */
    @Synchronized
    fun isBlank(): Boolean = !sawNonBlank

    /** The last character appended, or null when nothing was. */
    @Synchronized
    fun lastOrNull(): Char? = if (tail.isEmpty()) null else tail[tail.length - 1]

    fun append(c: Char): HeadTailCapture = append(c.toString())

    fun append(chars: CharArray, offset: Int, count: Int): HeadTailCapture =
        append(java.nio.CharBuffer.wrap(chars, offset, count))

    @Synchronized
    fun append(text: CharSequence): HeadTailCapture {
        val n = text.length
        if (n == 0) return this
        if (!sawNonBlank) {
            for (i in 0 until n) {
                if (!text[i].isWhitespace()) {
                    sawNonBlank = true
                    break
                }
            }
        }
        if (head.length < keepEach) {
            head.append(text, 0, minOf(n, keepEach - head.length))
        }
        // A chunk longer than the tail only contributes its own end.
        tail.append(text, maxOf(0, n - tailMax), n)
        if (tail.length >= 2 * tailMax) tail.delete(0, tail.length - tailMax)
        length += n
        return this
    }

    /** `TerminalSanitizer.truncateIfNeeded(<everything appended>, maxChars)`. */
    @Synchronized
    override fun toString(): String {
        if (length <= keepEach) return head.toString()
        if (length <= maxChars) {
            // The rest after the head is the last (length - head) characters,
            // all of which the tail still holds.
            val rest = (length - head.length).toInt()
            return head.toString() + tail.substring(tail.length - rest)
        }
        val omitted = length - maxChars
        return "$head\n\n[... $omitted characters omitted ...]\n\n" + tail.substring(tail.length - keepEach)
    }
}
