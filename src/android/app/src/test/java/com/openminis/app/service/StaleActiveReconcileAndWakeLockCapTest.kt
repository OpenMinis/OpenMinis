package com.openminis.app.service

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File
import java.util.concurrent.atomic.AtomicInteger

/**
 * [FIX-261129-04] Phase 2 of the stale-active-id fix.
 *
 *  - onTaskRemoved reconciles once: an active id whose chat has no view model,
 *    or whose view model has no work in flight, is dropped silently, and the
 *    service is settled through the gate. Ids with live work stay.
 *  - The service's wake lock is let go after 45 min without REAL progress and
 *    taken back at the next progress; the service, the session sets and
 *    presence are left alone.
 */
class StaleActiveReconcileAndWakeLockCapTest {

    /** A live, promoted service; counts the stops the gate carries out. */
    private class Driver : FgsStartGate.Driver {
        val starts = AtomicInteger()
        val stops = AtomicInteger()
        val refreshes = AtomicInteger()
        override fun dispatchStart(): Boolean { starts.incrementAndGet(); return true }
        override fun isLivePromoted(): Boolean = true
        override fun hasLive(): Boolean = true
        override fun refreshLive() { refreshes.incrementAndGet() }
        override fun stopLiveIfNoStartInFlight(): Boolean { stops.incrementAndGet(); return true }
    }

    private val driver = Driver()
    private val completions = AtomicInteger()

    @Before
    fun setUp() {
        SessionActivityTracker.serviceDriver = driver
        SessionActivityTracker.clearPresence()
        SessionActivityTracker.activeSessions.value.toList().forEach { SessionActivityTracker.setInactive(it) }
        SessionActivityTracker.setScheduledSessions(emptySet())
        SessionActivityTracker.setOverlayCompletionPending(false)
        SessionActivityTracker.resetProgressForTest()
        SessionActivityTracker.setCompletionListener { _, _ -> completions.incrementAndGet() }
    }

    @After
    fun tearDown() {
        SessionActivityTracker.setCompletionListener(null)
        SessionActivityTracker.activeSessions.value.toList().forEach { SessionActivityTracker.setInactive(it) }
        SessionActivityTracker.clearPresence()
        SessionActivityTracker.clearOverlayTasks()
        SessionActivityTracker.resetProgressForTest()
        repeat(driver.starts.get()) { SessionActivityTracker.onServiceStartAnswered(serviceWantsStop = true) }
        SessionActivityTracker.resetServiceDriverForTest()
    }

    // --- Reconcile -------------------------------------------------------------

    @Test
    fun `staleness is decided by the view model's work in flight only`() {
        val vms = mapOf<String, Boolean?>(
            "streaming" to true,        // _isStreaming / a live stream job
            "child-pending" to true,    // a sub agent's own job, PENDING
            "queued" to true,           // queued prompts
            "idle-vm" to false,         // cached, nothing in flight
        )
        val stale = SessionActivityTracker.staleActiveIds(
            setOf("streaming", "child-pending", "queued", "idle-vm", "no-vm"),
        ) { id -> vms[id] }
        assertEquals(setOf("idle-vm", "no-vm"), stale)
    }

    @Test
    fun `a lookup that throws keeps the id`() {
        val stale = SessionActivityTracker.staleActiveIds(setOf("odd")) { throw IllegalStateException("store busy") }
        assertTrue(stale.isEmpty())
    }

    @Test
    fun `the stale id is pruned silently and the service stops when nothing else needs it`() {
        SessionActivityTracker.setActive("ghost", onStop = {})
        val stopsBefore = driver.stops.get()
        val pruned = SessionActivityTracker.reconcileOnTaskRemoved { null } // no view model
        assertEquals(setOf("ghost"), pruned)
        assertTrue(SessionActivityTracker.activeSessions.value.isEmpty())
        assertFalse("canceller gone", "ghost" in SessionActivityTracker.streamCancellerIdsForDiag())
        assertEquals("no completion notification for a pruned id", 0, completions.get())
        assertFalse("overlay slot not marked finished by the prune",
            SessionActivityTracker.overlayTasks.value.any { it.sessionId == "ghost" && it.finished })
        assertTrue("service stopped through the gate", driver.stops.get() > stopsBefore)
        assertFalse(SessionActivityTracker.shouldRunServiceNow())
    }

    @Test
    fun `a chat with live work keeps the service while the stale one goes`() {
        SessionActivityTracker.setActive("ghost", onStop = {})
        SessionActivityTracker.setActive("live-child", onStop = {})
        val stopsBefore = driver.stops.get()
        val pruned = SessionActivityTracker.reconcileOnTaskRemoved { id -> if (id == "live-child") true else null }
        assertEquals(setOf("ghost"), pruned)
        assertEquals(setOf("live-child"), SessionActivityTracker.activeSessions.value)
        assertTrue("live-child" in SessionActivityTracker.streamCancellerIdsForDiag())
        assertEquals("service not stopped", stopsBefore, driver.stops.get())
        assertTrue(SessionActivityTracker.shouldRunServiceNow())
        assertEquals(0, completions.get())
    }

    @Test
    fun `nothing stale means nothing changes`() {
        SessionActivityTracker.setActive("live", onStop = {})
        val stopsBefore = driver.stops.get()
        assertTrue(SessionActivityTracker.reconcileOnTaskRemoved { true }.isEmpty())
        assertEquals(setOf("live"), SessionActivityTracker.activeSessions.value)
        assertEquals(stopsBefore, driver.stops.get())
    }

    // --- Wake lock no-progress cap ---------------------------------------------

    private class Lock {
        var held = true
        var holds = 0
        var drops = 0
    }

    private fun cap(lock: Lock) = WakeLockProgressCap(
        hold = { lock.held = true; lock.holds++ },
        drop = { lock.held = false; lock.drops++ },
    )

    private val min = 60_000L
    private val tick = WakeLockProgressCap.TICK_MS

    @Test
    fun `progress keeps the lock and pushes the hard timeout out`() {
        val lock = Lock(); val c = cap(lock)
        c.started(0)
        var progress = 0L
        var t = 0L
        repeat(36) { // 3 hours, progress every 4 minutes
            t += tick
            progress = t - 10_000 // [FIX-261210-04] within the 30 s tick
            c.tick(t, progress)
        }
        assertTrue(lock.held)
        assertEquals(0, lock.drops)
        assertTrue("refreshed while progressing", lock.holds >= 30)
    }

    @Test
    fun `45 minutes without progress lets the lock go and touches nothing else`() {
        SessionActivityTracker.setPresent("reader")
        val lock = Lock(); val c = cap(lock)
        c.started(0)
        var t = 0L
        var last = WakeLockProgressCap.Action.NONE
        while (t + tick < WakeLockProgressCap.NO_PROGRESS_CAP_MS) { t += tick; last = c.tick(t, 0L); assertTrue("held at ${t / min} min", lock.held) }
        while (lock.held) { t += tick; last = c.tick(t, 0L) }
        assertEquals(WakeLockProgressCap.Action.RELEASED, last)
        assertTrue("released between 45 and 50 min, was ${t / min}", t in 45 * min..50 * min)
        assertTrue(c.isReleased)
        // The service and the sets are not the cap's business.
        assertEquals(setOf("reader"), SessionActivityTracker.presentSessions.value)
        assertTrue(SessionActivityTracker.shouldRunServiceNow())
    }

    @Test
    fun `a stale active id does not renew the lock`() {
        // The field case: an id stays in activeSessions, nothing moves.
        SessionActivityTracker.setActive("stale", onStop = {})
        val lock = Lock(); val c = cap(lock)
        c.started(0)
        var t = 0L
        while (t < 60 * min) { t += tick; c.tick(t, SessionActivityTracker.lastProgressForCap(serviceStartedAtMs = 0L, nowMs = t)) }
        assertFalse("released although activeSessions is non-empty", lock.held)
        assertEquals(setOf("stale"), SessionActivityTracker.activeSessions.value)
    }

    @Test
    fun `progress after the release takes the lock back at once`() {
        val lock = Lock(); val c = cap(lock)
        c.started(0)
        var t = 0L
        while (lock.held) { t += tick; c.tick(t, 0L) }
        assertEquals(WakeLockProgressCap.Action.REACQUIRED, c.onProgress(t + 1))
        assertTrue(lock.held)
        assertFalse(c.isReleased)
        // A second progress is a no-op.
        assertEquals(WakeLockProgressCap.Action.NONE, c.onProgress(t + 2))
    }

    @Test
    fun `a missed waiter is caught by the next tick`() {
        val lock = Lock(); val c = cap(lock)
        c.started(0)
        var t = 0L
        while (lock.held) { t += tick; c.tick(t, 0L) }
        // Progress landed but onProgress was not reached (race with the release).
        assertEquals(WakeLockProgressCap.Action.REACQUIRED, c.tick(t + tick, t + tick - 1))
        assertTrue(lock.held)
    }

    @Test
    fun `a 30-minute shell that prints never loses the lock, nor a silent one`() {
        val lock = Lock(); val c = cap(lock)
        c.started(0)
        // Printing: a line every 20 s through the throttled stamp.
        SessionActivityTracker.noteProgress(1)
        var t = 1L
        var nextTick = tick
        while (t < 30 * min) {
            t += 20_000
            SessionActivityTracker.noteProgress(t)
            if (t >= nextTick) { c.tick(t, SessionActivityTracker.lastProgressAtMs); nextTick += tick }
        }
        assertTrue(lock.held)
        // Silent: tool start at 0, nothing for 30 min (the shell cap), tool end.
        val lock2 = Lock(); val c2 = cap(lock2)
        c2.started(0)
        var u = 0L
        while (u < 30 * min) { u += tick; c2.tick(u, 0L) }
        assertTrue("held through the longest silent shell", lock2.held)
    }

    // --- [FIX-261210-04] Idle grace: nothing running ---------------------------

    @Test
    fun `with nothing running the lock goes after the idle grace, not 45 minutes`() {
        SessionActivityTracker.setPresent("reader")
        assertFalse("presence alone is not work", SessionActivityTracker.hasWorkForWakeLock())
        val lock = Lock(); val c = cap(lock)
        c.started(0)
        var t = 0L
        while (lock.held) { t += tick; c.tick(t, 0L, working = SessionActivityTracker.hasWorkForWakeLock()) }
        assertTrue("released at ${t / 1000} s", t in WakeLockProgressCap.IDLE_GRACE_MS..WakeLockProgressCap.IDLE_GRACE_MS + tick)
        // The service and presence stay.
        assertEquals(setOf("reader"), SessionActivityTracker.presentSessions.value)
        assertTrue(SessionActivityTracker.shouldRunServiceNow())
    }

    @Test
    fun `an active session or a tool in flight keeps the 45-minute window`() {
        SessionActivityTracker.setActive("run", onStop = {})
        assertTrue(SessionActivityTracker.hasWorkForWakeLock())
        val lock = Lock(); val c = cap(lock)
        c.started(0)
        var t = 0L
        while (t < 30 * min) { t += tick; c.tick(t, 0L, working = SessionActivityTracker.hasWorkForWakeLock()) }
        assertTrue("a silent 30-minute run keeps the lock", lock.held)
        SessionActivityTracker.setInactive("run")
        assertFalse(SessionActivityTracker.hasWorkForWakeLock())
        SessionActivityTracker.toolStarted()
        assertTrue("a tool in flight is work", SessionActivityTracker.hasWorkForWakeLock())
        SessionActivityTracker.toolFinished()
        assertFalse(SessionActivityTracker.hasWorkForWakeLock())
    }

    @Test
    fun `the grace runs from the end of the run, and the next run takes the lock back`() {
        val lock = Lock(); val c = cap(lock)
        c.started(0)
        // A 10-minute run with progress, ending at 10 min.
        var t = 0L
        while (t < 10 * min) { t += tick; c.tick(t, t - 1, working = true) }
        val end = t
        while (lock.held) { t += tick; c.tick(t, end, working = false) }
        assertTrue("released ${(t - end) / 1000} s after the run", t - end in WakeLockProgressCap.IDLE_GRACE_MS..WakeLockProgressCap.IDLE_GRACE_MS + tick)
        // Still idle an hour later: stays released.
        assertEquals(WakeLockProgressCap.Action.NONE, c.tick(t + 60 * min, end, working = false))
        // A scheduled fire / a new run is progress.
        assertEquals(WakeLockProgressCap.Action.REACQUIRED, c.onProgress(t + 61 * min))
        assertTrue(lock.held)
    }

    @Test
    fun `read-aloud playback is work, and starting or stopping it is progress`() {
        val player = Any()
        var woken = 0
        SessionActivityTracker.setProgressWaiter { woken++ }
        SessionActivityTracker.setWakeWork(player, true)
        assertTrue(SessionActivityTracker.hasWorkForWakeLock())
        assertEquals("starting is progress", 1, woken)
        SessionActivityTracker.setProgressWaiter { woken++ }
        SessionActivityTracker.setWakeWork(player, true) // idempotent: no change, no progress
        assertEquals(1, woken)
        SessionActivityTracker.setWakeWork(player, false)
        assertEquals("stopping is progress", 2, woken)
        assertFalse(SessionActivityTracker.hasWorkForWakeLock())
        val s = src("speech/ReadAloudPlayer.kt")
        assertEquals("every speaking write goes through setSpeaking", 1, s.split("_isSpeaking.value = ").size - 1)
    }

    @Test
    fun `the ticker tells the cap whether anything runs, and an alarm fire is progress`() {
        val s = src("service/AgentForegroundService.kt")
        assertTrue(s.contains("wakeLockCap.tick(now, lastProgressForCap(now), SessionActivityTracker.hasWorkForWakeLock())"))
        val r = src("scheduled/ScheduledTaskAlarmReceiver.kt")
        val at = r.indexOf("SessionActivityTracker.noteProgress()")
        assertTrue("noted before goAsync", at > 0 && at < r.indexOf("goAsync()", r.indexOf("override fun onReceive")))
    }

    @Test
    fun `the progress stamp is throttled and fires the waiter once`() {
        SessionActivityTracker.noteProgress(100_000)
        SessionActivityTracker.noteProgress(100_000 + SessionActivityTracker.PROGRESS_THROTTLE_MS - 1)
        assertEquals(100_000, SessionActivityTracker.lastProgressAtMs)
        var fired = 0
        SessionActivityTracker.setProgressWaiter { fired++ }
        SessionActivityTracker.noteProgress(100_001)
        SessionActivityTracker.noteProgress(100_002)
        assertEquals(1, fired)
    }

    @Test
    fun `tool and thinking edges and a run start count as progress`() {
        SessionActivityTracker.resetProgressForTest()
        SessionActivityTracker.toolStarted()
        SessionActivityTracker.toolFinished()
        SessionActivityTracker.setThinking(true)
        SessionActivityTracker.setThinking(false)
        // The JVM test clock (android.jar stubs) reads 0, so assert the calls
        // are wired by source instead of by stamp.
        val s = src("service/SessionActivityTracker.kt")
        assertTrue(s.contains("fun toolStarted() { inFlightTools.incrementAndGet(); noteProgress() }"))
        assertTrue(Regex("""fun toolFinished\(\) \{\s+if \(inFlightTools.decrementAndGet\(\) < 0\) inFlightTools.set\(0\)\s+noteProgress\(\)""").containsMatchIn(s))
        assertTrue(Regex("""_isThinking.value = thinking\s+noteProgress\(\)""").containsMatchIn(s))
        assertTrue(Regex("""Session activated: .*\n\s+noteProgress\(\)""").containsMatchIn(s))
    }

    // --- Source pins -------------------------------------------------------------

    private fun src(rel: String): String =
        listOf("src/main/java/com/openminis/app", "app/src/main/java/com/openminis/app")
            .map { File("$it/$rel") }.first { it.exists() }.readText()

    @Test
    fun `onTaskRemoved reconciles by hasWorkInFlight, before its keep-alive check`() {
        val s = src("service/AgentForegroundService.kt")
        val start = s.indexOf("override fun onTaskRemoved(")
        val body = s.substring(start, s.indexOf("override fun onConfigurationChanged(", start))
        val call = body.indexOf("SessionActivityTracker.reconcileOnTaskRemoved {")
        assertTrue("onTaskRemoved reconciles", call > 0)
        val lambda = body.substring(call, body.indexOf("}", call))
        assertTrue(lambda.contains("ChatViewModelStore.existing(id)?.hasWorkInFlight()"))
        for (wrong in listOf("runningSessions", "streamCancellerIdsForDiag", "AgentJobRegistry")) {
            assertFalse("reconcile judged by $wrong", lambda.contains(wrong))
        }
        assertTrue("before the keep-alive check",
            call < body.indexOf("if (SessionActivityTracker.activeSessions.value.isEmpty() &&"))
        // No periodic reconcile anywhere.
        assertEquals(1, Regex("""reconcileOnTaskRemoved""").findAll(s).count())
    }

    @Test
    fun `the prune is silent and the stale rule ignores the slot and canceller sets`() {
        val s = src("service/SessionActivityTracker.kt")
        val prune = s.substring(s.indexOf("internal fun pruneStale("), s.indexOf("internal fun reconcileOnTaskRemoved("))
        for (loud in listOf("completionListener", "markTaskFinished", "setInactive(", "pendingErrorFlag", "_lastToolOutcome")) {
            assertFalse("prune touches $loud", prune.contains(loud))
        }
        assertTrue(prune.contains("_activeSessions.getAndUpdate { it - ids }"))
        val rule = s.substring(s.indexOf("internal fun staleActiveIds("), s.indexOf("internal fun pruneStale("))
        for (wrong in listOf("runningSessions", "streamCancellers", "AgentJobRegistry", "SessionConcurrencyManager")) {
            assertFalse("stale rule reads $wrong", rule.contains(wrong))
        }
    }

    @Test
    fun `the wake lock keeps its lifecycle and gains the backstops`() {
        val s = src("service/AgentForegroundService.kt")
        assertTrue(s.contains("acquire(WakeLockProgressCap.HARD_TIMEOUT_MS)"))
        assertFalse("no untimed acquire left", Regex("""\n\s+acquire\(\)\n""").containsMatchIn(s))
        assertTrue("still acquired in onCreate", s.substring(s.indexOf("override fun onCreate()"), s.indexOf("override fun onStartCommand(")).contains("acquireWakeLock()"))
        assertTrue("still released in onDestroy", s.substring(s.indexOf("override fun onDestroy()")).contains("releaseWakeLock()"))
        val cap = s.substring(s.indexOf("private fun dropWakeLockForCap()"), s.indexOf("private fun lastProgressForCap("))
        for (forbidden in listOf("stopSelf", "stopService", "setInactive", "clearPresence", "pruneStale")) {
            assertFalse("cap release does $forbidden", cap.contains(forbidden))
        }
        val vm = src("ui/chat/ChatViewModel.kt")
        assertEquals("stream chunk + shell line", 2, Regex("""SessionActivityTracker\.noteProgress\(\)""").findAll(vm).count())
    }
}
