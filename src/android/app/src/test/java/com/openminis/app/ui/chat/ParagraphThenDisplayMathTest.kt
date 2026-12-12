package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261114-14] A display formula that follows a sentence with NO blank
 * line in between (`\[ … \]` or `$$ … $$` opening the next line) is its own
 * formula block. The paragraph loop did not stop at such a line, so the
 * formula's lines were folded into the paragraph and shown as text, with the
 * prose escape rule eating `\[`, `\,` and `\\` (user report, 1.16-beta.5:
 * "[", "begin{aligned}", "int_0^2f(x),dx").
 */
class ParagraphThenDisplayMathTest {

    private fun blocks(md: String) = markdownBlockKindsForTest(md)

    /** The report's message, as the model wrote it. */
    private val reported = """
        已知
        \[
        f(x+2)-f(x)=x,\qquad \int_0^2 f(x)\,dx=0.
        \]
        将目标积分拆开：
        \[
        \begin{aligned}
        \int_1^3 f(x)\,dx
        &= \int_1^2 f(x)\,dx + \int_2^3 f(x)\,dx \\
        &= \boxed{\frac{1}{2}}.
        \end{aligned}
        \]
    """.trimIndent()

    private val aligned = "\\begin{aligned}\n\\int_1^3 f(x)\\,dx\n&= \\int_1^2 f(x)\\,dx + \\int_2^3 f(x)\\,dx \\\\\n&= \\boxed{\\frac{1}{2}}.\n\\end{aligned}"

    @Test
    fun `the reported message - two sentences, two formulas, no backslash lost`() {
        assertEquals(
            listOf(
                "P:已知",
                "M:f(x+2)-f(x)=x,\\qquad \\int_0^2 f(x)\\,dx=0.",
                "P:将目标积分拆开：",
                "M:$aligned",
            ),
            blocks(reported),
        )
    }

    @Test
    fun `a sentence then a multi-line dollar block`() {
        assertEquals(
            listOf("P:Given", "M:a^2+b^2=c^2", "P:it follows."),
            blocks("Given\n\$\$\na^2+b^2=c^2\n\$\$\nit follows."),
        )
        // The opener may carry the first row.
        assertEquals(
            listOf("P:Given", "M:a = b \\\\\nb = c"),
            blocks("Given\n\$\$a = b \\\\\nb = c\n\$\$"),
        )
    }

    @Test
    fun `a sentence then a one-line formula on the next line`() {
        assertEquals(listOf("P:Given", "M:E=mc^2", "P:so it holds."), blocks("Given\n\\[ E=mc^2 \\]\nso it holds."))
        assertEquals(listOf("P:Given", "M:E=mc^2", "P:so it holds."), blocks("Given\n\$\$E=mc^2\$\$\nso it holds."))
        // Text after the closer on the same line is kept.
        assertEquals(listOf("P:Given", "M:x^2=1", "P:hence the claim."), blocks("Given\n\\[ x^2=1 \\] hence the claim."))
    }

    @Test
    fun `a formula row that looks like a list item or a heading stays in the formula`() {
        assertEquals(
            listOf("P:Expand", "M:a\n- b\n+ c\n# d"),
            blocks("Expand\n\\[\na\n- b\n+ c\n# d\n\\]"),
        )
    }

    @Test
    fun `inside a quote and inside a list item`() {
        val quote = markdownBlockTreeForTest("> 已知\n> \\[\n> x^2 = 1\n> \\]\n> 所以")
        assertEquals(listOf("BlockQuote[P:已知, M:x^2 = 1, P:所以]"), quote)

        val bullet = markdownBlockTreeForTest("- 已知\n  \\[\n  \\int_0^2 f(x)\\,dx=0\n  \\]\n  所以\n- next")
        assertEquals(listOf("UnorderedList[P:已知, M:\\int_0^2 f(x)\\,dx=0, P:所以 | P:next]"), bullet)

        val numbered = markdownBlockTreeForTest("1. Given\n   \$\$\n   a^2+b^2=c^2\n   \$\$\n2. next")
        assertEquals(listOf("OrderedList[P:Given, M:a^2+b^2=c^2 | P:next]"), numbered)
    }

    @Test
    fun `not a formula - no closer before the paragraph ends, code, or escaped brackets`() {
        // A stray opener followed by a paragraph break does not take the rest of the message.
        assertEquals(
            listOf("P:Type\n\\[ to open display math.", "P:Next paragraph.", "M:x"),
            blocks("Type\n\\[ to open display math.\n\nNext paragraph.\n\n\\[ x \\]"),
        )
        assertEquals(
            listOf("P:Type\n\$\$\nto open display math.", "P:Next paragraph."),
            blocks("Type\n\$\$\nto open display math.\n\nNext paragraph."),
        )
        // A fence is never looked past.
        assertEquals(
            listOf("P:Type\n\\[ like this:", "CodeBlock"),
            blocks("Type\n\\[ like this:\n```\n\\]\n```"),
        )
        // Inline code and CommonMark's escaped brackets are prose.
        assertEquals(listOf("P:Use `\\[ x^2 \\]` for display math."), blocks("Use `\\[ x^2 \\]` for display math."))
        assertEquals(listOf("P:See \\[1\\] and \\[TODO\\] below."), blocks("See \\[1\\] and \\[TODO\\] below."))
        assertEquals("See [1] and [TODO] below.", parseInlineForTest("See \\[1\\] and \\[TODO\\] below.").text)
    }

    @Test
    fun `what already worked is unchanged`() {
        assertEquals(listOf("P:已知", "M:x=1"), blocks("已知\n\n\\[\nx=1\n\\]"))
        assertEquals(listOf("M:a+b"), blocks("\$\$a+b\$\$"))
        assertEquals(listOf("P:So", "M:E=mc^2"), blocks("So \$\$E=mc^2\$\$"))
        assertEquals(listOf("P:short \\(x_i\\) and \$y\$ stay inline"), blocks("short \\(x_i\\) and \$y\$ stay inline"))
        assertEquals(listOf("P:costs \$\$ a lot"), blocks("costs \$\$ a lot"))
        assertEquals(listOf("P:line one\nline two"), blocks("line one\nline two"))
    }

    @Test
    fun `while streaming, the formula after a sentence never shows as prose`() {
        // Every prefix of the reported message, one character at a time.
        val ticks = markdownStreamKindsForTest(reported, step = 1)
        val firstOpen = reported.indexOf("\\[") + 2
        for ((k, kinds) in ticks.withIndex()) {
            val shown = k + 1
            if (shown < firstOpen) continue
            assertEquals("after $shown chars: $kinds", "P:已知", kinds.first())
            assertTrue(
                "formula text shown as prose after $shown chars: $kinds",
                kinds.none { it.startsWith("P:") && (it.contains("\\[") || it.contains("f(x") || it.contains("\\begin") || it.contains("\\int")) },
            )
        }
        assertEquals(blocks(reported), ticks.last())
    }
}
