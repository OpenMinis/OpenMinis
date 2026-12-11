package com.openminis.app.ui.chat.summary

import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * [T-message-summary] Opening the inbox lands on the message last read, and
 * falls back to the newest when that id is gone (cleared, restored, or
 * arrived from another device).
 */
class SummaryReadAnchorTest {

    @Test
    fun `saved id is used while it still exists`() {
        assertEquals(
            1,
            SummaryReadAnchor.targetIndex(listOf("a", "b", "c"), "b"),
        )
    }

    @Test
    fun `missing id falls back to the newest message`() {
        assertEquals(
            2,
            SummaryReadAnchor.targetIndex(listOf("a", "b", "c"), "gone"),
        )
    }

    @Test
    fun `no saved id falls back to the newest message`() {
        assertEquals(2, SummaryReadAnchor.targetIndex(listOf("a", "b", "c"), null))
    }

    @Test
    fun `empty inbox has no target`() {
        assertEquals(-1, SummaryReadAnchor.targetIndex(emptyList(), "a"))
    }
}
