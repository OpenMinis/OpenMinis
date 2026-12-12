package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * A `$$` display formula that is still being written (the reply is streaming
 * and the closing `$$` has not arrived) shows as a formula from its first
 * row, instead of as text that jumps to a formula when it closes. Only while
 * streaming, and only when the text ENDS inside the formula: a stream that
 * ends with the `$$` still open goes back to plain text, and a stray `$$`
 * never takes the paragraphs after it (issue #117 stays fixed).
 */
class StreamingOpenDollarMathTest {

    private fun frozen(md: String) = markdownBlockTreeForTest(md)
    private fun stream(md: String) = markdownStreamKindsForTest(md, step = 1)

    /** No tick from [from] characters on shows formula source as prose. */
    private fun assertNeverProse(md: String, from: Int, vararg source: String) {
        for ((k, kinds) in stream(md).withIndex()) {
            val shown = k + 1
            if (shown < from) continue
            assertTrue(
                "formula source shown as prose after $shown chars: $kinds",
                kinds.none { kind -> kind.startsWith("P:") && source.any { kind.contains(it) } },
            )
        }
    }

    @Test
    fun `a block formula is a formula from its first row, character by character`() {
        val md = "\$\$\na^2+b^2=c^2\n\$\$\nSo it holds."
        assertNeverProse(md, from = 2, "\$\$", "a^2")
        val ticks = stream(md)
        assertEquals(listOf("M:"), ticks[1])
        assertEquals(listOf("M:a^2+b"), ticks["\$\$\na^2+b".length - 1])
        assertEquals(frozen(md), ticks.last())
        assertEquals(listOf("M:a^2+b^2=c^2", "P:So it holds."), ticks.last())
    }

    @Test
    fun `after a sentence, with no blank line`() {
        val md = "Given\n\$\$\n\\int_0^2 f(x)\\,dx = 0\n\$\$\nit follows."
        assertNeverProse(md, from = "Given\n\$\$".length, "\$\$", "\\int", "f(x)")
        val ticks = stream(md)
        assertEquals(listOf("P:Given", "M:\\int_0^2"), ticks["Given\n\$\$\n\\int_0^2".length - 1])
        assertEquals(frozen(md), ticks.last())
    }

    @Test
    fun `a one-line formula being typed`() {
        val md = "\$\$E=mc^2\$\$"
        val ticks = stream(md)
        for (k in 1 until ticks.size) assertTrue("after ${k + 1} chars: ${ticks[k]}", ticks[k].single().startsWith("M:"))
        assertEquals(listOf("M:E=mc"), ticks["\$\$E=mc".length - 1])
        assertEquals(listOf("M:E=mc^2"), ticks.last())
    }

    @Test
    fun `inside a quote that is still being written`() {
        assertEquals(listOf("BlockQuote[P:Given, M:x^2]"), stream("> Given\n> \$\$\n> x^2").last())
        // A quote that already ended is not the end of the text.
        assertEquals(
            listOf("BlockQuote[P:Given\n\$\$\nx^2]", "P:after"),
            stream("> Given\n> \$\$\n> x^2\nafter").last(),
        )
    }

    @Test
    fun `a stream that ends with the formula still open goes back to text`() {
        val md = "Type\n\$\$\nto open display math"
        val live = stream(md).last()
        assertEquals(listOf("P:Type", "M:to open display math"), live)
        val ended = markdownStreamKindsForTest(md, step = 1, endStream = true).last()
        assertEquals(listOf("P:Type\n\$\$\nto open display math"), ended)
        assertEquals(frozen(md), ended)
        // History never sees the open form.
        assertEquals(listOf("P:\$\$", "P:x = 1"), frozen("\$\$\nx = 1"))
    }

    @Test
    fun `a stray opener never takes what follows it`() {
        // A paragraph break after the opener: it was never a formula.
        val md = "Type\n\$\$\nto open display math.\n\nNext paragraph.\n\n- item"
        val ticks = stream(md)
        assertEquals(frozen(md), ticks.last())
        assertEquals("P:Type\n\$\$\nto open display math.", ticks.last().first())
        assertEquals("P:Next paragraph.", ticks.last()[1])
        // From the blank line on, the opener is text again on every tick.
        val brk = md.indexOf("\n\n") + 2
        for (k in brk - 1 until ticks.size) {
            assertTrue("after ${k + 1} chars: ${ticks[k]}", ticks[k].none { it.startsWith("M:") })
        }
        // A fence is never looked past (issue #117).
        val fenced = "\$\$\n```\nprice = \$\$5\n```"
        assertTrue(stream(fenced).drop("\$\$\n`".length - 1 + 2).all { t -> t.none { it.startsWith("M:") } })
        assertEquals(frozen(fenced), stream(fenced).last())
        // Dollars inside a sentence are not an opener.
        assertEquals(listOf("P:costs \$\$ a lot"), stream("costs \$\$ a lot").last())
    }

    @Test
    fun `an open formula is not handed to the frozen render`() {
        assertTrue(markdownStreamHasOpenMathForTest("Given\n\$\$\nx^2"))
        assertFalse(markdownStreamHasOpenMathForTest("Given\n\$\$\nx^2\n\$\$"))
        assertFalse(markdownStreamHasOpenMathForTest("Given\n\nplain"))
        val src = ProductionSources.read("ui/chat/StreamingMarkdownText.kt")
        // The live parse is cached for the freeze edge - except when it holds
        // a formula that only streaming may show.
        assertTrue(src.contains("if (parseState.liveOpenDisplayMath) {"))
        // The whole-message body parses again when streaming ends.
        assertTrue(src.contains("LaunchedEffect(displayContent, isStreaming) {"))
        assertTrue(src.contains("parseMarkdownIncremental(displayContent, parseState, streaming = isStreaming)"))
    }
}
