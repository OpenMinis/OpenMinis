package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * [PAR-261112-02] `$$ … $$` in the middle of a sentence is display math, as on
 * iOS (MinisMarkdownParser: a single-line `$$…$$` is always a formula, shown
 * on its own line). The chat parser only knew `$$` at the start of a line, so
 * the formula showed as its source - and the prose escape rule then ate the
 * backslash of every command in it ("\tag{1}" read "tag{1}").
 */
class MidSentenceDisplayMathTest {

    private fun blocks(md: String) = markdownBlockKindsForTest(md)

    @Test
    fun `display math inside a sentence is its own formula block`() {
        assertEquals(
            listOf("P:The identity", "M:a^2+b^2=c^2 \\tag{1}", "P:holds for right triangles."),
            blocks("The identity \$\$a^2+b^2=c^2 \\tag{1}\$\$ holds for right triangles."),
        )
        assertEquals(listOf("P:So", "M:E=mc^2"), blocks("So \$\$E=mc^2\$\$"))
    }

    @Test
    fun `two formulas in one sentence`() {
        assertEquals(
            listOf("P:From", "M:a=b", "P:and", "M:b=c", "P:we get the result."),
            blocks("From \$\$a=b\$\$ and \$\$b=c\$\$ we get the result."),
        )
    }

    @Test
    fun `not a formula - unclosed, empty, in code, or just dollars`() {
        assertEquals(listOf("P:costs \$\$ a lot"), blocks("costs \$\$ a lot"))
        assertEquals(listOf("P:empty \$\$\$\$ here"), blocks("empty \$\$\$\$ here"))
        assertEquals(listOf("P:use `\$\$x\$\$` for display math"), blocks("use `\$\$x\$\$` for display math"))
        assertEquals(listOf("P:escaped \\\$\\\$x\\\$\\\$ stays"), blocks("escaped \\\$\\\$x\\\$\\\$ stays"))
    }

    @Test
    fun `a line-start formula and a short inline formula are as before`() {
        assertEquals(listOf("M:a+b"), blocks("\$\$a+b\$\$"))
        assertEquals(listOf("P:short \$x_i\$ stays inline"), blocks("short \$x_i\$ stays inline"))
    }

    @Test
    fun `a backslash is dropped only before punctuation`() {
        // CommonMark: only ASCII punctuation can be escaped.
        assertEquals("see \\tag{1} and \\alpha", parseInlineForTest("see \\tag{1} and \\alpha").text)
        assertEquals("C:\\Users\\me", parseInlineForTest("C:\\Users\\me").text)
        assertEquals("*not bold* and _x_ and #", parseInlineForTest("\\*not bold\\* and \\_x\\_ and \\#").text)
        assertEquals("a\\", parseInlineForTest("a\\").text)
    }
}
