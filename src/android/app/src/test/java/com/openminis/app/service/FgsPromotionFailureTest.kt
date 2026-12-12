package com.openminis.app.service

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261114-36] startForeground() is called as early as possible, and a
 * start for which it failed is never followed by a stop.
 *
 * Third field report of ForegroundServiceDidNotStartInTimeException on
 * 1.16-beta.5 (vivo V2454DA, Android 16, two crashes 12 s apart). The path
 * that build crashed on is fixed by FIX-261113-12; this pins the remaining
 * ways the service could still owe the system that call.
 */
class FgsPromotionFailureTest {

    /** The system's rule: a service that owes startForeground() must not come down. */
    private class System {
        var running = false
        var fgRequired = false
        var lastStartId = 0
        var crashed = false
        var startForegroundWorks = true

        fun startForegroundService(): Boolean {
            if (!running) { running = true; lastStartId = 0 }
            lastStartId++
            fgRequired = true
            return true
        }

        /** Returns false where the real call throws. */
        fun startForeground(): Boolean {
            if (startForegroundWorks) fgRequired = false
            return startForegroundWorks
        }

        fun stopSelfResult(startId: Int): Boolean {
            if (!running || startId != lastStartId) return false
            if (fgRequired) crashed = true
            running = false
            fgRequired = false
            return true
        }
    }

    /** The service's start handling, with the promotion result fed in. */
    private class Service(private val system: System) : FgsStartGate.Driver {
        var live = false
        var answeredStartId = 0
        var promoted = false
        lateinit var gate: FgsStartGate
        var shouldRun = false

        override fun dispatchStart(): Boolean = system.startForegroundService()
        override fun isLivePromoted(): Boolean = live && promoted
        override fun hasLive(): Boolean = live
        override fun refreshLive() = Unit
        override fun stopLiveIfNoStartInFlight(): Boolean {
            if (!live || answeredStartId == 0) return false
            val stopped = system.stopSelfResult(answeredStartId)
            if (stopped) { live = false; promoted = false; answeredStartId = 0 }
            return stopped
        }

        /** onStartCommand for [startId], as production decides it. */
        fun deliver(startId: Int, revival: Boolean = false) {
            live = true
            val answered = system.startForeground()
            if (!AgentForegroundService.mayStopAfterStart(answered, revival) || (!answered && shouldRun)) {
                promoted = false
                gate.onStartUnanswerable()
                return
            }
            promoted = answered && shouldRun
            answeredStartId = startId
            gate.onStartAnswered(serviceWantsStop = !shouldRun) { shouldRun }
        }

        /** What the code did before: catch the failure, then stop anyway. */
        fun deliverOldWay(startId: Int) {
            live = true
            system.startForeground()
            answeredStartId = startId
            gate.onStartAnswered(serviceWantsStop = !shouldRun) { shouldRun }
        }
    }

    private fun rig(): Triple<System, Service, FgsStartGate> {
        val system = System()
        val service = Service(system)
        val gate = FgsStartGate(service)
        service.gate = gate
        return Triple(system, service, gate)
    }

    @Test
    fun `a start is followed by a stop only when it was promoted or is a revival`() {
        assertTrue(AgentForegroundService.mayStopAfterStart(promoted = true, revival = false))
        assertTrue(AgentForegroundService.mayStopAfterStart(promoted = true, revival = true))
        assertTrue(AgentForegroundService.mayStopAfterStart(promoted = false, revival = true))
        assertFalse(AgentForegroundService.mayStopAfterStart(promoted = false, revival = false))
    }

    @Test
    fun `the old stub path turned a failed startForeground into the crash`() {
        val (system, service, gate) = rig()
        gate.start { true }
        system.startForegroundWorks = false
        service.deliverOldWay(1) // nothing to run: caught the failure, stopped anyway
        assertTrue(system.crashed)
    }

    @Test
    fun `a start with nothing to run that cannot be promoted is not stopped under`() {
        val (system, service, gate) = rig()
        gate.start { true }
        system.startForegroundWorks = false
        service.deliver(1)
        assertFalse(system.crashed)
        assertTrue("left up", system.running)
        assertEquals("the lost start no longer counts as on its way", 0, gate.pendingStarts)
    }

    @Test
    fun `a stop decided after a lost start is deferred, then done by the next answered start`() {
        val (system, service, gate) = rig()
        gate.start { true }
        system.startForegroundWorks = false
        service.shouldRun = true
        service.deliver(1)
        assertEquals(FgsStartGate.Outcome.DEFERRED, gate.stop())
        assertFalse(system.crashed)
        assertTrue(system.running)

        // The next start is promoted; nothing needs the service by then.
        system.startForegroundWorks = true
        service.shouldRun = false
        assertEquals(FgsStartGate.Outcome.STARTED, gate.start { true })
        service.deliver(2)
        assertFalse(system.crashed)
        assertFalse("the deferred stop was carried out", system.running)
        assertFalse(gate.stopDeferred)
    }

    @Test
    fun `a lost start does not make the tracker refresh in place`() {
        val (system, service, gate) = rig()
        gate.start { true }
        system.startForegroundWorks = false
        service.shouldRun = true
        service.deliver(1)
        // Not promoted, so the next update is a new start: another chance to promote.
        system.startForegroundWorks = true
        assertEquals(FgsStartGate.Outcome.STARTED, gate.update { true })
        service.deliver(2)
        assertTrue(service.promoted)
        assertEquals(0, gate.pendingStarts)
    }

    @Test
    fun `a revival that cannot be promoted is still stopped`() {
        val (system, service, _) = rig()
        // START_STICKY revival: the system starts the service itself, nothing is owed.
        system.running = true
        system.lastStartId = 1
        system.startForegroundWorks = false
        service.deliver(1, revival = true)
        assertFalse(system.crashed)
        assertFalse(system.running)
    }

    @Test
    fun `a refused foreground start is not retried with another notification`() {
        class ForegroundServiceStartNotAllowedException : IllegalStateException()
        assertFalse(AgentForegroundService.retryWithMinimalNotification(ForegroundServiceStartNotAllowedException()))
        assertTrue(AgentForegroundService.retryWithMinimalNotification(IllegalArgumentException("bad notification")))
        assertTrue(AgentForegroundService.retryWithMinimalNotification(NullPointerException()))
    }

    @Test
    fun `the service goes to the foreground first thing in onCreate and only through promote`() {
        val src = ProductionSources.read("service/AgentForegroundService.kt")
        val code = src.lines().filterNot { it.trim().startsWith("//") || it.trim().startsWith("*") }.joinToString("\n")
        val onCreate = code.substringAfter("override fun onCreate()").substringBefore("override fun onStartCommand")
        val promoteAt = onCreate.indexOf("promote(\"onCreate\")")
        assertTrue(promoteAt > 0)
        assertTrue("the channel must exist first", onCreate.lastIndexOf("createNotificationChannel()", promoteAt) > 0)
        for (later in listOf("acquireWakeLock()", "startOverlayObserver()", "startAskingObserver()")) {
            assertTrue("$later runs after the promotion", onCreate.indexOf(later) > promoteAt)
        }
        assertTrue("safe mode too", onCreate.contains("promote(\"onCreate(safe-mode)\")"))
        // Every startForeground() is the guarded one: two calls, both in startForegroundTyped.
        val typed = code.substringAfter("private fun startForegroundTyped(").substringBefore("private fun promote(")
        assertEquals(2, Regex("(?<![A-Za-z])startForeground\\(").findAll(typed).count())
        assertEquals(2, Regex("(?<![A-Za-z])startForeground\\(").findAll(code).count())
        // A start that was not promoted reports itself lost instead of stopping.
        val onStart = code.substringAfter("override fun onStartCommand").substringBefore("override fun onBind")
        assertEquals(3, Regex("onServiceStartUnanswerable\\(\\)").findAll(onStart).count())
        assertEquals(2, Regex("if \\(!mayStopAfterStart\\(answered, revival = intent == null\\)\\)").findAll(onStart).count())
    }
}
