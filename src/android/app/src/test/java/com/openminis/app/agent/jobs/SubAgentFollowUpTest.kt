package com.openminis.app.agent.jobs

import com.openminis.app.ProductionSources
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261102-05] A child that answered can be given more to do, and a run that
 * goes on leaves the earlier result standing. Same rules as iOS 5876e1c8b.
 * Records and the planner run for real; the view model's paths are source guards,
 * since no test here can run it.
 */
class SubAgentFollowUpTest {
    private val min = 60_000L
    private val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
    private val tools = ProductionSources.read("tools/AgentTools.kt")
    private val resumePath = vm.substringAfter("private fun resumeInterruptedChild(").substringBefore("private fun interruptedChildIds(")
    private val hook = resumePath.substringAfter("registry.setCompletionHook(job.id)").substringBefore("val first =")

    private fun record(
        reason: SubAgentTermination.Reason = SubAgentTermination.Reason.COMPLETED,
        budget: Int? = 60,
        spent: Int = 60,
        prior: Int = 0,
        startedAt: Long = 0,
        endedAt: Long? = 2 * min,
        byTime: Boolean = false,
    ) = SubAgentTermination(
        sessionId = "c", jobId = "j", parentSessionId = "p", reason = reason, startedAtMs = startedAt, endedAtMs = endedAt,
        budgetMinutes = budget, spentMinutes = spent, priorMinutes = prior, timeBudgetEnded = byTime,
    )

    private fun plan(
        r: SubAgentTermination?,
        message: String? = "go on",
        minutes: Int? = null,
        card: String? = "completed",
        elapsed: Int? = null,
        args: Int? = null,
    ) = SubAgentResume.plan(r, SubAgentResume.Ask(message, minutes), args, occupied = false, running = false, cardStatus = card, cardElapsedSeconds = elapsed)

    private fun start(p: SubAgentResume.Plan) = p as SubAgentResume.Plan.Start
    private fun refused(p: SubAgentResume.Plan) = (p as SubAgentResume.Plan.Refused).reason

    // ── who may go on ─────────────────────────────────────────────────────

    @Test fun `a finished child goes on in its session when given a message`() {
        val s = start(plan(record()))
        assertTrue(s.continuing)
        assertTrue(s.followUp)
    }

    @Test fun `a finished child with nothing to do is refused`() {
        assertEquals("message_required", refused(plan(record(), message = null)))
        assertEquals("a blank message is none", null, SubAgentResume.Ask.fromArgs(JSONObject().put("message", "  ")).message)
        val detail = (plan(record(), message = null) as SubAgentResume.Plan.Refused).detail
        assertTrue(detail, detail.contains("result stands"))
    }

    @Test fun `failed and cancelled children stay as they were`() {
        for (r in listOf(SubAgentTermination.Reason.MODEL_ERROR, SubAgentTermination.Reason.TOOL_ERROR, SubAgentTermination.Reason.CANCELLED)) {
            assertFalse("$r", SubAgentResume.answered(record(reason = r), "failed"))
            val s = start(plan(record(reason = r), card = "failed"))
            assertFalse("$r goes down the old path", s.continuing)
            assertFalse(s.followUp)
        }
    }

    @Test fun `a time-ended child that answered is still the timeout case, and needs no message`() {
        val s = start(plan(record(byTime = true, budget = 10, spent = 10), message = null))
        assertTrue(s.continuing)
        assertFalse(s.followUp)
    }

    @Test fun `a child with no record says it finished on its card`() {
        assertTrue(start(plan(null)).followUp)
        assertFalse(start(plan(null, card = "failed")).followUp)
        assertFalse("no card, nothing known", SubAgentResume.answered(null, null))
    }

    @Test fun `a card still running never reached the parent, whatever the record says`() {
        assertFalse(SubAgentResume.answered(record(), "running"))
        val s = start(plan(record(), message = null, card = "running"))
        assertFalse(s.continuing)
    }

    @Test fun `a run still alive is not sent on`() {
        val p = SubAgentResume.plan(record(), SubAgentResume.Ask("x"), null, occupied = false, running = true, cardStatus = "completed")
        assertEquals("already_running", refused(p))
    }

    // ── notice and result ─────────────────────────────────────────────────

    @Test fun `the notice says what really happened`() {
        val s = start(plan(record()))
        val text = SubAgentResume.firstMessage(s, SubAgentResume.Ask("check the tests"))
        assertTrue(text, text.contains("read the result you finished with"))
        assertTrue(text, text.contains("new time budget of ${s.minutes} min"))
        assertTrue(text, text.endsWith("check the tests"))
        assertFalse(text, text.lowercase().contains("interrupted"))
        assertFalse(text, text.contains("time ran out"))
    }

    @Test fun `the timeout and interrupted notices did not change`() {
        val timed = start(plan(record(byTime = true, budget = 10, spent = 10), message = null))
        assertTrue(SubAgentResume.firstMessage(timed, SubAgentResume.Ask()).contains("when your time ran out"))
        val lost = start(plan(record(reason = SubAgentTermination.Reason.INTERRUPTED), message = null, card = "running"))
        assertTrue(SubAgentResume.firstMessage(lost, SubAgentResume.Ask()).contains("interrupted"))
    }

    // ── the 60 minutes ────────────────────────────────────────────────────

    @Test fun `60 given and 2 used leaves 58`() {
        val r = record()
        assertEquals(2, r.usedMinutes())
        assertEquals(58, r.minutesLeft())
    }

    @Test fun `the time taken is rounded up, and never none`() {
        assertEquals(1, SubAgentResume.minutesUsed(0))
        assertEquals(1, SubAgentResume.minutesUsed(1))
        assertEquals(1, SubAgentResume.minutesUsed(min))
        assertEquals(2, SubAgentResume.minutesUsed(min + 1))
        assertEquals(1, SubAgentResume.minutesUsed(-5))
    }

    @Test fun `what the runs before used adds up`() {
        assertEquals(5, record(prior = 2, endedAt = 3 * min).usedMinutes())
    }

    @Test fun `a timeout still counts what it was given`() {
        val r = record(reason = SubAgentTermination.Reason.TIMEOUT, budget = 10, spent = 10, endedAt = 1 * min, byTime = true)
        assertEquals(10, r.usedMinutes())
        assertEquals(10, record(budget = 10, spent = 10, endedAt = min, byTime = true).usedMinutes())
    }

    @Test fun `an old record is estimated from its times, and only without them from its budget`() {
        val old = SubAgentTermination.fromJson(
            JSONObject().put("sessionId", "c").put("jobId", "j").put("reason", "completed")
                .put("startedAt", 0L).put("endedAt", 4 * min).put("budgetMinutes", 30),
        )!!
        assertEquals(4, old.usedMinutes())
        assertEquals(30, record(budget = 30, spent = 0, endedAt = null).usedMinutes())
    }

    @Test fun `a child with no record uses the card's time, then what it was given`() {
        assertEquals(58, SubAgentResume.minutesLeftWithoutRecord(90, 30))
        assertEquals(30, SubAgentResume.minutesLeftWithoutRecord(null, 30))
        assertEquals(60 - HelperRunner.DEFAULT_MINUTES, SubAgentResume.minutesLeftWithoutRecord(null, null))
        assertEquals(0, SubAgentResume.minutesLeftWithoutRecord(null, 90))
    }

    @Test fun `the default is the original budget or what is left, and asking for more is refused`() {
        assertEquals(58, start(plan(record())).minutes)
        assertEquals(2, start(plan(record())).priorMinutes)
        assertEquals(0, start(plan(record())).leftAfter)
        assertEquals("over_budget", refused(plan(record(endedAt = 50 * min), minutes = 20)))
        assertEquals("budget_used_up", refused(plan(record(endedAt = 60 * min))))
    }

    @Test fun `there is no limit on how many times it goes on`() {
        var prior = 0
        repeat(30) {
            val r = record(prior = prior, endedAt = 1 * min, budget = 10, spent = prior + 10)
            val s = start(plan(r))
            assertEquals(prior + 1, s.priorMinutes)
            prior = s.priorMinutes
        }
        assertEquals(30, prior)
    }

    @Test fun `the record survives a round trip and an old one reads`() {
        val back = SubAgentTermination.fromJson(record(prior = 7).toJson())!!
        assertEquals(7, back.priorMinutes)
        assertFalse(record(prior = 0).toJson().has("priorMinutes"))
        val old = SubAgentTermination.fromJson(JSONObject().put("sessionId", "c").put("jobId", "j").put("reason", "timeout").put("startedAt", 0L))!!
        assertEquals(0, old.priorMinutes)
    }

    private fun SubAgentTerminationStore.run(job: String, startAt: Long, endAt: Long?, budget: Int?, reason: SubAgentTermination.Reason, spent: Int) {
        begin("c", job, "p", budgetMinutes = budget, nowMs = startAt)
        if (endAt != null) end(SubAgentTermination("c", job, "p", reason, startedAtMs = startAt, endedAtMs = endAt, spentMinutes = spent))
    }

    @Test fun `runs add up through the real store`() {
        val store = SubAgentTerminationStore(null)
        store.run("j1", 0, 2 * min, 60, SubAgentTermination.Reason.COMPLETED, 60)
        assertEquals(2, store.record("c")!!.usedMinutes())
        store.run("j2", 10 * min, 13 * min, null, SubAgentTermination.Reason.COMPLETED, 12)
        val second = store.record("c")!!
        assertEquals(2, second.priorMinutes)
        assertEquals(5, second.usedMinutes())
        assertEquals("the original budget stays", 60, second.budgetMinutes)
        store.run("j3", 20 * min, 21 * min, null, SubAgentTermination.Reason.COMPLETED, 15)
        assertEquals(6, store.record("c")!!.usedMinutes())
    }

    @Test fun `a run killed while going on keeps what the runs before used`() {
        val store = SubAgentTerminationStore(null)
        store.run("j1", 0, 2 * min, 10, SubAgentTermination.Reason.COMPLETED, 10)
        store.run("j2", 5 * min, null, null, SubAgentTermination.Reason.RUNNING, 0)
        assertEquals(SubAgentTermination.Reason.RUNNING, store.record("c")!!.reason)
        assertEquals(2, store.record("c")!!.priorMinutes)
        assertEquals(10, store.record("c")!!.usedMinutes())
    }

    @Test fun `a timeout going on counts what it was given, then what it used`() {
        val store = SubAgentTerminationStore(null)
        store.begin("c", "j1", "p", budgetMinutes = 10, nowMs = 0)
        store.end(SubAgentTermination("c", "j1", "p", SubAgentTermination.Reason.TIMEOUT, startedAtMs = 0, endedAtMs = 11 * min, spentMinutes = 10, timeBudgetEnded = true))
        assertEquals(10, store.record("c")!!.usedMinutes())
        store.run("j2", 12 * min, 15 * min, null, SubAgentTermination.Reason.COMPLETED, 20)
        assertEquals(13, store.record("c")!!.usedMinutes())
    }

    // ── a result never changes ────────────────────────────────────────────

    @Test fun `which cards are held on to`() {
        for (s in listOf("completed", "timeout", "no_deliverable")) assertTrue(s, SubAgentResume.holdsFinalResult(JSONObject().put("status", s)))
        for (s in listOf("failed", "cancelled", "running", "interrupted", "")) assertFalse(s, SubAgentResume.holdsFinalResult(JSONObject().put("status", s)))
        assertTrue("a wrap-up that failed still ended by the clock", SubAgentResume.holdsFinalResult(JSONObject().put("status", "failed").put("time_budget_ended", true)))
    }

    @Test fun `source - nothing is written over the stored result when a run goes on`() {
        assertFalse(resumePath.substringBefore("registry.setCompletionHook(job.id)").contains("persistFinalDelegateResult"))
        assertFalse(vm.contains("historyToo"))
    }

    @Test fun `source - at the end the card goes back and the history stays`() {
        val kept = hook.substringAfter("if (block?.holdsFinalResult == true) {").substringBefore("val blockStatus = when")
        assertTrue(kept, kept.contains("writeDelegateBlock(toolId, block.content, block.status)"))
        assertTrue(kept, kept.contains("return@launch"))
        assertFalse(kept, kept.contains("persistFinalDelegateResult"))
        assertTrue("other runs replace as before", hook.contains("persistFinalDelegateResult(toolId, json,"))
    }

    @Test fun `source - an answer waiting in the queue stays there`() {
        assertTrue(resumePath.contains("if (plan.continuing && !plan.followUp) record?.jobId?.let(::dropQueuedResult)"))
    }

    @Test fun `source - a result going on does not say it was interrupted`() {
        assertEquals(2, Regex("wasResumed = !plan\\.continuing,").findAll(resumePath).count())
        assertFalse(hook.contains("wasResumed = true"))
    }

    @Test fun `source - a run killed while going on is still found`() {
        assertEquals(3, Regex("if \\(!isLostChild\\(o, childId\\)\\) continue").findAll(vm).count())
        val lost = vm.substringAfter("private fun isLostChild(").substringBefore("\n    }\n")
        assertTrue(lost, lost.contains("Reason.RUNNING"))
        assertTrue(lost, lost.contains("Reason.INTERRUPTED"))
        assertFalse("reading must not close the record", lost.contains("resolved("))
    }

    @Test fun `source - resume with no id still means the interrupted ones only`() {
        val entry = vm.substringAfter("private fun executeResumeAgents(").substringBefore("val candidates = interruptedChildIds")
        assertTrue(entry, entry.contains("wanted.ifEmpty { null }?.let(::delegateBlockOf)"))
        assertTrue(entry, entry.contains("wanted.ifEmpty { null }?.let(store::record)"))
    }

    @Test fun `source - a run going on keeps the original budget on record`() {
        assertTrue(resumePath.contains("budgetMinutes = budgetMinutes.takeUnless { plan.continuing }"))
    }

    @Test fun `the tool text says it, as on iOS`() {
        assertTrue(tools.contains("continue one that timed out, or give one that finished more to do (`message` required); each goes on in the same session with all its context and within the 60 minute total;"))
        assertTrue(tools.contains("action=resume: what the sub agent should do next, required for one that finished. action=steer: required."))
        assertTrue(tools.contains("The child_session_id of one sub agent to send on (interrupted, out of time, or finished)."))
        assertTrue("the max_minutes sentence stands", tools.contains("how to send it on with action=resume."))
    }
}
