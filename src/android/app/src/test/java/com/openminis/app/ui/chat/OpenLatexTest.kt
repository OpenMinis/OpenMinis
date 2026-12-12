package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261114-19] A display formula that is still being streamed is not valid
 * LaTeX yet: an environment without its `\end`, a row cut in the middle, an
 * open brace. KaTeX rejects it and the renderer then shows the source. So an
 * OPEN formula is typeset from [OpenLatex.completed]: what has arrived, cut
 * back to something complete and closed.
 */
class OpenLatexTest {

    private fun c(s: String) = OpenLatex.completed(s)

    @Test
    fun `an open environment shows its complete rows, closed`() {
        val partial = "\\begin{aligned}\nS_1 &= 1 \\\\\nS_2 &= \\sum_{k=1}^{2} k^2 + \\fra"
        assertEquals("\\begin{aligned}\nS_1 &= 1 \\\\\n\\end{aligned}", c(partial))
        // Nothing complete yet: nothing to typeset.
        assertEquals("", c("\\begin{aligned}\nS_1 &= \\sum_{k=1}"))
        assertEquals("", c("\\begin{ali"))
        // Nested: the inner environment opened after the last complete row is dropped with it.
        assertEquals(
            "\\begin{aligned}\na &= 1 \\\\\n\\end{aligned}",
            c("\\begin{aligned}\na &= 1 \\\\\nb &= \\begin{pmatrix} 1 & 2"),
        )
        // A closed environment is left alone.
        val closed = "\\begin{aligned}\na &= 1 \\\\\nb &= 2\n\\end{aligned}"
        assertEquals(closed, c(closed))
    }

    @Test
    fun `a single row is trimmed to what can be typeset`() {
        assertEquals("a^2+b^2", c("a^2+b^2"))
        assertEquals("a^2+b", c("a^2+b^"))
        assertEquals("x", c("x_"))
        assertEquals("a +", c("a + \\alp"))
        assertEquals("a +", c("a + \\"))
        assertEquals("\\frac{1}{2}", c("\\frac{1}{2"))
        assertEquals("\\frac{1}{}", c("\\frac{1}"))
        assertEquals("\\frac{1}{}", c("\\frac{1"))
        assertEquals("\\sqrt{x+1}", c("\\sqrt{x+1"))
        assertEquals("\\left( a + b \\right.", c("\\left( a + b"))
        assertEquals("a \\leftarrow b", c("a \\leftarrow b"))
        assertEquals("", c("   "))
        // Escaped braces are not groups.
        assertEquals("\\{ a", c("\\{ a"))
    }

    @Test
    fun `complete input comes back unchanged`() {
        for (s in listOf(
            "f(x+2)-f(x)=x,\\qquad \\int_0^2 f(x)\\,dx=0.",
            "\\boxed{\\frac{1}{2}}",
            "\\left( \\frac{a}{b} \\right)",
        )) assertEquals(s, c(s))
    }

    @Test
    fun `the parser marks only a formula the text ends in as open`() {
        assertEquals(listOf(true), markdownOpenMathFlagsForTest("\$\$\na^2+b", streaming = true))
        assertEquals(listOf(true), markdownOpenMathFlagsForTest("Given\n\\[\na^2+b", streaming = true))
        assertEquals(listOf(false), markdownOpenMathFlagsForTest("\$\$\na^2+b^2\n\$\$", streaming = true))
        assertEquals(listOf(false), markdownOpenMathFlagsForTest("\\[\na^2\n\\]", streaming = true))
        // A finished reply never has an open formula.
        assertTrue(markdownOpenMathFlagsForTest("\\[\na^2+b", streaming = false).none { it })
        val src = com.openminis.app.ProductionSources.read("ui/chat/StreamingMarkdownText.kt")
        assertEquals(2, Regex("""RenderMathDisplay\((block|child)\.latex, (block|child)\.open\)""").findAll(src).count())
    }
}
