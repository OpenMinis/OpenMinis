package com.openminis.app.speech

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-tts-paragraph-pipeline] Recognising the blocks that are never
 * spoken. Both the sanitizer (which drops them) and the splitter (which must
 * never cut into one) ask this, so a wrong answer here is either a tool call
 * read aloud or half of one.
 */
class SpeechBlocksTest {

    private fun blockEnd(text: String, at: Int = text.indexOf('<').takeIf { it >= 0 } ?: 0) =
        SpeechBlocks.blockEnd(text, at)

    // -- tags --

    @Test
    fun `tags are parsed with their attributes and kind`() {
        val open = SpeechBlocks.parseTag("<tool_call>", 0)!!
        assertEquals("tool_call", open.name)
        assertEquals(11, open.end)
        assertFalse(open.closing)

        val withAttrs = SpeechBlocks.parseTag("<invoke name=\"read_file\" skip='a>b'>", 0)!!
        assertEquals("invoke", withAttrs.name)
        assertEquals(withAttrs.end, "<invoke name=\"read_file\" skip='a>b'>".length)

        assertTrue(SpeechBlocks.parseTag("</think>", 0)!!.closing)
        assertTrue(SpeechBlocks.parseTag("<system-reminder/>", 0)!!.selfClosing)
        assertEquals("antml:invoke", SpeechBlocks.parseTag("<antml:invoke>", 0)!!.name)
    }

    @Test
    fun `prose that merely looks like a tag is not one`() {
        assertNull("a comparison", SpeechBlocks.parseTag("3<5", 1))
        assertNull("a bare angle bracket", SpeechBlocks.parseTag("a < b", 2))
        assertNull("still streaming: no closing angle bracket", SpeechBlocks.parseTag("<div class=\"x", 0))
        assertNull("a nested bracket is not an attribute", SpeechBlocks.parseTag("<a <b>", 0))
    }

    // -- blocks --

    @Test
    fun `a fenced block ends at its closing fence`() {
        val text = "before```kotlin\nval x = 1\n```after"
        assertEquals(text.indexOf("after"), blockEnd(text, text.indexOf("```")))
    }

    @Test
    fun `an unclosed block is reported as such`() {
        assertEquals(SpeechBlocks.UNCLOSED, blockEnd("before```kotlin\nval x = 1", 6))
        assertEquals(SpeechBlocks.UNCLOSED, blockEnd("<!-- never closed"))
        assertEquals(SpeechBlocks.UNCLOSED, blockEnd("\$\$x = 1"))
        assertEquals(SpeechBlocks.UNCLOSED, blockEnd("<think>\nstill thinking"))
    }

    @Test
    fun `a non-body tag takes its content with it`() {
        val text = "a<tool_call>\n{\"name\": \"shell_execute\"}\n</tool_call>b"
        assertEquals(text.length - 1, blockEnd(text, 1))
        // Attributes on the opener, and a different tag nested inside, both tolerated.
        val xml = "x<function_calls><invoke name=\"f\"><parameter name=\"p\">v</parameter></invoke></function_calls>y"
        assertEquals(xml.length - 1, blockEnd(xml, 1))
        // Case does not matter; the block ends with its closing tag.
        assertEquals("</Think>".let { "<THINK>a".length + it.length }, blockEnd("<THINK>a</Think>"))
    }

    @Test
    fun `a closer on its own and a self-closing tag carry no content`() {
        assertEquals(8, blockEnd("</think> rest"))
        assertEquals("<system-reminder/>".length, blockEnd("<system-reminder/> rest"))
    }

    @Test
    fun `ordinary html is not a non-body block`() {
        assertEquals(-1, blockEnd("<details><summary>x</summary></details>"))
        assertEquals(-1, blockEnd("a<br>b"))
        // …nor is a tag a reply explains, when it is not on the non-body list.
        assertEquals(-1, blockEnd("<quote>text</quote>"))
    }

    @Test
    fun `comments and display math are blocks`() {
        val comment = "a<!-- hidden -->b"
        assertEquals(comment.length - 1, blockEnd(comment, 1))
        val math = "a\$\$x^2\$\$b"
        assertEquals(math.length - 1, blockEnd(math, 1))
        assertEquals(-1, blockEnd("costs \$5", 6))
    }

    // -- inline code --

    @Test
    fun `an inline code span ends at the matching run on the same line`() {
        val text = "use `git status` now"
        assertEquals(text.indexOf(" now"), SpeechBlocks.inlineCodeEnd(text, text.indexOf('`')))
        val doubles = "a ``x ` y`` b"
        assertEquals(doubles.indexOf(" b"), SpeechBlocks.inlineCodeEnd(doubles, 2))
    }

    @Test
    fun `an inline span does not cross a line and is not a fence`() {
        assertEquals(SpeechBlocks.UNCLOSED, SpeechBlocks.inlineCodeEnd("a `b\nc` d", 2))
        assertEquals(-1, SpeechBlocks.inlineCodeEnd("```\ncode\n```", 0))
        assertEquals(-1, SpeechBlocks.inlineCodeEnd("no backticks", 0))
    }

    // -- what an unclosed tag means --

    @Test
    fun `only a tag can sit mid-line`() {
        assertTrue(SpeechBlocks.startsInline("answer: <think> more", 8, 0))
        assertFalse("a tag opening the text owns what follows", SpeechBlocks.startsInline("  <think> more", 2, 0))
        assertFalse("on its own line, under prose", SpeechBlocks.startsInline("prose\n<think> more", 6, 6))
        assertFalse("a fence always owns what follows", SpeechBlocks.startsInline("prose ```code", 6, 0))
        assertFalse("a comment always does", SpeechBlocks.startsInline("prose <!-- c", 6, 0))
    }
}
