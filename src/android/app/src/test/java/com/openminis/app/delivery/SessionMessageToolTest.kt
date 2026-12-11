package com.openminis.app.delivery

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-message-summary] Character budgets are counted in code points, not UTF-16
 * units: an emoji must cost one character, and a 300-character excerpt must
 * never split one in half.
 */
class SessionMessageToolTest {

    @Test
    fun `limits match the tool contract`() {
        assertEquals(8192, SessionMessageTool.DIRECT_MAX_CODE_POINTS)
        assertEquals(300, SessionMessageTool.SUMMARY_SOFT_MAX_CODE_POINTS)
        assertEquals(500, SessionMessageTool.SUMMARY_HARD_MAX_CODE_POINTS)
    }

    @Test
    fun `emoji counts as one code point`() {
        assertEquals(3, SessionMessageTool.codePointCount("a😀b"))
        assertEquals(4, "a😀b".length)
    }

    @Test
    fun `takeCodePoints never splits a surrogate pair`() {
        val text = "😀😀😀"
        val taken = SessionMessageTool.takeCodePoints(text, 2)
        assertEquals("😀😀", taken)
        assertEquals(2, SessionMessageTool.codePointCount(taken))
    }

    @Test
    fun `short text passes through unchanged`() {
        assertTrue(SessionMessageTool.codePointCount("hello") <= 300)
        assertEquals("hello", SessionMessageTool.takeCodePoints("hello", 300))
    }
}
