package com.openminis.app.ui.chat

import androidx.compose.ui.unit.sp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261111-04] Found on the Pixel 4a while checking PAR-261111-03 item 5
 * (KaTeX draws \href's text): "see $\href{https://example.com}{x+y}$ here"
 * was cut out of its sentence and drawn as a centred display block, with the
 * sentence split around it. The paragraph split promotes an inline formula
 * longer than 30 characters to a display block (T208-4), and it counted the
 * link target, which KaTeX never draws: the drawn part here is "x+y".
 * With that fixed it still sat on a line of its own, because the inline
 * slot is sized from the same source length (estimateInlineMathSize).
 */
class HrefInlineMathWidthTest {

    @Test fun `a link target does not count toward the inline width`() {
        assertFalse(looksLikeWideMath("\\href{https://example.com}{x+y}"))
        assertFalse(looksLikeWideMath("\\href{https://example.com/a/very/long/path?q=1}{\\text{link}}"))
        assertFalse(looksLikeWideMath("\\href {https://example.com} {a+b}"))
    }

    @Test fun `what is drawn still decides`() {
        // The drawn text itself is long.
        assertTrue(looksLikeWideMath("\\href{https://e.com}{a + b + c + d + e + f + g + h + i + j}"))
        // \url draws its whole argument, so it keeps counting.
        assertTrue(looksLikeWideMath("\\url{https://example.com/a/very/long/path}"))
        // Unchanged for formulas without links.
        assertTrue(looksLikeWideMath("a + b + c + d + e + f + g + h + i + j + k"))
        assertTrue(looksLikeWideMath("\\frac{a}{b}"))
        assertFalse(looksLikeWideMath("x+y"))
    }

    @Test fun `the inline slot is sized from the drawn text too`() {
        val linked = estimateInlineMathSize("\\href{https://example.com/a/long/path}{x+y}", 16.sp)
        val plain = estimateInlineMathSize("\\href{}{x+y}", 16.sp)
        assertEquals("the target adds no width", plain, linked)
        assertTrue("about 'x+y' wide, not a whole line", linked.first.value < 16f * 6)
    }
}
