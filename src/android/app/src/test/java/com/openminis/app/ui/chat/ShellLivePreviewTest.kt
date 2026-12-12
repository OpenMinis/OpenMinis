package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FIX-261027-18] The running shell card's bounded window. */
class ShellLivePreviewTest {

    /** What the card used to compute for each line. */
    private fun oldWindow(lines: List<String>): String {
        var current = ""
        for (line in lines) {
            val updated = if (current.isEmpty()) line else "$current\n$line"
            current = updated.lines().takeLast(50).joinToString("\n")
        }
        return current
    }

    @Test
    fun `keeps the last 50 lines like the old window`() {
        val lines = (1..120).map { "line $it" }
        val p = ShellLivePreview()
        lines.forEach(p::add)
        assertEquals(oldWindow(lines), p.text())
    }

    @Test
    fun `carriage returns split lines like the old lines() did`() {
        val lines = listOf("a", "10%\r20%\r30%", "crlf\r", "b")
        val p = ShellLivePreview()
        lines.forEach(p::add)
        assertEquals(oldWindow(lines), p.text())
    }

    @Test
    fun `each line is capped`() {
        val p = ShellLivePreview(maxLines = 50, maxLineChars = 100)
        p.add("z".repeat(10_000))
        assertEquals("z".repeat(100) + ToolTextTail.ELLIPSIS, p.text())
    }

    @Test
    fun `window size is bounded whatever arrives`() {
        val p = ShellLivePreview()
        repeat(500) { p.add("q".repeat(100_000)) }
        assertTrue(p.text().length <= 50 * (ShellLivePreview.MAX_LINE_CHARS + 1) + 49)
    }
}
