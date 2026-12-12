package com.openminis.app.agent.jobs

import com.openminis.app.ProductionSources
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261102-14] A run the clock ended goes on in the same child. Same rules as
 * Windows `tests/subagent_deadline.rs`. Fake clock and records for the rules;
 * source guards for the view model, which no test here can run.
 */
class SubAgentResumeTest {
    private val t0 = 1_000_000_000L
    private val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")

    private fun timedOut(budget: Int? = 10, spent: Int = 10, ended: Boolean = true) = SubAgentTermination(
        sessionId = "child-1", jobId = "job-1", parentSessionId = "p",
        reason = SubAgentTermination.Reason.TIMEOUT, startedAtMs = 0,
        budgetMinutes = budget, timeBudgetEnded = ended, spentMinutes = spent,
    )

    private fun plan(
        t: SubAgentTermination?,
        ask: SubAgentResume.Ask = SubAgentResume.Ask(),
        args: Int? = null,
        occupied: Boolean = false,
        running: Boolean = false,
    ) = SubAgentResume.plan(t, ask, args, occupied, running)

    // ── going on ──────────────────────────────────────────────────────────

    @Test fun `a timed-out run goes on, marked as a continuation, with message and minutes`() {
        val ask = SubAgentResume.Ask(message = "finish the table", minutes = 7)
        val p = plan(timedOut(), ask) as SubAgentResume.Plan.Start
        assertTrue(p.continuing)
        assertEquals(7, p.minutes)
        assertEquals(43, p.leftAfter)
        val first = SubAgentResume.firstMessage(p, ask)
        assertTrue(first.contains("new time budget of 7 min"))
        assertTrue(first.endsWith("\nfinish the table"))
        assertFalse(first.contains("interrupted"))
    }

    @Test fun `a record from before the flag still counts as timed out`() {
        val old = timedOut(ended = false, spent = 0)
        assertTrue(SubAgentResume.endedByTime(old))
        assertEquals(50, old.minutesLeft())
    }

    @Test fun `a wrap-up that answered was ended by the clock too`() {
        val done = timedOut().copy(reason = SubAgentTermination.Reason.COMPLETED)
        assertTrue((plan(done) as SubAgentResume.Plan.Start).continuing)
    }

    @Test fun `a run the clock did not end is not a continuation`() {
        val lost = timedOut(ended = false).copy(reason = SubAgentTermination.Reason.INTERRUPTED)
        assertFalse(SubAgentResume.endedByTime(lost))
        assertFalse((plan(lost) as SubAgentResume.Plan.Start).continuing)
        val first = SubAgentResume.firstMessage(plan(null) as SubAgentResume.Plan.Start, SubAgentResume.Ask())
        assertEquals(HelperRunner.resumeNotice(), first)
    }

    // ── the budget ────────────────────────────────────────────────────────

    @Test fun `with no minutes it gets its original budget`() {
        assertEquals(10, (plan(timedOut()) as SubAgentResume.Plan.Start).minutes)
        assertEquals(12, (plan(timedOut(budget = null, spent = 10), args = 12) as SubAgentResume.Plan.Start).minutes)
    }

    @Test fun `with no minutes it gets what is left when that is less`() {
        val p = plan(timedOut(budget = 10, spent = 55)) as SubAgentResume.Plan.Start
        assertEquals(5, p.minutes)
        assertEquals(0, p.leftAfter)
    }

    @Test fun `runs add up, extensions included, and the total holds`() {
        val first = SubAgentBudgetClock(10, t0)
        first.extend(30, t0)
        assertEquals(40, first.lifetimeMinutes)
        val second = SubAgentBudgetClock(15, t0, priorMinutes = first.lifetimeMinutes)
        assertEquals(55, second.lifetimeMinutes)
        assertEquals(5, second.extendableMinutes)
        assertEquals(
            SubAgentBudgetClock.Result.Refused(SubAgentBudgetClock.ExtendError.BUDGET_CAP),
            second.extend(6, t0),
        )
        assertTrue(second.extend(5, t0) is SubAgentBudgetClock.Result.Extended)
        assertEquals(0, second.extendableMinutes)
    }

    @Test fun `asking for more than is left is refused and says what is`() {
        val p = plan(timedOut(spent = 50), SubAgentResume.Ask(minutes = 11)) as SubAgentResume.Plan.Refused
        assertEquals("over_budget", p.reason)
        assertTrue(p.detail.contains("Only 10 min of its 60 min"))
    }

    @Test fun `a used-up total is refused, however many runs it took`() {
        val p = plan(timedOut(spent = 60)) as SubAgentResume.Plan.Refused
        assertEquals("budget_used_up", p.reason)
        assertTrue(p.detail.contains("delegate what is left as a new task"))
    }

    @Test fun `there is no limit on the number of runs, only the total`() {
        var spent = 0
        var t = timedOut(budget = 10, spent = 0)
        var runs = 0
        // Bounded: code without the total would never refuse.
        repeat(100) {
            val p = plan(t) as? SubAgentResume.Plan.Start ?: return@repeat
            runs++
            spent = p.priorMinutes + p.minutes
            t = timedOut(budget = p.minutes, spent = spent)
        }
        assertEquals(60, spent)
        assertEquals(5, runs)
    }

    @Test fun `the total survives a begin, an end without a clock, and a reload`() {
        val file = java.io.File.createTempFile("term", ".json").also { it.delete() }
        val store = SubAgentTerminationStore(file)
        store.begin("c", "j1", "p", budgetMinutes = 10)
        store.end(timedOut().copy(sessionId = "c", jobId = "j1", spentMinutes = 25))
        store.begin("c", "j2", "p", budgetMinutes = 5)
        assertEquals(25, store.record("c")!!.spentMinutes)
        store.end(timedOut().copy(sessionId = "c", jobId = "j2", spentMinutes = 0, timeBudgetEnded = false))
        assertEquals(25, store.record("c")!!.spentMinutes)
        val back = SubAgentTerminationStore(file).record("c")!!
        assertEquals(25, back.spentMinutes)
        assertEquals("c", SubAgentTerminationStore(file).childOfJob("p", "j2"))
        val flagged = timedOut().copy(sessionId = "d")
        assertEquals(flagged, SubAgentTermination.fromJson(flagged.toJson()))
        file.delete()
    }

    // ── a tool that does not let go ───────────────────────────────────────

    @Test fun `a session still held by a stuck tool answers that it is stopping`() {
        val p = plan(timedOut(), occupied = true) as SubAgentResume.Plan.Refused
        assertEquals("still_stopping", p.reason)
        assertTrue(p.detail.contains("still stopping a command"))
    }

    @Test fun `a child already sent on is not sent again`() {
        assertEquals("already_running", (plan(timedOut(), running = true) as SubAgentResume.Plan.Refused).reason)
    }

    @Test fun `source - occupied means the turn has not ended, not just that streaming stopped`() {
        assertTrue(vm.contains("get() = _isStreaming.value || streamJob?.isCompleted == false"))
        assertTrue(vm.contains("?.getOrNull()?.helperSessionOccupied == true") || vm.contains(".getOrNull()?.helperSessionOccupied == true"))
    }

    @Test fun `source - only a registered live job counts as running, and the live one wins`() {
        val registry = ProductionSources.read("agent/jobs/AgentJobRegistry.kt")
        assertTrue(registry.contains("return jobs.firstOrNull { it.isActive } ?: jobs.firstOrNull()"))
    }

    // ── what the parent reads ─────────────────────────────────────────────

    @Test fun `a cut says it can go on, not to delegate again`() {
        val text = SubAgentTerminationRules.helperResultText("notes", timedOut())
        assertTrue(text.contains("It timed out and can be continued"))
        assertTrue(text.contains("child_session_id=\"child-1\""))
        assertTrue(text.contains("up to 50 left of its total budget"))
        assertFalse(text.contains("Re-delegate"))
    }

    @Test fun `a used-up cut says so`() {
        val text = SubAgentTerminationRules.helperResultText("", timedOut(spent = 60))
        assertTrue(text.contains("It timed out and cannot be continued"))
        assertFalse(text.contains("action=\\\"resume\\\""))
    }

    // [PAR-261111-04] A failed request no longer sends the parent back to the
    // start: it resumes the same child (iOS nextStepAdvice, Windows 47d9d7a73).
    @Test fun `a run that did not time out is told to resume, or to switch model if it keeps failing`() {
        val t = timedOut(ended = false).copy(reason = SubAgentTermination.Reason.MODEL_ERROR)
        val text = SubAgentTerminationRules.helperResultText("", t)
        assertTrue(text.contains("Recommended: resume it. The model request failed"))
        assertTrue(text.contains("another model_choice"))
        assertFalse(text.contains("Re-delegate with a narrower task"))
    }

    @Test fun `extend after the cut points at resume with the child`() {
        val d = SubAgentResume.lateExtendDetail("child-1", timedOut())
        assertTrue(d.startsWith("Too late to extend"))
        assertTrue(d.contains("action=\"resume\" and child_session_id=\"child-1\""))
        assertTrue(SubAgentResume.lateExtendDetail("child-1", timedOut(spent = 60)).contains("cannot be continued"))
    }

    @Test fun `the payload flags a run the clock ended`() {
        assertTrue(timedOut().payload().getBoolean("time_budget_ended"))
        assertFalse(timedOut(ended = false).payload().has("time_budget_ended"))
    }

    @Test fun `the continued result names the new job and what is left`() {
        val o = JSONObject(SubAgentResume.continuedJson("job-2", "child-1", 10, 40))
        assertEquals("continued", o.getString("status"))
        assertEquals("job-2", o.getString("job_id"))
        assertEquals(40, o.getInt("total_minutes_left"))
    }

    @Test fun `arguments parse, and a number given as a string counts`() {
        val a = SubAgentResume.Ask.fromArgs(JSONObject().put("message", " go ").put("minutes", "7"))
        assertEquals(SubAgentResume.Ask("go", 7), a)
        assertEquals(SubAgentResume.Ask(), SubAgentResume.Ask.fromArgs(JSONObject().put("message", "  ")))
        assertNull(SubAgentResume.Ask.fromArgs(JSONObject()).minutes)
    }

    // ── the tool text and the wiring ──────────────────────────────────────

    @Test fun `the tool tells the model about all of this`() {
        val tools = ProductionSources.read("tools/AgentTools.kt")
        assertTrue(tools.contains("a run that timed out can be continued with action=resume and its child_session_id"))
        assertTrue(tools.contains("Once a run is cut off, extend is refused: use resume."))
        assertTrue(tools.contains("continue one that timed out, or give one that finished more to do"))
        assertTrue(tools.contains("action=resume: what the sub agent should do next, required for one that finished."))
        assertTrue(tools.contains("action=resume: optional, the time budget of the run that goes on"))
        assertTrue(ProductionSources.read("agent/jobs/HelperRunner.kt").contains("Too late is not lost:"))
    }

    @Test fun `source - resume reaches a timed-out child and carries the ask, queued or not`() {
        assertTrue(vm.contains("if (record != null && resume.endedByTime(record) ||"))
        assertTrue(vm.contains("com.openminis.app.agent.jobs.SubAgentResume.firstMessage(plan, ask)"))
        assertTrue(vm.contains("com.openminis.app.agent.jobs.SubAgentBudgetClock(budgetMinutes, System.currentTimeMillis(), plan.priorMinutes)"))
        assertTrue(vm.contains("wasResumed = !plan.continuing,"))
        assertTrue(vm.contains("com.openminis.app.agent.jobs.SubAgentResume.Ask.fromArgs(JSONObject(argsJson))"))
    }

    @Test fun `source - every ending but the cancel records the clock`() {
        assertEquals(3, Regex("\\n\\s+clock = clock,\\n").findAll(vm).count())
    }
}
