package com.openminis.app.sandbox

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** [PERF-261210-03] The completion monitor's poll backs off for long commands. */
class FreshStatusPollTest {

    @Test
    fun `a command's first two seconds are polled at the fast rate`() {
        assertEquals(25L, FreshProcessShell.statusPollMs(0))
        assertEquals(25L, FreshProcessShell.statusPollMs(1_999))
    }

    @Test
    fun `after that the poll is ten times slower`() {
        assertEquals(250L, FreshProcessShell.statusPollMs(2_000))
        assertEquals(250L, FreshProcessShell.statusPollMs(6 * 60_000L))
    }

    @Test
    fun `the wait for the status file uses the back-off, the settle loop does not`() {
        val src = File("src/main/java/com/openminis/app/sandbox/FreshProcessShell.kt").readText()
        val monitor = src.substringAfter("val monitor = ").substringBefore("val exitCode = ")
        val waitLoop = monitor.substringBefore("val seenAt")
        val settleLoop = monitor.substringAfter("val seenAt")
        assertTrue(waitLoop.contains("delay(statusPollMs("))
        // Once the command has exited the quiet window is 10s of ms: keep 25 ms.
        assertTrue(settleLoop.contains("delay(STATUS_POLL_MS)"))
    }
}
