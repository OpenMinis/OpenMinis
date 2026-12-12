package com.openminis.app.network

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** [PAR-261101-21] What the wait lines say. Record only. */
class StreamTraceRulesTest {

    @Test fun theShadowNamesTheLimitsAWaitPassed() {
        assertEquals("-", HeadTimeoutShadow.wouldHit(59_999))
        assertEquals("60", HeadTimeoutShadow.wouldHit(60_000))
        assertEquals("60,90,120", HeadTimeoutShadow.wouldHit(150_000))
        assertEquals("60,90,120,180", HeadTimeoutShadow.wouldHit(600_000))
    }

    @Test fun aWaitLineComesEveryFifteenSecondsForTenMinutes() {
        assertFalse(StreamTraceWait.isDue(0, 0))
        assertFalse(StreamTraceWait.isDue(14, 0))
        assertTrue(StreamTraceWait.isDue(15, 0))
        assertTrue(StreamTraceWait.isDue(600, 39))
        assertFalse(StreamTraceWait.isDue(615, 40))
    }

    @Test fun nothingOutsideTheTraceReadsItsVerdicts() {
        val readers = File("src/main/java").walkTopDown()
            .filter { it.extension == "kt" && it.name != "StreamTrace.kt" }
            .filter { it.readText().contains("HeadTimeoutShadow") }
            .toList()
        assertEquals(emptyList<File>(), readers)
    }
}
