package com.openminis.app.service

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261104-11] (#533) Tapping the floating capsule opened the chat the user
 * was already in, not the chat whose task the capsule showed: the title and
 * "1 of 2" came from the focused task slot, the tap target from the tracker's
 * last-writer-wins currentSessionId.
 */
class OverlayTapTargetTest {

    @Test
    fun `the tap opens the chat of the task on screen, not the last writer`() {
        // Task running in A; the user opened B, which wrote currentSessionId.
        assertEquals("A", overlayTapTarget(slotSessionId = "A", currentSessionId = "B"))
    }

    @Test
    fun `a scheduled wait on screen opens its slot's chat`() {
        assertEquals("A", overlayTapTarget(slotSessionId = "A", currentSessionId = "B", waitSessionId = "B"))
    }

    @Test
    fun `with no slot the wait and then the tracker value are fallbacks`() {
        assertEquals("W", overlayTapTarget(slotSessionId = null, currentSessionId = null, waitSessionId = "W"))
        assertEquals("C", overlayTapTarget(slotSessionId = null, currentSessionId = "C", waitSessionId = null))
        assertNull(overlayTapTarget(slotSessionId = null, currentSessionId = null))
    }

    @Test
    fun `all three capsule states take the tap target from the slot`() {
        val src = ProductionSources.read("service/AgentForegroundService.kt")
        val shows = src.split("controller.show(").drop(1).map { it.substringBefore("\n                )") }
        assertEquals(3, shows.size)
        for (call in shows) {
            assertTrue(call, call.contains("targetSessionId = overlayTapTarget(slot?.first?.sessionId,"))
            assertFalse(call, call.contains("targetSessionId = state.currentSessionId"))
        }
    }
}
