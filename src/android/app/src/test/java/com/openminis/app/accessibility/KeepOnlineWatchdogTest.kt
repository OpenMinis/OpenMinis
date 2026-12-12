package com.openminis.app.accessibility

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class KeepOnlineWatchdogTest {

    private val state = MutableStateFlow(A11yServiceState.ON)
    private val unlocked = MutableStateFlow(true)
    private val switchOn = MutableStateFlow(true)
    private var allowed = true
    private var repairs = 0

    private fun TestScope.watching(repairTakesMs: Long = 0, body: suspend () -> Unit) {
        val job = launch {
            KeepOnlineWatchdog(state, unlocked, switchOn, { allowed }) {
                repairs++
                kotlinx.coroutines.delay(repairTakesMs)
            }.watch()
        }
        runCurrent()
        kotlinx.coroutines.runBlocking { body() }
        job.cancel()
    }

    private fun TestScope.pass(ms: Long) {
        advanceTimeBy(ms)
        runCurrent()
    }

    @Test
    fun `a healthy service is left alone`() = runTest {
        watching { pass(60_000) }
        assertEquals(0, repairs)
    }

    @Test
    fun `a stuck service waits out the grace period, then gets one repair`() = runTest {
        watching {
            state.value = A11yServiceState.ENABLED_NOT_RUNNING
            pass(KeepOnlineWatchdog.GRACE_MS - 1)
            assertEquals(0, repairs)
            pass(2)
            assertEquals(1, repairs)
        }
    }

    @Test
    fun `a service that reconnects during the grace period is not touched`() = runTest {
        watching {
            state.value = A11yServiceState.ENABLED_NOT_RUNNING
            pass(1_000)
            state.value = A11yServiceState.ON
            pass(60_000)
        }
        assertEquals(0, repairs)
    }

    @Test
    fun `nothing happens before the first unlock, and the unlock starts it`() = runTest {
        unlocked.value = false
        watching {
            state.value = A11yServiceState.OFF
            pass(60_000)
            assertEquals(0, repairs)
            unlocked.value = true
            pass(KeepOnlineWatchdog.GRACE_MS + 1)
            assertEquals(1, repairs)
        }
    }

    @Test
    fun `a forbidden repair does not run, and nothing retries on a timer`() = runTest {
        allowed = false
        watching {
            state.value = A11yServiceState.OFF
            pass(24 * 60 * 60_000L)
        }
        assertEquals(0, repairs)
    }

    @Test
    fun `turning the switch on acts on a service already stuck`() = runTest {
        switchOn.value = false
        state.value = A11yServiceState.ENABLED_NOT_RUNNING
        watching {
            pass(60_000)
            assertEquals(0, repairs)
            switchOn.value = true
            pass(KeepOnlineWatchdog.GRACE_MS + 1)
            assertEquals(1, repairs)
        }
    }

    @Test
    fun `the repair's own state changes do not start a second one meanwhile`() = runTest {
        watching(repairTakesMs = 20_000) {
            state.value = A11yServiceState.ENABLED_NOT_RUNNING
            pass(KeepOnlineWatchdog.GRACE_MS + 1)
            state.value = A11yServiceState.OFF
            pass(1_000)
            state.value = A11yServiceState.ON
            pass(60_000)
        }
        assertEquals(1, repairs)
    }

    // ── Limits ───────────────────────────────────────────────────────────

    private val window = AutoRepairLimit.WINDOW_MS

    @Test
    fun `a failure blocks for ten minutes`() {
        assertEquals(10 * 60_000L, window)
        assertEquals(1_000 + window, AutoRepairLimit.blockedUntil(1_000, 0, succeeded = false))
    }

    @Test
    fun `one success costs nothing, a second inside the window blocks`() {
        val now = 100 * window
        assertEquals(0L, AutoRepairLimit.blockedUntil(now, lastRunAtMs = 0, succeeded = true))
        assertEquals(now + window, AutoRepairLimit.blockedUntil(now, now - 1, succeeded = true))
    }

    @Test
    fun `a block ends on time and a clock moved back cannot extend it`() {
        assertTrue(AutoRepairLimit.isBlocked(nowMs = 5, blockedUntilMs = 6))
        assertFalse(AutoRepairLimit.isBlocked(nowMs = 6, blockedUntilMs = 6))
        assertFalse(AutoRepairLimit.isBlocked(nowMs = 0, blockedUntilMs = window + 1))
    }

    @Test
    fun `each condition alone stops an unattended repair`() {
        val ok = { w: Boolean, e: Boolean, u: Boolean, s: Boolean, b: Boolean ->
            AccessibilityKeepOnline.autoRepairPermitted(w, e, u, s, b)
        }
        assertTrue(ok(true, true, false, false, false))
        assertFalse("no switch or permission", ok(false, true, false, false, false))
        assertFalse("never enabled", ok(true, false, false, false, false))
        assertFalse("the user turned it off", ok(true, true, true, false, false))
        assertFalse("safe mode", ok(true, true, false, true, false))
        assertFalse("rate limited", ok(true, true, false, false, true))
    }
}
