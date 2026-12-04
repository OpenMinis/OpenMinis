package com.openminis.app.agent.jobs

import com.openminis.app.ProductionSources
import com.openminis.app.scheduled.ScheduledAgentRunner
import com.openminis.app.scheduled.ScheduledRepeatMode
import com.openminis.app.scheduled.ScheduledTargetMode
import com.openminis.app.scheduled.ScheduledTask
import com.openminis.app.service.SessionConcurrencyManager
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withTimeout
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.util.UUID

/**
 * Global child-job capacity, queue ordering, reservation lifecycle, and the
 * independent session-slot lifecycle.
 */
class NewLimitsTest {

    private val p = "P-" + UUID.randomUUID()
    private val q = "Q-" + UUID.randomUUID()

    @Before
    fun setUp() {
        AgentJobRegistry.resetForTest()
        AgentJobRegistry.debugSetMaxConcurrentChildJobs(null)
    }

    @After
    fun tearDown() {
        listOf(p, q).forEach {
            AgentJobRegistry.dropQueuedDelegations(it, "test")
            AgentJobRegistry.unregisterQueuedStarter(it)
        }
        AgentJobRegistry.debugSetMaxConcurrentChildJobs(null)
        AgentJobRegistry.resetForTest()
        SessionConcurrencyManager.debugSetMaxConcurrent(null)
    }

    private fun child(parent: String) = AgentJobRegistry.register(
        title = "t", origin = AgentJobOrigin.TOOL, trigger = AgentJobTrigger.Immediate,
        target = AgentJobTarget.ChildOfCurrent(parent, "tu-" + UUID.randomUUID()),
        prompt = "do", then = AgentJobThen.None,
    )

    private fun queued(parent: String, tool: String) =
        AgentJobRegistry.QueuedDelegation(parentSessionId = parent, argsJson = "{}", toolUseId = tool)

    // ── Global capacity and reservation accounting ────────────────────────

    @Test
    fun `the shipped caps are 6 sessions, 3 global child jobs, and 10 queued per parent`() {
        assertEquals(6, SessionConcurrencyManager.MAX_CONCURRENT)
        assertEquals(3, AgentJobRegistry.MAX_CONCURRENT_CHILD_JOBS)
        assertEquals(10, AgentJobRegistry.MAX_QUEUED_DELEGATIONS_PER_PARENT)
    }

    @Test
    fun `children from different parents share the global cap`() {
        val first = child(p)
        val second = child(q)
        val third = child(p)
        assertFalse(AgentJobRegistry.canStartChildJob(q))
        assertEquals(2, AgentJobRegistry.runningChildJobCount(p))
        assertEquals(1, AgentJobRegistry.runningChildJobCount(q))
        assertEquals(3, AgentJobRegistry.totalRunningChildJobCount)
        AgentJobRegistry.finish(first.id, AgentJobState.DONE, "ok")
        assertTrue(AgentJobRegistry.canStartChildJob(q))
        assertEquals(2, AgentJobRegistry.totalRunningChildJobCount)
        assertEquals(AgentJobState.PENDING, AgentJobRegistry.job(third.id)?.state)
    }

    @Test
    fun `the debug override changes global admission`() {
        assertEquals(1, AgentJobRegistry.debugSetMaxConcurrentChildJobs(1))
        child(p)
        assertFalse(AgentJobRegistry.canStartChildJob(q))
        assertEquals(3, AgentJobRegistry.debugSetMaxConcurrentChildJobs(null))
        assertTrue(AgentJobRegistry.canStartChildJob(q))
    }

    @Test
    fun `concurrent reservations cannot overbook the last global slot`() = runBlocking {
        AgentJobRegistry.debugSetMaxConcurrentChildJobs(1)
        val attempts = (1..32).map { index ->
            async(Dispatchers.Default) { AgentJobRegistry.tryReserveChildSlot("parent-$index") }
        }.map { it.await() }
        val acquired = attempts.filterNotNull()
        assertEquals(1, acquired.size)
        assertEquals(1, AgentJobRegistry.totalRunningChildJobCount)
        acquired.forEach(AgentJobRegistry::releaseChildSlotReservation)
        assertEquals(0, AgentJobRegistry.totalRunningChildJobCount)
    }

    @Test
    fun `register atomically consumes a reservation and pending job keeps the slot`() {
        AgentJobRegistry.debugSetMaxConcurrentChildJobs(1)
        val reservation = AgentJobRegistry.tryReserveChildSlot(p)!!
        val job = AgentJobRegistry.register(
            title = "reserved", origin = AgentJobOrigin.TOOL, trigger = AgentJobTrigger.Immediate,
            target = AgentJobTarget.ChildOfCurrent(p, "tu"), prompt = "do", reservationId = reservation,
        )
        assertEquals(1, AgentJobRegistry.totalRunningChildJobCount)
        assertFalse(AgentJobRegistry.canStartChildJob(q))
        AgentJobRegistry.finish(job.id, AgentJobState.DONE, "ok")
        assertEquals(0, AgentJobRegistry.totalRunningChildJobCount)
    }

    // ── Queue: per-parent bound and no head-of-line blocking ───────────────

    @Test
    fun `the queue bound is per parent`() {
        repeat(AgentJobRegistry.MAX_QUEUED_DELEGATIONS_PER_PARENT) {
            assertTrue(AgentJobRegistry.enqueueDelegation(queued(p, "p$it")))
        }
        assertFalse("P's 11th is refused (NOT queued)", AgentJobRegistry.enqueueDelegation(queued(p, "p-over")))
        assertFalse(AgentJobRegistry.isQueued("p-over"))
        assertTrue("Q still has its own 10", AgentJobRegistry.enqueueDelegation(queued(q, "q0")))
        assertEquals(1, AgentJobRegistry.queuedCount(q))
    }

    @Test
    fun `queued delegations start in FIFO order across parents`() {
        val started = mutableListOf<String>()
        AgentJobRegistry.registerQueuedStarter(p) { item ->
            started += item.toolUseId
            AgentJobRegistry.register(
                title = item.toolUseId, origin = AgentJobOrigin.TOOL, trigger = AgentJobTrigger.Immediate,
                target = AgentJobTarget.ChildOfCurrent(p, item.toolUseId), prompt = "do",
                reservationId = item.reservationId,
            )
            true
        }
        AgentJobRegistry.registerQueuedStarter(q) { item ->
            started += item.toolUseId
            AgentJobRegistry.register(
                title = item.toolUseId, origin = AgentJobOrigin.TOOL, trigger = AgentJobTrigger.Immediate,
                target = AgentJobTarget.ChildOfCurrent(q, item.toolUseId), prompt = "do",
                reservationId = item.reservationId,
            )
            true
        }
        AgentJobRegistry.enqueueDelegation(queued(p, "p1"))
        AgentJobRegistry.enqueueDelegation(queued(q, "q1"))
        AgentJobRegistry.enqueueDelegation(queued(p, "p2"))

        AgentJobRegistry.drainIfStalled()

        assertEquals(listOf("p1", "q1", "p2"), started)
        assertEquals(3, AgentJobRegistry.totalRunningChildJobCount)
    }

    @Test
    fun `queued starter failure releases its reservation and allows the next FIFO item`() {
        AgentJobRegistry.debugSetMaxConcurrentChildJobs(1)
        val started = mutableListOf<String>()
        AgentJobRegistry.registerQueuedStarter(p) { item ->
            started += item.toolUseId
            false
        }
        AgentJobRegistry.registerQueuedStarter(q) { item ->
            started += item.toolUseId
            AgentJobRegistry.register(
                title = item.toolUseId, origin = AgentJobOrigin.TOOL, trigger = AgentJobTrigger.Immediate,
                target = AgentJobTarget.ChildOfCurrent(q, item.toolUseId), prompt = "do",
                reservationId = item.reservationId,
            )
            true
        }
        AgentJobRegistry.enqueueDelegation(queued(p, "p-fails"))
        AgentJobRegistry.enqueueDelegation(queued(q, "q-starts"))

        AgentJobRegistry.drainIfStalled()

        assertEquals(listOf("p-fails", "q-starts"), started)
        assertEquals(1, AgentJobRegistry.totalRunningChildJobCount)
        assertFalse(AgentJobRegistry.canStartChildJob(p))
    }

    @Test
    fun `drainIfStalled leaves a queue alone when every queued parent is full`() {
        repeat(3) { child(p) }
        var calls = 0
        AgentJobRegistry.registerQueuedStarter(p) { calls++; true }
        AgentJobRegistry.enqueueDelegation(queued(p, "p1"))
        AgentJobRegistry.drainIfStalled()
        assertEquals(0, calls)
        assertTrue(AgentJobRegistry.isQueued("p1"))
    }

    @Test
    fun `await reservation survives other parents and cancellation releases its slot`() = runBlocking {
        AgentJobRegistry.debugSetMaxConcurrentChildJobs(1)
        val active = child(p)
        val waiter = async(Dispatchers.Default) {
            AgentJobRegistry.awaitChildSlotReservation(q, 5_000)
        }
        delay(50)
        assertFalse(waiter.isCompleted)
        AgentJobRegistry.finish(active.id, AgentJobState.DONE, "ok")
        val reservation = withTimeout(5_000) { waiter.await() }!!
        assertFalse(AgentJobRegistry.canStartChildJob(p))
        AgentJobRegistry.releaseChildSlotReservation(reservation)
        assertTrue(AgentJobRegistry.canStartChildJob(p))

        val holder = AgentJobRegistry.tryReserveChildSlot(p)!!
        val cancelled = async(Dispatchers.Default) {
            AgentJobRegistry.awaitChildSlotReservation(q, 5_000)
        }
        delay(50)
        cancelled.cancel()
        cancelled.join()
        assertEquals(1, AgentJobRegistry.totalRunningChildJobCount)
        AgentJobRegistry.releaseChildSlotReservation(holder)
        assertEquals(0, AgentJobRegistry.totalRunningChildJobCount)
    }

    // ── Scheduled child-of-current path ────────────────────────────────────

    private fun task(mode: ScheduledTargetMode) = ScheduledTask(
        label = "t", timeOfDayHour = 9, timeOfDayMinute = 0,
        repeatMode = ScheduledRepeatMode.DAILY, prompt = "x", targetMode = mode,
    )

    @Test
    fun `every scheduled child-of-current fire requires the shared child scheduler`() {
        assertEquals(p, ScheduledAgentRunner.needsChildSlot(task(ScheduledTargetMode.ChildOfCurrent(p))))
        repeat(3) { child(if (it == 2) q else p) }
        assertEquals(p, ScheduledAgentRunner.needsChildSlot(task(ScheduledTargetMode.ChildOfCurrent(p))))
        assertEquals(q, ScheduledAgentRunner.needsChildSlot(task(ScheduledTargetMode.ChildOfCurrent(q))))
        assertNull("a new-session task is not a child",
            ScheduledAgentRunner.needsChildSlot(task(ScheduledTargetMode.NewSession)))
    }

    @Test
    fun `the scheduled run reserves before resolving or creating a child session`() {
        val src = ProductionSources.read("scheduled/ScheduledAgentRunner.kt")
        val run = src.substringAfter("suspend fun run(").substringBefore("private suspend fun resolveSessionId")
        val reservation = run.indexOf("registry.tryReserveChildSlot(parentSid)")
        val sessionResolution = run.indexOf("resolveSessionId(app, task, reservationId)")
        assertTrue("child capacity is reserved before session resolution", reservation >= 0 && reservation < sessionResolution)
        assertTrue("waiters reserve from the global scheduler", run.contains("registry.awaitChildSlotReservation(parentSid, CHILD_SLOT_WAIT_MS)"))
        assertTrue("deferred fire hands its reservation into the next run", run.contains("childSlotReservationId = awaitedReservation"))
        assertTrue("unconsumed reservations are released on every exit", run.contains("reservationId?.let(registry::releaseChildSlotReservation)"))
    }

    // ── Session slots ──────────────────────────────────────────────────────

    @Test
    fun `a turn cancelled while waiting for a slot does not let an extra turn in`() = runBlocking {
        val max = SessionConcurrencyManager.maxConcurrent
        val base = SessionConcurrencyManager.runningSessions.value.size
        val holders = (1..(max - base)).map { "hold-" + UUID.randomUUID() }
        val cancelled = "cancelled-" + UUID.randomUUID()
        val next = "next-" + UUID.randomUUID()
        try {
            holders.forEach { SessionConcurrencyManager.acquireSlot(it) }
            assertEquals(max, SessionConcurrencyManager.runningSessions.value.size)

            // Mirrors a stream job: acquire inside try, release in finally.
            val waiting = launch(Dispatchers.Default) {
                try { SessionConcurrencyManager.acquireSlot(cancelled) }
                finally { SessionConcurrencyManager.releaseSlot(cancelled) }
            }
            var admitted = false
            val nextJob = launch(Dispatchers.Default) {
                SessionConcurrencyManager.acquireSlot(next); admitted = true
            }
            withTimeout(5_000) {
                while (!SessionConcurrencyManager.isSuspended(cancelled) ||
                    !SessionConcurrencyManager.isSuspended(next)) delay(10)
            }
            waiting.cancel()
            waiting.join()
            delay(100)
            assertFalse("the cancelled waiter's release held nothing and must not admit one",
                admitted)
            assertEquals(max, SessionConcurrencyManager.runningSessions.value.size)

            SessionConcurrencyManager.releaseSlot(holders.first())
            withTimeout(5_000) { nextJob.join() }
            assertTrue(admitted)
            assertEquals("a real release admits exactly one", max,
                SessionConcurrencyManager.runningSessions.value.size)
        } finally {
            (holders + cancelled + next).forEach { SessionConcurrencyManager.releaseSlot(it) }
        }
    }

    @Test
    fun `every stream path acquires and releases a session slot under the same child bypass`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val acquires = Regex("""SessionConcurrencyManager\.acquireSlot\(""").findAll(vm).count()
        val releases = Regex("""SessionConcurrencyManager\.releaseSlot\(""").findAll(vm).count()
        val guardedAcq = Regex("""if \(holdsSlot\) SessionConcurrencyManager\.acquireSlot\(""").findAll(vm).count()
        val guardedRel = Regex("""if \(holdsSlot\) SessionConcurrencyManager\.releaseSlot\(""").findAll(vm).count()
        val captures = Regex("""val holdsSlot = helperConfig == null""").findAll(vm).count()
        assertEquals("every acquire is child-gated", acquires, guardedAcq)
        assertEquals("every release is child-gated", releases, guardedRel)
        assertEquals("acquire / release pair one-to-one", guardedAcq, guardedRel)
        assertEquals("one captured decision per stream path", guardedAcq, captures)
        assertTrue(guardedAcq >= 5)
    }

    @Test
    fun `global child cap retains a compatibility alias`() {
        assertEquals(
            AgentJobRegistry.MAX_CONCURRENT_CHILD_JOBS,
            AgentJobRegistry.MAX_CONCURRENT_CHILD_JOBS_PER_PARENT,
        )
    }
}
