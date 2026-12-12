package com.openminis.app.sandbox

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FIX-261027-18] Line splitting for the live preview, bounded per line. */
class ShellLineFeederTest {

    private fun feed(chunks: List<String>, max: Int = ShellLineFeeder.MAX_LINE_CHARS, dropCr: Boolean = false, flush: Boolean = false): List<String> {
        val out = mutableListOf<String>()
        val f = ShellLineFeeder(max, dropCr) { out += it }
        chunks.forEach { f.feed(it) }
        if (flush) f.flush()
        return out
    }

    @Test
    fun `complete lines across chunk boundaries, partial line held`() {
        assertEquals(listOf("ab", "", "cd"), feed(listOf("a", "b\n", "\ncd\nef")))
    }

    @Test
    fun `flush delivers the unfinished line`() {
        assertEquals(listOf("x", "tail"), feed(listOf("x\ntail"), flush = true))
        assertEquals(listOf("x"), feed(listOf("x\n"), flush = true))
    }

    @Test
    fun `carriage returns are kept unless dropped`() {
        assertEquals(listOf("a\r"), feed(listOf("a\r\n")))
        assertEquals(listOf("a", "b"), feed(listOf("a\r\nb\r"), dropCr = true, flush = true))
    }

    @Test
    fun `a long line is cut and annotated with what was left out`() {
        val out = feed(listOf("x".repeat(25), "y".repeat(5) + "\nnext\n"), max = 10)
        assertEquals("x".repeat(10) + ShellLineFeeder.TRUNCATION_NOTE + "20 more characters]", out[0])
        assertEquals("next", out[1])
    }

    @Test
    fun `a 40-million-character line costs one pass and one bounded line`() {
        // The 1.15 build 37 crash: one line of ~28M+ characters.
        val chunk = "a".repeat(8192)
        val total = 40_000_000 / chunk.length * chunk.length
        val out = mutableListOf<String>()
        val f = ShellLineFeeder { out += it }
        val started = System.nanoTime()
        repeat(total / chunk.length) { f.feed(chunk) }
        f.feed("\n")
        val ms = (System.nanoTime() - started) / 1_000_000
        assertEquals(1, out.size)
        assertTrue(out[0].startsWith("a".repeat(ShellLineFeeder.MAX_LINE_CHARS) + ShellLineFeeder.TRUNCATION_NOTE))
        assertTrue(out[0].endsWith("${total - ShellLineFeeder.MAX_LINE_CHARS} more characters]"))
        // The old indexOf-from-0 scan took tens of seconds here.
        assertTrue("took ${ms}ms", ms < 5_000)
    }

    @Test
    fun `a flood of short lines is delivered line by line`() {
        // `yes | head -c 2000000`.
        val out = mutableListOf<String>()
        val f = ShellLineFeeder { out += it }
        val chunk = "y\n".repeat(4096)
        repeat(2_000_000 / chunk.length) { f.feed(chunk) }
        assertEquals(2_000_000 / chunk.length * 4096, out.size)
        assertTrue(out.all { it == "y" })
    }
}
