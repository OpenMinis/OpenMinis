package com.openminis.app.service

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261114-43] OpenMinis#575, replayed from the reporter's logcat
 * (OnePlus PHB110, Android 16, 1.16-beta.5 build 43):
 *
 *     34.250 Presence cleared: 658aeaea-...       <- Back, the chat is left
 *     34.255 service stopped
 *     35.730 window stopped                       <- the app is in the background
 *     36.102 Presence set: __new__65a45a17-...    <- startForegroundService() sent
 *     36.112 Presence cleared: __new__65a45a17-...
 *     36.115 "service stopped"                    <- Context.stopService(), no instance yet
 *     36.138 Service created                      <- 23 ms after the stop
 *     36.139 start #1 answered with nothing to run
 *     36.145 ForegroundServiceDidNotStartInTimeException
 *
 * The order that crashed: the system accepted a start, the stop reached it
 * before the app had created the instance, and the instance's own
 * startForeground() came after the system had decided to bring it down.
 *
 * The production [SessionActivityTracker] and its [FgsStartGate] run here
 * against a model of the system's rule ([FakeSystem]) and of the service's
 * start handling ([FakeService]).
 */
class FgsStopBeforeInstanceCreatedTest {

    /** The system's side: one "foreground required" mark per service. */
    private class FakeSystem {
        var lastStartId = 0
        var fgRequired = false
        var running = false
        var crashed = false
        var startsAccepted = 0
        val inFlight = ArrayDeque<Int>()

        fun startForegroundService(): Boolean {
            if (!running) { running = true; lastStartId = 0 }
            lastStartId++
            fgRequired = true
            inFlight.addLast(lastStartId)
            startsAccepted++
            return true
        }

        fun startForeground() { fgRequired = false }

        /** Bringing a service down while it still owes startForeground() is the crash. */
        private fun bringDown() {
            if (fgRequired) crashed = true
            fgRequired = false
            running = false
            inFlight.clear()
        }

        /** Context.stopService(): no start id, no check - what build 43 called. */
        fun stopService() { if (running) bringDown() }

        fun stopSelfResult(startId: Int): Boolean {
            if (!running || startId != lastStartId) return false
            bringDown()
            return true
        }
    }

    /** AgentForegroundService, reduced to its start/stop protocol. */
    private class FakeService(private val system: FakeSystem) : FgsStartGate.Driver {
        var created = false
        var answeredStartId = 0
        var promoted = false
        var instancesCreated = 0

        override fun dispatchStart(): Boolean = system.startForegroundService()
        override fun isLivePromoted(): Boolean = created && promoted
        override fun hasLive(): Boolean = created
        override fun refreshLive() = Unit
        override fun stopLiveIfNoStartInFlight(): Boolean {
            if (!created || answeredStartId == 0) return false
            val stopped = system.stopSelfResult(answeredStartId)
            if (stopped) { created = false; promoted = false; answeredStartId = 0 }
            return stopped
        }

        /** The main thread gets to the starts the system queued: onCreate, then onStartCommand. */
        fun deliverAll() {
            while (true) {
                val startId = system.inFlight.removeFirstOrNull() ?: return
                if (!created) {
                    created = true
                    instancesCreated++
                    answeredStartId = 0
                    promoted = false
                    system.startForeground() // onCreate promotes first thing
                }
                val nothingToRun = !SessionActivityTracker.shouldRunServiceNow()
                system.startForeground()
                promoted = !nothingToRun
                answeredStartId = startId
                SessionActivityTracker.onServiceStartAnswered(serviceWantsStop = nothingToRun)
            }
        }
    }

    private val system = FakeSystem()
    private val service = FakeService(system)

    /** Virtual main-thread clock: (due time, block). */
    private val timers = mutableListOf<Pair<Long, () -> Unit>>()
    private var now = 0L
    private var savedScheduler: ((Long, () -> Unit) -> Unit)? = null
    private var pendingBefore = 0

    private fun advanceTo(t: Long) {
        now = t
        val due = timers.filter { it.first <= t }
        timers.removeAll(due)
        due.forEach { it.second() }
    }

    @Before
    fun setUp() {
        savedScheduler = SessionActivityTracker.presenceStartScheduler
        SessionActivityTracker.serviceDriver = service
        SessionActivityTracker.presenceStartScheduler = { delayMs, block -> timers.add((now + delayMs) to block) }
        // The tracker is one object for the whole test JVM.
        SessionActivityTracker.clearPresence()
        SessionActivityTracker.activeSessions.value.toList().forEach { SessionActivityTracker.setInactive(it) }
        SessionActivityTracker.setScheduledSessions(emptySet())
        SessionActivityTracker.setOverlayCompletionPending(false)
        pendingBefore = SessionActivityTracker.pendingServiceStarts
    }

    @After
    fun tearDown() {
        SessionActivityTracker.clearPresence()
        service.deliverAll()
        SessionActivityTracker.resetServiceDriverForTest()
        savedScheduler?.let { SessionActivityTracker.presenceStartScheduler = it }
    }

    private val chat = "658aeaea-0000-4000-8000-000000000000"
    private val draft = "__new__65a45a17-0000-4000-8000-000000000000"

    /** The chat the user was in before the trace starts: service up and in the foreground. */
    private fun chatOpenAndServiceRunning() {
        advanceTo(-60_000)
        SessionActivityTracker.setPresent(chat)
        advanceTo(-59_000)
        service.deliverAll()
        assertTrue(system.running)
        assertTrue(service.promoted)
    }

    @Test
    fun `the reported timeline sends no start for the draft id and nothing crashes`() {
        chatOpenAndServiceRunning()
        advanceTo(250)
        SessionActivityTracker.setAbsent(chat)
        assertFalse("leaving the chat stops the answered service", system.running)
        val startsBefore = system.startsAccepted
        val instancesBefore = service.instancesCreated

        advanceTo(2_102)
        SessionActivityTracker.setPresent(draft)
        assertEquals("the start waits out the flicker", startsBefore, system.startsAccepted)
        advanceTo(2_112)
        SessionActivityTracker.setAbsent(draft)
        advanceTo(2_115)
        assertFalse("nothing is marked foreground-required", system.fgRequired)
        advanceTo(2_138)
        service.deliverAll()
        advanceTo(10_000)

        assertEquals("a service was started for presence that lasted 10 ms", startsBefore, system.startsAccepted)
        assertEquals("no instance was created 23 ms after the stop", instancesBefore, service.instancesCreated)
        assertFalse(system.crashed)
        assertFalse(system.running)
        assertEquals(pendingBefore, SessionActivityTracker.pendingServiceStarts)
        assertFalse(SessionActivityTracker.serviceStopDeferred)
    }

    @Test
    fun `the same order with the start already accepted - the stop waits for the instance`() {
        // Presence for the draft id outlives the wait (a main thread stalled
        // for longer than it), so the start does go out. It is then cleared
        // before the app has created the instance: build 43's fatal order.
        chatOpenAndServiceRunning()
        advanceTo(250)
        SessionActivityTracker.setAbsent(chat)
        val startsBefore = system.startsAccepted

        advanceTo(2_102)
        SessionActivityTracker.setPresent(draft)
        advanceTo(2_102 + SessionActivityTracker.PRESENCE_START_DEBOUNCE_MS)
        assertEquals("startForegroundService() sent", startsBefore + 1, system.startsAccepted)
        assertTrue(system.fgRequired)
        assertFalse("no instance exists yet", service.created)

        SessionActivityTracker.setAbsent(draft) // "Presence cleared", instance still not created
        assertTrue("the stop did not reach the system", system.running)
        assertFalse(system.crashed)
        assertTrue(SessionActivityTracker.serviceStopDeferred)

        service.deliverAll() // "Service created" 23 ms later, start #1 has nothing to run
        assertFalse("the system brought the service down while it owed startForeground()", system.crashed)
        assertFalse("the service stopped itself after answering", system.running)
        assertEquals(pendingBefore, SessionActivityTracker.pendingServiceStarts)
        assertFalse(SessionActivityTracker.serviceStopDeferred)
    }

    @Test
    fun `build 43's shape crashes in this model - the replay is not vacuous`() {
        // What build 43 did: start on presence at once, Context.stopService()
        // on clear, with no instance created in between.
        system.startForegroundService()
        system.stopService()
        assertTrue(system.crashed)
    }

    @Test
    fun `a draft id is treated like any chat once the user stays in it`() {
        advanceTo(0)
        SessionActivityTracker.setPresent(draft)
        advanceTo(SessionActivityTracker.PRESENCE_START_DEBOUNCE_MS)
        service.deliverAll()
        assertTrue("a draft the user is composing in still protects the process", system.running)
        assertTrue(service.promoted)
        SessionActivityTracker.setAbsent(draft)
        assertFalse(system.running)
        assertFalse(system.crashed)
    }
}
