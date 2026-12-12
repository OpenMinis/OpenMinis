package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.Callable
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException

/**
 * [FIX-261120-01] OpenMinis/OpenMinis#588: a message with a line that starts
 * with `#` and is not a heading (`#tag`, `#1`, `##`, `#!/bin/sh`) made the
 * block parser read that line for ever. The parse of a finished message cannot
 * be cancelled, so every time the message was shown one more pool thread stayed
 * at 100% CPU until the app was killed.
 *
 * Every parse here runs on its own thread with a deadline: before the fix the
 * `#` cases never returned.
 */
class MarkdownHashLineTerminatesTest {

    /** The block kinds of [text], or null when the parse did not finish in time. */
    private fun kindsOrNull(text: String): List<String>? {
        val pool = Executors.newSingleThreadExecutor { r -> Thread(r, "md-probe").apply { isDaemon = true } }
        val parse = pool.submit(Callable { markdownBlockKindsForTest(text) })
        return try {
            parse.get(5, TimeUnit.SECONDS)
        } catch (_: TimeoutException) {
            null
        } finally {
            pool.shutdownNow()
        }
    }

    private fun kinds(text: String): List<String> = kindsOrNull(text) ?: error("the parse of ${text.take(40)} did not finish")

    @Test fun `a line starting with a hash that is not a heading is paragraph text`() {
        assertEquals(listOf("P:#tag"), kinds("#tag"))
        assertEquals(listOf("P:#1"), kinds("#1"))
        assertEquals(listOf("P:##"), kinds("##"))
        assertEquals(listOf("P:#!/bin/sh"), kinds("#!/bin/sh"))
        assertEquals(listOf("P:#\tTitle"), kinds("#\tTitle"))
        assertEquals(listOf("P:#话题# 今天"), kinds("#话题# 今天"))
        // The reply that reproduced it on a device: all three lines are one paragraph.
        assertEquals(listOf("P:first line\n#tag\nlast line"), kinds("first line\n#tag\nlast line"))
    }

    @Test fun `a real heading is still a heading and still ends the paragraph before it`() {
        assertEquals(listOf("Heading"), kinds("# Title"))
        assertEquals(listOf("Heading"), kinds("#"))
        assertEquals(listOf("Heading"), kinds("### Deep"))
        assertEquals(listOf("P:intro", "Heading", "P:#tag after"), kinds("intro\n## Section\n#tag after"))
        assertTrue(isHeadingLine("# a") && isHeadingLine("#") && isHeadingLine("###### a"))
        assertFalse(isHeadingLine("#a") || isHeadingLine("##") || isHeadingLine("#\ta") || isHeadingLine("a # b"))
    }

    @Test fun `no line makes the parser stop consuming - every block opener, with and without what it needs`() {
        // Each opener the parser has a branch for, alone, glued to text, and
        // spaced: a branch that declines a line must leave it to another one.
        val openers = listOf(
            "#", "##", "######", "#######", ">", ">>", "-", "--", "---", "----", "*", "**", "***", "+", "_", "___",
            "1.", "1)", "12.", "123.", "|", "||", "|-|", "$$", "$", "\\[", "\\]", "```", "~~~", "``", "![", "![a](", "<", "<br>",
            "- [ ]", "- [x]", ":::", "=", "===",
        )
        val shapes = openers.flatMap { o -> listOf(o, o + "x", "$o x", " $o", "\t$o", "$o\t x", o + o) }
        val hung = shapes.filter { kindsOrNull(it) == null }
        assertEquals("inputs that never finish parsing", emptyList<String>(), hung)
        // ...and next to each other, in both orders, inside one message.
        val pairs = openers.flatMap { a -> openers.map { b -> "$a\n$b" } }
        val joined = pairs.joinToString("\n\n")
        assertTrue("the whole set in one message finishes", kindsOrNull(joined) != null)
        val hungPairs = pairs.filterIndexed { i, _ -> i % 7 == 0 }.filter { kindsOrNull(it) == null }
        assertEquals(emptyList<String>(), hungPairs)
    }

    @Test fun `source - the heading branch and the paragraph's stop use one test, and the paragraph always takes a line`() {
        val src = com.openminis.app.ProductionSources.read("ui/chat/StreamingMarkdownText.kt")
        val parser = src.substringAfter("private suspend fun parseMarkdownBlocks(").substringBefore("\nenum class MdTableAlign")
        assertTrue(parser.contains("isHeadingLine(trimmed) -> {"))
        assertTrue(parser.contains("if (t.isEmpty() || isHeadingLine(t) || t.startsWith(\"```\") ||"))
        assertFalse("no second, looser idea of a heading", parser.contains("startsWith(\"#\")"))
        assertTrue(parser.contains("if (paraLines.isEmpty()) {\n                    paraLines.add(lines[i])\n                    i++"))
    }
}
