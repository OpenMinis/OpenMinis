package com.openminis.app.sandbox

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.random.Random

/**
 * [FIX-261027-18] HeadTailCapture must return exactly
 * `TerminalSanitizer.truncateIfNeeded(everything, PRE_SANITIZE_MAX_CHARS)`, so
 * that the shell's tool result after `sanitizeCaptured` is the same string the
 * old full-buffer path produced with `sanitize`.
 */
class HeadTailCaptureTest {

    private val limit = TerminalSanitizer.PRE_SANITIZE_MAX_CHARS

    /** Feeds [full] in reader-sized chunks of varying length. */
    private fun capture(full: String, seed: Int = 1, maxChars: Int = limit): HeadTailCapture {
        val cap = HeadTailCapture(maxChars)
        val rnd = Random(seed)
        var i = 0
        while (i < full.length) {
            val n = minOf(full.length - i, 1 + rnd.nextInt(9000))
            if (rnd.nextBoolean()) cap.append(full.substring(i, i + n))
            else cap.append(full.toCharArray(), i, n)
            i += n
        }
        return cap
    }

    private fun assertEquivalent(full: String, seed: Int = 1) {
        val cap = capture(full, seed)
        val expected = TerminalSanitizer.truncateIfNeeded(full, limit)
        assertEquals("length ${full.length}", expected, cap.toString())
        assertEquals(full.length.toLong(), cap.length)
        assertEquals(full.isBlank(), cap.isBlank())
        assertEquals(full.lastOrNull(), cap.lastOrNull())
        // The full pipeline the coordinators run.
        assertEquals(
            TerminalSanitizer.truncateIfNeeded(TerminalSanitizer.sanitize(full)),
            TerminalSanitizer.truncateIfNeeded(TerminalSanitizer.sanitizeCaptured(cap.toString())),
        )
    }

    /** Terminal-ish text: CRLF, ANSI colour, CR progress, CJK, emoji, tabs, NUL. */
    private fun mixed(length: Int, seed: Int): String {
        val pieces = listOf(
            "plain ascii line\n", "crlf line\r\n", "\u001B[31mred\u001B[0m ", "50%\r100%\n",
            "中文輸出測試，", "🙂👍🏽", "\t", "\u0000", "null", "\n\n\n", "x".repeat(300),
        )
        val rnd = Random(seed)
        val sb = StringBuilder()
        while (sb.length < length) sb.append(pieces[rnd.nextInt(pieces.size)])
        return sb.substring(0, length)
    }

    @Test
    fun `empty capture is empty`() {
        val cap = HeadTailCapture()
        assertEquals("", cap.toString())
        assertTrue(cap.isEmpty())
        assertTrue(cap.isBlank())
        assertNull(cap.lastOrNull())
    }

    @Test
    fun `short output is kept whole`() {
        assertEquivalent("hello\nworld\n")
        assertEquivalent(mixed(10_000, 2))
    }

    @Test
    fun `sizes around the head and the limit match truncateIfNeeded`() {
        for (len in listOf(limit / 2 - 1, limit / 2, limit / 2 + 1, limit - 1, limit, limit + 1, limit + 2, 2 * limit, 3 * limit + 7)) {
            assertEquivalent(mixed(len, len), seed = len)
        }
    }

    @Test
    fun `large mixed output matches truncateIfNeeded`() {
        for (seed in 1..3) assertEquivalent(mixed(1_300_000 + seed * 37, seed), seed)
    }

    @Test
    fun `a surrogate pair cut at the head or tail edge is cut the same way`() {
        // Put emoji exactly across the head end and the tail start.
        val keep = limit / 2
        val full = "a".repeat(keep - 1) + "🙂" + "b".repeat(500_000) + "🙂" + "c".repeat(keep - 1)
        assertEquivalent(full)
    }

    @Test
    fun `one huge append keeps only its own tail`() {
        val full = mixed(5_000_000, 9)
        val cap = HeadTailCapture()
        cap.append(full)
        assertEquals(TerminalSanitizer.truncateIfNeeded(full, limit), cap.toString())
    }

    @Test
    fun `blank output stays blank however long`() {
        val full = " \n\t\r\n".repeat(200_000)
        assertEquivalent(full)
        assertTrue(capture(full).isBlank())
        assertFalse(capture(full + "x").isBlank())
    }

    @Test
    fun `a notice appended at the end matches the old partial plus notice`() {
        val partial = mixed(900_000, 4)
        val notice = "[Command timed out after 30s]"
        val cap = capture(partial)
        cap.append("\n$notice")
        assertEquals(TerminalSanitizer.truncateIfNeeded("$partial\n$notice", limit), cap.toString())
        // And sanitize of the old string equals sanitizeCaptured of the new one.
        assertEquals(
            TerminalSanitizer.sanitize("$partial\n$notice"),
            TerminalSanitizer.sanitizeCaptured(cap.toString()),
        )
    }

    @Test
    fun `odd and tiny limits match truncateIfNeeded`() {
        for (maxChars in listOf(0, 1, 2, 3, 7, 101)) {
            for (len in 0..250 step 7) {
                val full = mixed(len, len + maxChars)
                assertEquals(
                    "max=$maxChars len=$len",
                    TerminalSanitizer.truncateIfNeeded(full, maxChars),
                    capture(full, seed = len, maxChars = maxChars).toString(),
                )
            }
        }
    }

    @Test
    fun `memory stays bounded for a 60 MB stream`() {
        // `yes | head -c 60000000`: the capture holds about 2x its limit at most.
        val cap = HeadTailCapture()
        val chunk = "y\n".repeat(4096)
        repeat(60_000_000 / chunk.length) { cap.append(chunk) }
        val text = cap.toString()
        assertTrue(text.length < limit + 100)
        assertEquals((60_000_000 / chunk.length) * chunk.length.toLong(), cap.length)
        assertTrue(text.contains("characters omitted"))
    }
}
