package com.openminis.app.agent.jobs

import com.openminis.app.agent.jobs.SubAgentTermination.Delivery
import com.openminis.app.agent.jobs.SubAgentTermination.Reason
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.ProductionSources
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261119-03] A sub agent whose last reply was cut off at the model's
 * output token limit. Field report: three of five children had read all their
 * files and were cut while writing the final table; the parent was told
 * `failed` and got none of it.
 */
class SubAgentOutputTruncatedTest {
    private val truncatedNotice = "Response truncated (max tokens reached)"

    private fun msg(role: LLMMessage.Role, text: String = "", tool: Boolean = false, result: Boolean = false): LLMMessage {
        val parts = buildList<AgentContentPart> {
            if (text.isNotEmpty()) add(AgentContentPart.Text(text))
            if (tool) add(AgentContentPart.ToolUse("t1", "file_read", JSONObject()))
            if (result) add(AgentContentPart.ToolResult("t1", "file_read", "out"))
        }
        return LLMMessage(role, text, contentParts = parts)
    }

    private val readThenTable = listOf(
        msg(LLMMessage.Role.USER, "task"),
        msg(LLMMessage.Role.ASSISTANT, tool = true),
        msg(LLMMessage.Role.USER, result = true),
        msg(LLMMessage.Role.ASSISTANT, "| ch | name |\n| 1 | a |\n| 2 | b"),
    )
    private val readThenNothing = readThenTable.dropLast(1) + msg(LLMMessage.Role.ASSISTANT)

    private fun termination(
        history: List<LLMMessage>, result: String, truncated: Boolean, budget: Boolean = false, loop: String = "failed",
    ) = HelperRunner.terminationOf(
        "C", "job", "parent", loop, budget, truncatedNotice, history, result,
        SubAgentToolSnapshot("file_read \"ch19\"", "success", "…"), false, Delivery.INLINE, nowMs = 1000,
        outputTruncated = truncated,
    )

    private fun end(truncated: Boolean, hasFinal: Boolean, loop: String = "completed", budget: Boolean = false) =
        SubAgentTerminationRules.classify(
            SubAgentRunEnd(loop, budgetExpired = budget, errorText = truncatedNotice, hasFinalAnswer = hasFinal, outputTruncated = truncated),
        )

    @Test fun `a reply cut at the output limit is its own reason, with or without text`() {
        assertEquals(Reason.OUTPUT_TRUNCATED to SubAgentTerminationRules.OUTPUT_TRUNCATED_WITH_TEXT, end(truncated = true, hasFinal = true))
        assertEquals(Reason.OUTPUT_TRUNCATED to SubAgentTerminationRules.OUTPUT_TRUNCATED_NO_TEXT, end(truncated = true, hasFinal = false))
        assertEquals("output_truncated", Reason.OUTPUT_TRUNCATED.wire)
        assertEquals(Reason.OUTPUT_TRUNCATED, Reason.fromWire("output_truncated"))
        // Without the loop's flag nothing changes: the notice alone is an error text.
        assertEquals(Reason.MODEL_ERROR, end(truncated = false, hasFinal = false).first)
        assertEquals(Reason.COMPLETED, end(truncated = false, hasFinal = true).first)
    }

    @Test fun `a stop or a time cut still outranks the truncation`() {
        assertEquals(Reason.CANCELLED, end(truncated = true, hasFinal = true, loop = "cancelled").first)
        assertEquals(Reason.TIMEOUT, end(truncated = true, hasFinal = true, loop = "timeout").first)
        // A cut wrap-up turn stays a timeout and says what happened to it.
        val (reason, detail) = end(truncated = true, hasFinal = true, budget = true)
        assertEquals(Reason.TIMEOUT, reason)
        assertTrue(detail!!.contains("wrap-up reply was cut off"))
        assertEquals(Reason.TIMEOUT, end(truncated = true, hasFinal = false, budget = true).first)
    }

    @Test fun `the text written before the cut reaches the parent, marked partial`() {
        val table = "| ch | name |\n| 1 | a |\n| 2 | b"
        val t = termination(readThenTable, table, truncated = true)
        assertEquals(Reason.OUTPUT_TRUNCATED, t.reason)
        assertTrue(t.partialOutputAvailable)
        // Before the fix this exact run was recorded `completed` with no partial flag.
        val before = termination(readThenTable, table, truncated = false)
        assertEquals(Reason.COMPLETED, before.reason)
        assertFalse(before.partialOutputAvailable)

        val status = HelperRunner.reportedStatus("failed", table, t)
        val json = JSONObject(
            HelperRunner.resultJson(
                status, table, "m", HelperModelTier.PRIMARY, "primary", 21, 120_000, "C", "job", "Summary: …",
                errorText = truncatedNotice, termination = t,
            ),
        )
        assertEquals("failed", json.getString("status"))
        assertEquals("output_truncated", json.getString("termination_reason"))
        assertTrue(json.getBoolean("partial_output_available"))
        val result = json.getString("result")
        assertTrue(result, result.startsWith(SubAgentTerminationRules.NO_ANSWER_NOTE_PREFIX + " - termination_reason=output_truncated"))
        assertTrue(result, result.contains("The reply as far as it got follows below; it is incomplete"))
        assertTrue(result, result.contains("action=\"resume\", child_session_id=\"C\""))
        assertTrue(result, result.contains("continue from exactly where its text stops"))
        assertTrue("the whole partial text follows the note", result.endsWith("\n" + table))
    }

    @Test fun `a cut before any text hands over the progress digest`() {
        val digest = SubAgentTerminationRules.PROGRESS_REPORT_HEADER + "\n- file_read → success: …"
        val t = termination(readThenNothing, digest, truncated = true)
        assertEquals(Reason.OUTPUT_TRUNCATED, t.reason)
        assertEquals(SubAgentTerminationRules.OUTPUT_TRUNCATED_NO_TEXT, t.detail)
        assertTrue(t.partialOutputAvailable)
        val text = SubAgentTerminationRules.helperResultText(digest, t)
        assertTrue(text, text.contains("Its progress up to that point follows below."))
        assertFalse(text, text.contains("The reply as far as it got"))
        assertTrue(text, text.endsWith("\n" + digest))
    }

    @Test fun `a used-up total says so and does not offer resume`() {
        val t = termination(readThenTable, "x", truncated = true).copy(spentMinutes = 60)
        assertTrue(SubAgentTerminationRules.nextStepAdvice(t).contains("cannot be resumed"))
    }

    @Test fun `source - the loop's max_tokens exit feeds the record`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val exit = vm.substringAfter("StopReasons.isMaxTokens(turnFinishReason) && !closingRequestDue")
            .substringBefore("stopDiagExit = \"max-tokens\"")
        assertTrue(exit.contains("helperOutputTruncated = helperConfig != null"))
        assertTrue("a new loop reports its own ending", vm.contains("        helperOutputTruncated = false\n"))
        assertTrue(vm.contains("outputTruncated = childVm.helperOutputTruncated,"))
        assertTrue(ProductionSources.read("agent/jobs/HelperRunner.kt").contains("outputTruncated = outputTruncated,"))
    }
}
