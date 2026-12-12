package com.openminis.app.debug

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261101-10] debug.llmRequests keeps every body whole, so a long agent
 * request still shows its tools. Memory is bounded across the ring (T302).
 */
class LLMRequestRingTest {

    @Test fun nothingIsDroppedInsideBothLimits() {
        assertEquals(0, LLMRequestLog.oldestToDrop(listOf(10, 10), maxEntries = 2, maxChars = 20))
    }

    @Test fun entryLimitDropsTheOldest() {
        assertEquals(1, LLMRequestLog.oldestToDrop(listOf(1, 1, 1), maxEntries = 2, maxChars = 100))
    }

    @Test fun charLimitDropsOldestUntilTheRingFits() {
        assertEquals(2, LLMRequestLog.oldestToDrop(listOf(60, 30, 30, 30), maxEntries = 9, maxChars = 70))
    }

    @Test fun newestEntryStaysWhateverItsSize() {
        assertEquals(2, LLMRequestLog.oldestToDrop(listOf(5, 5, 500), maxEntries = 9, maxChars = 100))
        assertEquals(0, LLMRequestLog.oldestToDrop(listOf(500), maxEntries = 9, maxChars = 100))
    }

    @Test fun entryLimitAndCharLimitCombine() {
        assertEquals(2, LLMRequestLog.oldestToDrop(listOf(1, 80, 80), maxEntries = 2, maxChars = 100))
    }

    @Test fun smallBodyIsServedParsedAndLargeBodyAsText() {
        assertTrue(LLMRequestLog.bodyForJSON("""{"tools":[]}""") is JSONObject)
        assertEquals("not json", LLMRequestLog.bodyForJSON("not json"))
        val large = """{"a":"${"x".repeat(1024 * 1024)}"}"""
        assertEquals(large, LLMRequestLog.bodyForJSON(large))
    }
}
