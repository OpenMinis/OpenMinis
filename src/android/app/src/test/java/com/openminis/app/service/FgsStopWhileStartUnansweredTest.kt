package com.openminis.app.service

import com.openminis.app.ProductionSources
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261113-12] The agent foreground service is never stopped while a start
 * the system accepted is still unanswered.
 *
 * Field crash (realme RMX3852, Android 16, 1.16 beta.3 and beta.5, 2-4 a day):
 * ForegroundServiceDidNotStartInTimeException 1-10 ms after the service's
 * onDestroy, every time after an earlier start had been answered. The tracker
 * refreshed the notification with startForegroundService() and, a moment
 * later, stopped the service with Context.stopService(): the system had marked
 * the service "foreground required" for the refresh, and stopping it in that
 * state is an immediate crash.
 *
 * [FakeSystem] models the part of the system's rule that matters; [FakeService]
 * mirrors AgentForegroundService.onStartCommand. The gate under test is the
 * production [FgsStartGate].
 */
class FgsStopWhileStartUnansweredTest {

    /** The system's side: one "foreground required" mark per service. */
    private class FakeSystem {
        var lastStartId = 0
        var fgRequired = false
        var running = false
        var crashed = false
        var refuseStarts = false
        var throwOnStart = false
        var startsAccepted = 0
        val inFlight = ArrayDeque<Int>()

        @Synchronized fun startForegroundService(): Boolean {
            if (throwOnStart) throw SecurityException("not allowed")
            if (refuseStarts) return false
            if (!running) { running = true; lastStartId = 0 }
            lastStartId++
            fgRequired = true
            inFlight.addLast(lastStartId)
            startsAccepted++
            return true
        }

        @Synchronized fun startForeground() { fgRequired = false }

        /** Bringing a service down while it still owes startForeground() is the crash. */
        private fun bringDown() {
            if (fgRequired) crashed = true
            fgRequired = false
            running = false
            inFlight.clear()
        }

        /** Context.stopService() and stopSelf(): no start id, no check. */
        @Synchronized fun stopUnconditionally() { if (running) bringDown() }

        @Synchronized fun stopSelfResult(startId: Int): Boolean {
            if (!running || startId != lastStartId) return false
            bringDown()
            return true
        }

        @Synchronized fun nextDelivery(): Int? = inFlight.removeFirstOrNull()
    }

    /** AgentForegroundService, reduced to its start/stop protocol. */
    private class FakeService(private val system: FakeSystem) : FgsStartGate.Driver {
        @Volatile var live = false
        @Volatile var answeredStartId = 0
        @Volatile var promoted = false
        var refreshes = 0
        lateinit var gate: FgsStartGate
        var shouldRun: () -> Boolean = { true }

        override fun dispatchStart(): Boolean = system.startForegroundService()
        override fun isLivePromoted(): Boolean = live && promoted
        override fun hasLive(): Boolean = live
        override fun refreshLive() { refreshes++ }
        override fun stopLiveIfNoStartInFlight(): Boolean {
            if (!live || answeredStartId == 0) return false
            val stopped = system.stopSelfResult(answeredStartId)
            if (stopped) { live = false; promoted = false; answeredStartId = 0 }
            return stopped
        }

        /** Deliver the oldest start on its way, as the main thread would. */
        fun deliverOne(): Boolean {
            val startId = system.nextDelivery() ?: return false
            if (!live) { live = true; answeredStartId = 0; promoted = false }
            val nothingToRun = !shouldRun()
            system.startForeground()
            promoted = !nothingToRun
            answeredStartId = startId
            gate.onStartAnswered(serviceWantsStop = nothingToRun, shouldRun = shouldRun)
            return true
        }

        fun deliverAll() { while (deliverOne()) Unit }
    }

    private fun rig(): Triple<FakeSystem, FakeService, FgsStartGate> {
        val system = FakeSystem()
        val service = FakeService(system)
        val gate = FgsStartGate(service)
        service.gate = gate
        return Triple(system, service, gate)
    }

    // (a) a stop requested while a start is unanswered

    @Test
    fun `the old shape crashes - a refresh start followed by stopService`() {
        val (system, service, gate) = rig()
        gate.start { true }
        service.deliverAll()
        system.startForegroundService() // the notification refresh
        system.stopUnconditionally() // Context.stopService()
        assertTrue("proves the model reproduces the field crash", system.crashed)
    }

    @Test
    fun `a stop with a cold start unanswered is deferred, then carried out by the service`() {
        val (system, service, gate) = rig()
        var wanted = true
        service.shouldRun = { wanted }
        assertEquals(FgsStartGate.Outcome.STARTED, gate.start { wanted })
        wanted = false
        assertEquals(FgsStartGate.Outcome.DEFERRED, gate.stop())
        assertTrue(gate.stopDeferred)
        assertTrue("nothing was stopped under the unanswered start", system.running)
        service.deliverAll()
        assertFalse(system.crashed)
        assertFalse("the service stopped itself after answering", system.running)
        assertEquals(0, gate.pendingStarts)
        assertFalse(gate.stopDeferred)
    }

    @Test
    fun `a stop that lands while the service is answering is carried out right after`() {
        // The start passed its "nothing to run?" check with work still there;
        // the stop is decided before the service records the answer.
        val (system, service, gate) = rig()
        var wanted = true
        gate.start { wanted }
        service.shouldRun = { true } // what the service saw when the start arrived
        val startId = system.nextDelivery()!!
        service.live = true
        system.startForeground()
        wanted = false
        assertEquals(FgsStartGate.Outcome.DEFERRED, gate.stop())
        service.promoted = true
        service.answeredStartId = startId
        assertTrue(gate.onStartAnswered(serviceWantsStop = false) { wanted })
        assertFalse(system.running)
        assertFalse(system.crashed)
    }

    @Test
    fun `a stop with no start on its way stops at once`() {
        val (system, service, gate) = rig()
        gate.start { true }
        service.deliverAll()
        assertEquals(FgsStartGate.Outcome.STOPPED, gate.stop())
        assertFalse(system.running)
        assertFalse(system.crashed)
        assertFalse(gate.stopDeferred)
    }

    @Test
    fun `a deferred stop is dropped when the service is needed again`() {
        val (system, service, gate) = rig()
        var wanted = true
        service.shouldRun = { wanted }
        gate.start { wanted }
        wanted = false
        gate.stop()
        wanted = true // e.g. a new turn began before the start was answered
        service.deliverAll()
        assertTrue("still needed: must keep running", system.running)
        assertFalse(gate.stopDeferred)
        assertFalse(system.crashed)
    }

    @Test
    fun `a stop with no service and no start is nothing to do`() {
        val (system, _, gate) = rig()
        assertEquals(FgsStartGate.Outcome.NOTHING_TO_STOP, gate.stop())
        assertFalse(gate.stopDeferred)
        assertFalse(system.crashed)
    }

    // GH#329 must still hold: no start after the stop was decided.

    @Test
    fun `a start or update after the stop was decided is skipped`() {
        val (system, service, gate) = rig()
        gate.start { true }
        service.deliverAll()
        gate.stop()
        assertEquals(FgsStartGate.Outcome.SKIPPED, gate.update { false })
        assertEquals(FgsStartGate.Outcome.SKIPPED, gate.start { false })
        assertEquals(1, system.startsAccepted)
    }

    @Test
    fun `a service stopped and needed again is started again`() {
        val (system, service, gate) = rig()
        gate.start { true }
        service.deliverAll()
        gate.stop()
        assertEquals(FgsStartGate.Outcome.STARTED, gate.update { true })
        service.deliverAll()
        assertTrue(system.running)
        assertFalse(system.crashed)
    }

    // (c) the count is rolled back when the system does not take the start

    @Test
    fun `a refused start does not stay counted`() {
        val (system, _, gate) = rig()
        system.refuseStarts = true
        assertEquals(FgsStartGate.Outcome.REFUSED, gate.start { true })
        assertEquals(0, gate.pendingStarts)
        // A leaked count would defer this for a start that never arrives.
        assertEquals(FgsStartGate.Outcome.NOTHING_TO_STOP, gate.stop())
    }

    @Test
    fun `a start that throws does not stay counted`() {
        val (system, _, gate) = rig()
        system.throwOnStart = true
        assertTrue(runCatching { gate.start { true } }.isFailure)
        assertEquals(0, gate.pendingStarts)
        assertTrue(runCatching { gate.startUnconditionally { system.startForegroundService() } }.isFailure)
        assertEquals(0, gate.pendingStarts)
        system.throwOnStart = false
        system.refuseStarts = true
        assertFalse(gate.startUnconditionally { system.startForegroundService() })
        assertEquals(0, gate.pendingStarts)
    }

    @Test
    fun `the count follows accepted starts and never goes below zero`() {
        val (system, service, gate) = rig()
        gate.start { true }
        assertEquals(1, gate.pendingStarts)
        gate.update { true } // not promoted yet: a second start
        assertEquals(2, gate.pendingStarts)
        service.deliverAll()
        assertEquals(0, gate.pendingStarts)
        // A start the gate did not dispatch (START_STICKY revival, the Stop action).
        system.startForegroundService()
        service.deliverAll()
        assertEquals(0, gate.pendingStarts)
        assertFalse(system.crashed)
    }

    // (d) stopSelf(startId) with a later start on its way keeps the service

    @Test
    fun `a start with nothing to run does not take the service down under a later start`() {
        val (system, service, gate) = rig()
        var wanted = false
        service.shouldRun = { wanted }
        gate.startUnconditionally { system.startForegroundService() } // start 1
        gate.startUnconditionally { system.startForegroundService() } // start 2, on its way
        service.deliverOne() // start 1: nothing to run -> stopSelfResult(1), refused
        assertTrue("start 2 is unanswered: the service must survive", system.running)
        assertFalse(system.crashed)
        wanted = true
        service.deliverOne() // start 2 finds work
        assertTrue(system.running)
        assertTrue(service.promoted)
        assertFalse(system.crashed)
    }

    @Test
    fun `the old stopSelf without a start id crashes in the same place`() {
        val (system, service, gate) = rig()
        gate.startUnconditionally { system.startForegroundService() }
        gate.startUnconditionally { system.startForegroundService() }
        system.nextDelivery()
        system.startForeground() // start 1 answered...
        system.startForegroundService() // ...a refresh arrives...
        system.stopUnconditionally() // ...and start 1 calls stopSelf()
        assertTrue(system.crashed)
        assertFalse(service.live)
    }

    // Refresh in place: no start command while the service is in the foreground.

    @Test
    fun `updates of a running service refresh it in place and dispatch no start`() {
        val (system, service, gate) = rig()
        gate.start { true }
        service.deliverAll()
        repeat(500) { assertEquals(FgsStartGate.Outcome.REFRESHED, gate.update { true }) }
        assertEquals("one cold start, then no start commands", 1, system.startsAccepted)
        assertEquals(500, service.refreshes)
        // So a stop right after a refresh finds no start on its way.
        assertEquals(FgsStartGate.Outcome.STOPPED, gate.stop())
        assertFalse(system.crashed)
    }

    @Test
    fun `turn end and cancel - a refresh then a stop never crash, from any thread`() {
        repeat(300) {
            val (system, service, gate) = rig()
            val wanted = java.util.concurrent.atomic.AtomicBoolean(true)
            service.shouldRun = { wanted.get() }
            gate.start { wanted.get() }
            val go = CountDownLatch(1)
            val done = CountDownLatch(3)
            val refresher = Thread { go.await(); repeat(20) { gate.update { wanted.get() } }; done.countDown() }
            val stopper = Thread { go.await(); wanted.set(false); gate.stop(); done.countDown() }
            // One thread delivers, as the main thread does.
            val main = Thread { go.await(); repeat(40) { service.deliverOne() }; done.countDown() }
            refresher.start(); stopper.start(); main.start(); go.countDown()
            assertTrue(done.await(5, TimeUnit.SECONDS))
            service.deliverAll()
            if (system.running) gate.stop()
            service.deliverAll()
            assertFalse("no interleaving may stop under an unanswered start", system.crashed)
            assertFalse("and the stop is never lost", system.running)
        }
    }

    // (b) presence set and cleared at once, on the real tracker

    private class RecordingDriver : FgsStartGate.Driver {
        var starts = 0
        var stops = 0
        override fun dispatchStart(): Boolean { starts++; return true }
        override fun isLivePromoted(): Boolean = false
        override fun hasLive(): Boolean = false
        override fun refreshLive() = Unit
        override fun stopLiveIfNoStartInFlight(): Boolean { stops++; return false }
    }

    private val driver = RecordingDriver()
    private val scheduled = mutableListOf<Pair<Long, () -> Unit>>()
    private var savedScheduler: ((Long, () -> Unit) -> Unit)? = null

    @Before
    fun installFakes() {
        savedScheduler = SessionActivityTracker.presenceStartScheduler
        SessionActivityTracker.serviceDriver = driver
        SessionActivityTracker.presenceStartScheduler = { delayMs, block -> scheduled.add(delayMs to block) }
        // Other tests share this object: start from "nothing needs the service".
        SessionActivityTracker.clearPresence()
        SessionActivityTracker.activeSessions.value.toList().forEach { SessionActivityTracker.setInactive(it) }
        SessionActivityTracker.setScheduledSessions(emptySet())
        SessionActivityTracker.setOverlayCompletionPending(false)
        driver.starts = 0
        driver.stops = 0
        scheduled.clear()
    }

    @After
    fun restore() {
        SessionActivityTracker.clearPresence()
        SessionActivityTracker.resetServiceDriverForTest()
        savedScheduler?.let { SessionActivityTracker.presenceStartScheduler = it }
    }

    @Test
    fun `presence set and cleared at once starts no service`() {
        assertFalse(SessionActivityTracker.shouldRunServiceNow())
        SessionActivityTracker.setPresent("flicker")
        assertEquals("the start waits", 0, driver.starts)
        SessionActivityTracker.setAbsent("flicker") // 8-33 ms later, Activity destroyed
        scheduled.toList().forEach { it.second() } // the debounce elapses
        assertEquals("a service was started only to be stopped", 0, driver.starts)
        assertEquals(SessionActivityTracker.PRESENCE_START_DEBOUNCE_MS, scheduled.single().first)
    }

    @Test
    fun `presence that stays starts the service once the wait is over`() {
        SessionActivityTracker.setPresent("stays")
        assertEquals(0, driver.starts)
        scheduled.toList().forEach { it.second() }
        assertEquals(1, driver.starts)
        assertEquals(1, SessionActivityTracker.pendingServiceStarts)
    }

    @Test
    fun `a turn that begins during the wait starts the service at once`() {
        SessionActivityTracker.setPresent("busy")
        SessionActivityTracker.setActive("busy")
        assertEquals("a running turn does not wait for the presence debounce", 1, driver.starts)
        SessionActivityTracker.setInactive("busy")
    }

    // The production service follows the protocol the fakes mirror.

    @Test
    fun `the service never stops without a start id and the tracker never calls stopService`() {
        val svc = ProductionSources.read("service/AgentForegroundService.kt")
        val code = svc.lines().filterNot { it.trim().startsWith("//") || it.trim().startsWith("*") }.joinToString("\n")
        assertFalse("stopSelf() without a start id", code.contains("stopSelf()"))
        assertFalse("Context.stopService()", code.contains("context.stopService("))
        assertEquals(
            "safe mode, nothing to run, the Stop action",
            3, Regex("answerStart\\(startId, stop = true\\)").findAll(code).count(),
        )
        assertTrue(code.contains("if (answerStart(startId, stop = false)) return START_NOT_STICKY"))
        assertTrue(code.contains("service.stopSelfResult(id)"))
        // An id counts as answered only after startForeground() ran for it.
        // [FIX-261114-36] promote() is the guarded startForeground().
        val normal = code.substringAfter("if (!promote(\"start#\$startId\") { buildNotification(sessionCount, toolStatus) })")
            .substringBefore("return START_STICKY")
        assertTrue(normal.indexOf("promoted = true") in 0 until normal.indexOf("answerStart("))
        val tracker = ProductionSources.read("service/SessionActivityTracker.kt")
        assertFalse(tracker.contains("AgentForegroundService.stopService("))
        assertTrue(tracker.contains("when (serviceGate.stop()) {"))
    }
}
