package com.openminis.app.agent.jobs

import com.openminis.app.ProductionSources
import com.openminis.app.agent.jobs.SubAgentTermination.Reason
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261114-21] `subagent_task action=status` after a cancel. A cancelled job
 * is closed with no result text, and status showed `result` only when there
 * was one - so after the parent (or the user, with Stop) cancelled a sub agent,
 * the row said nothing about what it had done or how to go on. It now carries
 * what the finished callback carries for every other ending without an answer:
 * the termination note, the way to resume and the app's progress digest.
 * Port of iOS d29bf28c1 (SubAgentTerminationRules.statusResult).
 */
class SubAgentStatusAfterCancelTest {

    private val rules = SubAgentTerminationRules

    private fun term(reason: Reason, jobId: String = "j1") = SubAgentTermination(
        "child-1", jobId, "parent", reason, lastTool = "shell_execute \"build\"",
        lastToolStatus = "success", startedAtMs = 0, endedAtMs = 60_000,
    )

    private val digest = rules.PROGRESS_REPORT_HEADER + "\nSteps: 4 tool calls\n- shell_execute: ok"

    @Test
    fun `a cancelled job's row carries the note, the way to resume and the progress`() {
        var asked = 0
        val r = rules.statusResult("cancelled", null, "j1", term(Reason.CANCELLED)) { asked++; digest }!!
        assertEquals(1, asked)
        assertTrue(r, r.contains("termination_reason=cancelled"))
        assertTrue(r, r.contains("Last tool: shell_execute \"build\" → success."))
        assertTrue(r, r.contains("action=\"resume\", child_session_id=\"child-1\""))
        assertTrue(r, r.contains("Its progress up to that point follows below."))
        assertTrue(r, r.endsWith(digest))
        // Exactly what the finished callback hands over for the same ending.
        assertEquals(rules.helperResultText(digest, term(Reason.CANCELLED).copy(partialOutputAvailable = true)), r)
    }

    @Test
    fun `no progress on record - the note alone, and text the run left is kept`() {
        val bare = rules.statusResult("cancelled", "", "j1", term(Reason.CANCELLED)) { "" }!!
        assertEquals(rules.noAnswerNote(term(Reason.CANCELLED)), bare)
        var asked = 0
        val partial = rules.statusResult("failed", "half an answer", "j1", term(Reason.MODEL_ERROR)) { asked++; digest }!!
        assertEquals("the stored text is used, the digest is not assembled", 0, asked)
        assertTrue(partial.endsWith("\nhalf an answer"))
        assertTrue(partial.contains("termination_reason=model_error"))
    }

    @Test
    fun `an answered job and a running one are as before`() {
        var asked = 0
        val progress = { asked++; digest }
        assertEquals("the answer", rules.statusResult("done", "the answer", "j1", term(Reason.COMPLETED), progress))
        assertEquals("x".repeat(2000), rules.statusResult("done", "x".repeat(5000), "j1", null, progress))
        assertNull(rules.statusResult("done", null, "j1", null, progress))
        assertNull("running: no result yet", rules.statusResult("running", "text", "j1", term(Reason.CANCELLED), progress))
        assertNull(rules.statusResult("pending", null, "j1", term(Reason.CANCELLED), progress))
        // A record of another run of the same child (a later resume), or one still running, is not this job's.
        assertNull(rules.statusResult("cancelled", null, "j1", term(Reason.CANCELLED, jobId = "j2"), progress))
        assertNull(rules.statusResult("cancelled", null, "j1", term(Reason.RUNNING), progress))
        assertEquals(0, asked)
    }

    @Test
    fun `a long digest is cut at the progress limit, not the answer limit`() {
        val long = rules.PROGRESS_REPORT_HEADER + "\n" + "y".repeat(20_000)
        val r = rules.statusResult("cancelled", null, "j1", term(Reason.CANCELLED)) { long }!!
        assertEquals(rules.STATUS_PROGRESS_CHARS, r.length)
        assertEquals(8000, rules.STATUS_PROGRESS_CHARS)
        assertEquals(2000, rules.STATUS_RESULT_CHARS)
    }

    @Test
    fun `status goes through the rule and names how the run ended - cancel itself is untouched`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val status = vm.substringAfter("private fun executeAgentStatus(argsJson: String): ToolExecutionResult {")
            .substringBefore("\n    /**\n     * [FEAT-261028-04] `subagent_task action=extend`")
        assertTrue(status.contains("SubAgentTerminationRules.statusResult("))
        assertTrue(status.contains("d.put(\"termination_reason\", "))
        assertFalse("the old line is gone", status.contains("job.resultText?.let { d.put(\"result\", it.take(2000)) }"))
        // The digest is the one the finished callback uses, read from the stored transcript.
        assertTrue(status.contains("hr.progressReport("))
        // A silent stop still sends no callback: cancel closes the job with no result, as before.
        val reg = ProductionSources.read("agent/jobs/AgentJobRegistry.kt")
        assertTrue(reg.contains("finish(jobId, AgentJobState.CANCELLED, null)"))
    }
}
