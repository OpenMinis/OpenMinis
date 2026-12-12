package com.openminis.app.ui.terminal.emulator

import org.junit.Assert.assertEquals
import org.junit.Test

/** [PAR-261101-07] An OSC payload is UTF-8, port of iOS aa61606fe. */
class AnsiParserOscUtf8Test {

    private fun osc(text: String, terminator: ByteArray = byteArrayOf(0x07)): List<ParsedAction.OscDispatch> {
        val bytes = byteArrayOf(0x1B) + "]$text".toByteArray(Charsets.UTF_8) + terminator
        val out = mutableListOf<ParsedAction.OscDispatch>()
        AnsiParser().feed(bytes, bytes.size) { if (it is ParsedAction.OscDispatch) out += it }
        return out
    }

    @Test
    fun `CJK and emoji survive`() {
        val got = osc("0;日本語 🙂 minis").single()
        assertEquals(0, got.command)
        assertEquals("日本語 🙂 minis", got.payload)
    }

    @Test
    fun `plain ASCII is unchanged, with BEL or ST`() {
        assertEquals("title", osc("2;title").single().payload)
        assertEquals("title", osc("2;title", byteArrayOf(0x1B, 0x5C)).single().payload)
    }

    @Test
    fun `a broken sequence does not stop the payload`() {
        val bytes = byteArrayOf(0x1B, 0x5D, 0x30, 0x3B, 0x61, 0xE6.toByte(), 0x62, 0x07)
        val out = mutableListOf<String>()
        AnsiParser().feed(bytes, bytes.size) { if (it is ParsedAction.OscDispatch) out += it.payload }
        assertEquals("a�b", out.single())
    }

    @Test
    fun `the buffer is empty for the next sequence`() {
        val p = AnsiParser()
        val out = mutableListOf<String>()
        for (t in listOf("0;一", "0;二")) {
            val bytes = byteArrayOf(0x1B) + "]$t".toByteArray(Charsets.UTF_8) + byteArrayOf(0x07)
            p.feed(bytes, bytes.size) { if (it is ParsedAction.OscDispatch) out += it.payload }
        }
        assertEquals(listOf("一", "二"), out)
    }
}
