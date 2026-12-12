package com.openminis.app.agent.jobs

import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261101-03] A callback the parent declines is retried instead of
 * dropped, the way iOS FollowUpRetry does (fb2f40c2b). The result is the only
 * copy of what the sub agent did.
 */
class FollowUpDeliveryTest {

    @Test
    fun `the policy`() {
        for (a in 0..2) assertEquals(FollowUpRetry.WaitForCompaction, FollowUpRetry.next("session_compacting", a))
        assertEquals(FollowUpRetry.GiveUp, FollowUpRetry.next("session_compacting", 3))
        for (reason in listOf("enqueue_declined", "context_near_capacity")) {
            assertEquals(listOf(2_000L, 5_000L, 15_000L), (0..2).map { (FollowUpRetry.next(reason, it) as FollowUpRetry.After).delayMs })
            assertEquals(FollowUpRetry.GiveUp, FollowUpRetry.next(reason, 3))
        }
        for (reason in listOf("empty_prompt", "no_provider", "whatever", null)) {
            assertEquals(FollowUpRetry.GiveUp, FollowUpRetry.next(reason, 0))
        }
    }

    private class Fake(
        val outcomes: MutableList<Pair<String, String?>>,
        var compactingPolls: Int = 0,
        var exists: Boolean = true,
        var muted: Boolean = false,
    ) : FollowUpDelivery.Port {
        val records = mutableListOf<Pair<SubAgentTermination.Delivery, String?>>()
        var submits = 0
        override suspend fun parentExists() = exists
        override fun parentMuted() = muted
        override suspend fun submit(): Pair<String, String?> { submits++; return outcomes.removeAt(0) }
        override suspend fun parentCompacting() = compactingPolls-- > 0
        override fun record(delivery: SubAgentTermination.Delivery, detail: String?) { records += delivery to detail }
        override fun log(line: String) {}
    }

    private fun run(f: Fake): List<Long> {
        val slept = mutableListOf<Long>()
        runBlocking { FollowUpDelivery(f, sleep = { slept += it }).run() }
        return slept
    }

    @Test
    fun `sent and queued end at once`() {
        val sent = Fake(mutableListOf("Running" to null)); run(sent)
        assertEquals(SubAgentTermination.Delivery.DELIVERED, sent.records.single().first)
        val queued = Fake(mutableListOf("Queued" to null)); run(queued)
        assertEquals(SubAgentTermination.Delivery.QUEUED, queued.records.single().first)
    }

    @Test
    fun `a compacting parent is waited for, then delivered`() {
        val f = Fake(mutableListOf("Rejected" to "session_compacting", "Running" to null), compactingPolls = 3)
        val slept = run(f)
        assertEquals(listOf(1_000L, 1_000L, 1_000L), slept)
        assertEquals(2, f.submits)
        assertEquals("waiting for the parent to finish compacting", f.records.first().second)
        assertEquals(SubAgentTermination.Delivery.DELIVERED, f.records.last().first)
    }

    @Test
    fun `a declined callback backs off, then fails with the reason`() {
        val f = Fake(MutableList(4) { "Rejected" to "enqueue_declined" })
        assertEquals(listOf(2_000L, 5_000L, 15_000L), run(f))
        assertEquals(4, f.submits)
        assertEquals(SubAgentTermination.Delivery.FAILED to "Rejected: enqueue_declined", f.records.last())
        assertTrue(f.records.first().second!!.contains("retrying in 2s"))
    }

    @Test
    fun `every attempt re-checks the parent`() {
        val deleted = Fake(mutableListOf("Rejected" to "enqueue_declined", "Running" to null))
        runBlocking { FollowUpDelivery(deleted, sleep = { deleted.exists = false }).run() }
        assertEquals(1, deleted.submits)
        assertEquals("parent session no longer exists", deleted.records.last().second)
        val stopped = Fake(mutableListOf("Rejected" to "enqueue_declined", "Running" to null))
        runBlocking { FollowUpDelivery(stopped, sleep = { stopped.muted = true }).run() }
        assertEquals(1, stopped.submits)
        assertEquals("parent was stopped by the user", stopped.records.last().second)
    }

    @Test
    fun `an error status is final`() {
        val f = Fake(mutableListOf("Error" to "no_provider_resolved_in_5s"))
        assertTrue(run(f).isEmpty())
        assertEquals(SubAgentTermination.Delivery.FAILED to "Error: no_provider_resolved_in_5s", f.records.single())
    }
}
