package com.openminis.app.agent.jobs

import com.openminis.app.ProductionSources
import com.openminis.app.data.db.MessageEntity
import com.openminis.app.sandbox.ExecutionCoordinator
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261102-12] A sub agent out of time hands back what it has, on time,
 * whatever it is doing. Fake clock and stored rows for the rules; source guards
 * for the loop, which no test here can run (see the task report).
 */
class SubAgentBudgetCutTest {
    private val t0 = 1_000_000_000L
    private fun at(s: Int) = t0 + s * 1000L
    private val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
    private val coord = ProductionSources.read("sandbox/ExecutionCoordinator.kt")

    private fun tickTo(c: SubAgentBudgetClock, from: Int, to: Int) =
        (from..to).map { it to c.tick(at(it)) }.filter { it.second != SubAgentBudgetClock.Action.NONE }

    private fun use(id: String, name: String, title: String) = JSONObject().put("type", "toolUse")
        .put("value", JSONObject().put("toolUseId", id).put("name", name).put("description", title))

    private fun res(id: String, name: String, output: String, ok: Boolean = true) = JSONObject().put("type", "toolResult")
        .put("value", JSONObject().put("toolUseId", id).put("name", name).put("output", output).put("success", ok))

    private fun text(t: String) = JSONObject().put("type", "text").put("value", t)

    private fun row(i: Int, role: String, vararg parts: JSONObject) = MessageEntity(
        id = "m$i", sessionId = "c", role = role,
        partsJson = JSONArray().also { a -> parts.forEach { p -> a.put(p) } }.toString(),
        createdAt = 0, sortOrder = i,
    )

    // ── what the tool tells the model ─────────────────────────────────────

    @Test fun `the tool description gives the times the clock cuts at`() {
        val text = ProductionSources.read("tools/AgentTools.kt")
        val patience = SubAgentBudgetClock.WRAP_UP_TOOL_PATIENCE_MS / 1000
        val grace = SubAgentBudgetClock.WRAP_UP_GRACE_MS / 1000
        assertTrue(text.contains("is stopped about $patience s after the deadline"))
        assertTrue(text.contains("and the wrap-up turn, have at most $grace s."))
        assertTrue(text.contains("how to send it on with action=resume."))
        assertFalse(text.contains("is stopped 90 s later"))
    }

    @Test fun `the expiring callback says the same, in fixed numbers so a new time fails here`() {
        val cut = "is stopped about 20 s after the deadline and the app hands in the progress so far for it; " +
            "a request already writing, and the wrap-up turn, have at most 90 s."
        val options = HelperRunner.expiringOptions("j", 5)
        assertTrue(options, options.contains("one turn without tools to write its deliverable. A model request from before the deadline that is still thinking, with no text yet, $cut The result arrives as a finished callback."))
        assertFalse(options, options.contains("then it is stopped"))
        assertTrue("the tool description reads the same", ProductionSources.read("tools/AgentTools.kt").contains(cut))
    }

    // ── a: no new tool after the deadline ─────────────────────────────────

    @Test fun `a call back after the deadline is not started, with no stop signal involved`() {
        val c = SubAgentBudgetClock(10, t0)
        val requested = tickTo(c, 599, 600).any { it.second == SubAgentBudgetClock.Action.ASK_WRAP_UP }
        assertTrue(requested)
        assertTrue(SubAgentBudgetClock.skipsTool(wrapUpRequested = requested, wrapUpRevoked = false))
        assertFalse(SubAgentBudgetClock.skipsTool(wrapUpRequested = false, wrapUpRevoked = false))
    }

    @Test fun `an extension that has not reached the loop lifts the tool gate`() {
        assertFalse(SubAgentBudgetClock.skipsTool(wrapUpRequested = true, wrapUpRevoked = true))
    }

    @Test fun `source - the gate comes before the tool runs and needs no signal`() {
        val gate = vm.indexOf("SubAgentBudgetClock.skipsTool(helperWrapUpRequested, helperWrapUpRevoked)")
        val run = vm.indexOf("val toolRun = foregroundTools.run(")
        assertTrue(gate in 1 until run)
        assertTrue(vm.substring(gate, run).contains("BUDGET_TOOL_NOT_STARTED"))
    }

    // ── d: the model call is not waited for ───────────────────────────────

    @Test fun `a child still thinking at the end of the patience is cut there, not at 90 s`() {
        val c = SubAgentBudgetClock(10, t0)
        val first = tickTo(c, 600, 700).first { it.second == SubAgentBudgetClock.Action.STOP_TOOL }
        assertEquals(620, first.first)
        assertTrue(SubAgentBudgetClock.cutsModelWait(first.second, awaitingModel = true))
        assertTrue(c.markCut())
    }

    @Test fun `the wrap-up turn and a turn already writing keep the grace`() {
        assertFalse(SubAgentBudgetClock.cutsModelWait(SubAgentBudgetClock.Action.STOP_TOOL, awaitingModel = false))
        assertFalse(SubAgentBudgetClock.cutsModelWait(SubAgentBudgetClock.Action.NONE, awaitingModel = true))
    }

    @Test fun `source - only a call that is not the wrap-up counts as awaited, and text or the end clears it`() {
        assertTrue(vm.contains("if (helperConfig != null) helperAwaitingModel = !helperWrapUpInjected"))
        assertTrue(vm.contains("if (chunk.text.isNotBlank()) helperAwaitingModel = false"))
        assertTrue(vm.contains("turnRefusalExplanation = chunk.refusalExplanation\n                        helperAwaitingModel = false"))
    }

    @Test fun `source - both watchers go through the cut, which waits for its own write`() {
        assertEquals(2, Regex("""patienceOver\(childVm, """).findAll(vm).count())
        assertEquals(2, Regex("""cutChildForBudget\(childVm, [^\n]*"\(\+grace\)"\)""").findAll(vm).count())
        assertTrue(vm.contains("childVm.cleanupPersistJob?.join()"))
        assertTrue(coord.contains("fun stopCommandsForBudget(sessionId: String)"))
        assertFalse(vm.contains("ExecutionCoordinator.stopCurrentCommand(childId)"))
        assertFalse(vm.contains("ExecutionCoordinator.stopCurrentCommand(child.id)"))
    }

    // ── b: the app's own account ──────────────────────────────────────────

    private val rows = listOf(
        row(0, "user", text("do the thing")),
        row(1, "assistant", text("Checking the build."), use("t1", "shell_execute", "Build the app")),
        row(2, "user", res("t1", "shell_execute", "BUILD SUCCESSFUL")),
        row(3, "assistant", use("t2", "file_read", "Read the log")),
        row(4, "user", res("t2", "file_read", "no such file", ok = false)),
        row(5, "assistant", use("t3", "shell_execute", "Run tests")),
        row(6, "user", res("t3", "shell_execute", SubAgentTerminationRules.BUDGET_CUT_TOOL_MARKER, ok = false)),
        row(7, "assistant", text("The build passes and half a re"), text(SubAgentTerminationRules.BUDGET_CUT_RESPONSE_MARKER)),
    )

    @Test fun `the report holds the steps, the finished tools and the words, not the cut`() {
        val r = HelperRunner.progressReport(rows, "Summary: tools shell_execute×2 · turns 4")
        assertTrue(r.startsWith(SubAgentTerminationRules.PROGRESS_REPORT_HEADER))
        assertTrue(r.contains("Summary: tools shell_execute×2 · turns 4"))
        assertTrue(r.contains("- shell_execute \"Build the app\" → success: BUILD SUCCESSFUL"))
        assertTrue(r.contains("- file_read \"Read the log\" → failed: no such file"))
        assertTrue(r.contains("Tool calls that did not finish: 1."))
        assertTrue(r.contains("Checking the build."))
        assertTrue(r.contains("The build passes and half a re"))
        assertFalse(r.contains("system-reminder"))
        assertFalse(r.contains("Run tests"))
    }

    @Test fun `thinking that left no text still hands back the tools`() {
        val r = HelperRunner.progressReport(rows.take(3), "Summary: x")
        assertTrue(r.contains("BUILD SUCCESSFUL"))
        val none = HelperRunner.progressReport(listOf(row(0, "user", text("go"))), "Summary: tools none yet")
        assertTrue(none.contains("The agent had not written any text."))
    }

    @Test fun `the report is bounded and keeps the newest`() {
        val many = (0 until 30).flatMap { i ->
            listOf(row(i * 2, "assistant", text("x".repeat(500) + i), use("t$i", "shell_execute", "step $i")),
                row(i * 2 + 1, "user", res("t$i", "shell_execute", "y".repeat(1000))))
        }
        val r = HelperRunner.progressReport(many, "Summary: x")
        assertTrue(r.contains("(18 earlier ones left out)"))
        assertTrue(r.contains("\"step 29\""))
        assertFalse(r.contains("\"step 17\""))
        assertTrue(r.contains("(older text left out)"))
        assertTrue(r.contains("x29"))
        assertTrue(r.length < 10_000)
    }

    @Test fun `the report never counts as an answer and the parent is told what it is`() {
        val r = HelperRunner.progressReport(rows, "Summary: x")
        assertFalse(SubAgentTerminationRules.isFinalAnswer(r))
        val t = SubAgentTermination(
            sessionId = "c", jobId = "j", parentSessionId = "p",
            reason = SubAgentTermination.Reason.TIMEOUT, startedAtMs = 0, partialOutputAvailable = true,
        )
        val text = SubAgentTerminationRules.helperResultText(r, t)
        assertTrue(text.contains("Its progress up to that point follows below."))
        assertFalse(text.contains("It wrote partial notes"))
        assertTrue(text.endsWith(r.trim()))
        assertTrue(SubAgentTerminationRules.helperResultText("notes", t).contains("It wrote partial notes"))
    }

    @Test fun `source - every path hands over the report, and a wrap-up that failed is covered`() {
        assertEquals(1, vm.split("registry.finish(job.id, state, childResultText(job.id, childVm, clock, rows, facts))").size - 1)
        assertEquals(1, vm.split("registry.finish(jobId, state, childResultText(jobId, childVm, clock, rows, facts))").size - 1)
        assertTrue(vm.contains("val deliverable = childResultText(job.id, childVm, clock, childRows, facts)"))
        // [PAR-261111-04] every ending without an answer, not only a time cut.
        assertTrue(vm.contains("if (stoppedByHand || answered) return facts.lastText"))
    }

    // ── c: the wording ────────────────────────────────────────────────────

    @Test fun `what a cut says names the budget and no person`() {
        for (s in listOf(
            SubAgentTerminationRules.BUDGET_CUT_RESPONSE_MARKER,
            SubAgentTerminationRules.BUDGET_CUT_TOOL_MARKER,
            SubAgentTerminationRules.BUDGET_TOOL_NOT_STARTED,
            ExecutionCoordinator.BUDGET_NOT_STARTED_OUTPUT,
        )) {
            assertTrue(s, s.contains("time budget"))
            assertFalse(s, s.contains("user", ignoreCase = true))
        }
        assertEquals("cancelled", SubAgentTerminationRules.toolResultStatus(SubAgentTerminationRules.BUDGET_CUT_TOOL_MARKER, false))
    }

    @Test fun `a command stopped by the budget reads as that until a person stops it`() {
        val sid = "budget-cut-test"
        assertFalse(ExecutionCoordinator.stoppedByBudget(sid))
        ExecutionCoordinator.stopCommandsForBudget(sid)
        assertTrue(ExecutionCoordinator.stoppedByBudget(sid))
        ExecutionCoordinator.stopCurrentCommand(sid)
        assertFalse(ExecutionCoordinator.stoppedByBudget(sid))
    }

    @Test fun `source - each stop site picks its wording`() {
        assertTrue(vm.contains("if (helperCutByBudget) {\n                        com.openminis.app.agent.jobs.SubAgentTerminationRules.BUDGET_CUT_RESPONSE_MARKER"))
        assertEquals(2, vm.split("content = cancelledToolMarker()").size - 1)
        assertTrue(vm.contains("if (ExecutionCoordinator.stoppedByBudget(activeSessionId)) {\n                ExecutionCoordinator.BUDGET_NOT_STARTED_OUTPUT"))
        assertTrue(coord.contains("val output = if (stoppedByBudget(sessionId)) BUDGET_NOT_STARTED_OUTPUT else NOT_STARTED_OUTPUT"))
        assertTrue(vm.contains("if (!helperCutByBudget) com.openminis.app.network.StreamTraceRegistry.noteUserStop()"))
    }

    // ── extend after the cut ──────────────────────────────────────────────

    @Test fun `extend after the cut is refused with its own reason`() {
        val c = SubAgentBudgetClock(10, t0)
        tickTo(c, 600, 620)
        assertTrue(c.markCut())
        assertEquals(
            SubAgentBudgetClock.Result.Refused(SubAgentBudgetClock.ExtendError.TIMED_OUT),
            c.extend(5, at(625)),
        )
        assertEquals("timed_out", SubAgentBudgetClock.ExtendError.TIMED_OUT.wire)
    }

    @Test fun `an extension that wins the race stops the cut`() {
        val c = SubAgentBudgetClock(10, t0)
        val cancelAt = tickTo(c, 600, 690).last()
        assertEquals(SubAgentBudgetClock.Action.CANCEL, cancelAt.second)
        assertTrue(c.extend(5, at(690)) is SubAgentBudgetClock.Result.Extended)
        assertFalse(c.markCut())
        assertFalse(c.isCut)
    }

    @Test fun `source - the parent is told why it cannot extend`() {
        val start = vm.indexOf("private fun extendAgent(")
        val check = vm.indexOf("live.budgetClock?.isCut == true", start)
        val finished = vm.indexOf("\"already_finished\"", start)
        assertTrue(check in start until finished)
        assertTrue(ProductionSources.read("agent/jobs/SubAgentResume.kt").contains("Too late to extend: its time budget ran out"))
    }
}
