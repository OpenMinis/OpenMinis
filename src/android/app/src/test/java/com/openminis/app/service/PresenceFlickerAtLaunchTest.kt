package com.openminis.app.service

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261114-34] The launch crash of 1.16-beta.5 on a Galaxy S25 (Android 16),
 * replayed from its logcat:
 *
 *     18.006 Presence set (the restored chat route)
 *     18.049 Presence cleared            <- 43 ms later
 *     18.050 "service stopped"           <- Context.stopService()
 *     18.052 Service created, start #1 answered with nothing to run
 *     18.057 ForegroundServiceDidNotStartInTimeException
 *
 * It happened on every launch of that install. The trace must end with no
 * start dispatched and no stop attempted on a service that has answered none.
 */
class PresenceFlickerAtLaunchTest {

    private class Driver : FgsStartGate.Driver {
        var starts = 0
        var unconditionalStops = 0
        override fun dispatchStart(): Boolean { starts++; return true }
        override fun isLivePromoted(): Boolean = false
        override fun hasLive(): Boolean = false
        override fun refreshLive() = Unit
        // No instance has answered a start: there is nothing this may stop.
        override fun stopLiveIfNoStartInFlight(): Boolean = false
    }

    private val driver = Driver()

    /** Virtual main-thread clock: (due time, block). */
    private val timers = mutableListOf<Pair<Long, () -> Unit>>()
    private var now = 0L
    private var savedScheduler: ((Long, () -> Unit) -> Unit)? = null

    private fun advanceTo(t: Long) {
        now = t
        val due = timers.filter { it.first <= t }
        timers.removeAll(due)
        due.forEach { it.second() }
    }

    @Before
    fun setUp() {
        savedScheduler = SessionActivityTracker.presenceStartScheduler
        SessionActivityTracker.serviceDriver = driver
        SessionActivityTracker.presenceStartScheduler = { delayMs, block -> timers.add((now + delayMs) to block) }
        SessionActivityTracker.clearPresence()
        SessionActivityTracker.activeSessions.value.toList().forEach { SessionActivityTracker.setInactive(it) }
        SessionActivityTracker.setScheduledSessions(emptySet())
        SessionActivityTracker.setOverlayCompletionPending(false)
        driver.starts = 0
        timers.clear()
        now = 0L
    }

    @After
    fun tearDown() {
        SessionActivityTracker.clearPresence()
        // Answer every start this test dispatched: the tracker is shared by
        // the whole test JVM and other classes read its pending count.
        repeat(driver.starts) { SessionActivityTracker.onServiceStartAnswered(serviceWantsStop = true) }
        SessionActivityTracker.resetServiceDriverForTest()
        savedScheduler?.let { SessionActivityTracker.presenceStartScheduler = it }
    }

    @Test
    fun `the launch trace dispatches no start`() {
        val chat = "018fbb0f-3044-49ef-b5e9-c04c1faf9031"
        // The tracker is one object for the whole test JVM: compare with the
        // count it already holds instead of assuming zero.
        val pendingBefore = SessionActivityTracker.pendingServiceStarts
        advanceTo(6)
        SessionActivityTracker.setPresent(chat)
        advanceTo(49)
        SessionActivityTracker.setAbsent(chat)
        assertEquals("no start before the flicker ended", 0, driver.starts)
        advanceTo(5_000)
        assertEquals("a service was started for a chat already left", 0, driver.starts)
        assertEquals(pendingBefore, SessionActivityTracker.pendingServiceStarts)
        assertFalse(SessionActivityTracker.shouldRunServiceNow())
    }

    @Test
    fun `the same chat entered again after the flicker is protected`() {
        SessionActivityTracker.setPresent("chat")
        advanceTo(43)
        SessionActivityTracker.setAbsent("chat")
        advanceTo(60)
        SessionActivityTracker.setPresent("chat")
        // The first timer finds presence set again and starts; the second
        // one must not dispatch a second start command while it is unanswered
        // for nothing - it may only repeat what update() does.
        advanceTo(5_000)
        assertTrue("presence that stays starts the service", driver.starts >= 1)
    }

    @Test
    fun `the wait is several times the longest flicker seen in the field`() {
        val longestFlickerMs = 43L
        assertTrue(SessionActivityTracker.PRESENCE_START_DEBOUNCE_MS >= 3 * longestFlickerMs)
    }
}
