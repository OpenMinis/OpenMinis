package com.openminis.app.provider

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.AgentToolDefinition
import com.openminis.app.data.model.AgentToolParam
import com.openminis.app.tools.FileWriteTool
import com.openminis.app.ui.chat.ChatViewModel
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261129-02] OpenMinis#630. A tool call whose JSON arguments were cut by
 * the output-token limit, and which ToolJsonRepair cannot close, must be
 * refused with a max_tokens truncation error and chunking advice - not the
 * generic "empty or missing required fields" preflight error.
 *
 * [dispatch] replays the agent loop's decision order on the pure pieces it
 * calls: provider parse (a JSON error becomes `{}`, OpenAIProvider /
 * AnthropicProvider), ToolJsonRepair, the truncated-write refusal, preflight,
 * then the max_tokens guard. The source guards at the bottom pin that the
 * loop really wires the guard that way.
 */
class TruncatedToolCallRecoveryTest {

    private fun p(type: String = "string") = AgentToolParam(type, "x")

    private val fileEdit = AgentToolDefinition(
        name = "file_edit",
        description = "Edit a file",
        parameters = mapOf("path" to p(), "old_string" to p(), "new_string" to p()),
        required = listOf("path", "old_string", "new_string"),
    )
    private val shellExecute = AgentToolDefinition(
        name = "shell_execute",
        description = "Run a shell command",
        parameters = mapOf("tool_title" to p(), "command" to p()),
        required = listOf("tool_title", "command"),
    )
    private val subagentTask = AgentToolDefinition(
        name = "subagent_task",
        description = "Delegate a task",
        parameters = mapOf("task" to p()),
        required = listOf("task"),
    )
    private val tools = listOf(FileWriteTool.definition(), fileEdit, shellExecute, subagentTask)

    private sealed class Outcome {
        data class Generic(val message: String) : Outcome()
        data class MaxTokens(val message: String) : Outcome()
        data class RepairedWriteRefused(val tag: String) : Outcome()
        data class Executed(val args: JSONObject, val repairTag: String?) : Outcome()
    }

    private fun dispatch(name: String, raw: String, finishReason: String?): Outcome {
        val args = try { JSONObject(raw) } catch (_: Exception) { JSONObject() }
        val repairs = ToolJsonRepair.repair(name, args, raw, tools)
        val tag = repairs.firstOrNull { it.startsWith("truncation+") }
        if (tag != null && ToolArgTruncation.isWriteTool(name)) return Outcome.RepairedWriteRefused(tag)
        val pre = ChatViewModel.preflightValidateToolCallImpl(name, args, tools)
            ?: return Outcome.Executed(args, tag)
        val refusal = ToolArgTruncation.maxTokensRefusal(name, finishReason, pre, raw)
        return if (refusal != null) Outcome.MaxTokens(refusal) else Outcome.Generic(pre)
    }

    private fun assertMaxTokensRefusal(o: Outcome, tool: String, expectAppend: Boolean): String {
        assertTrue("expected a max_tokens refusal, got $o", o is Outcome.MaxTokens)
        val m = (o as Outcome.MaxTokens).message
        assertTrue(m, m.startsWith("Error: This call was NOT executed."))
        assertTrue(m, m.contains("max_tokens output limit"))
        assertTrue(m, m.contains("truncated"))
        assertTrue(m, m.contains("'$tool'"))
        assertTrue(m, m.contains("Do NOT retry the same oversized"))
        assertFalse("must not be the generic preflight text", m.contains("re-issue the call with all required parameters"))
        if (expectAppend) assertTrue(m, m.contains("append=true"))
        return m
    }

    // ---- file_write tails ToolJsonRepair cannot close ----

    @Test
    fun `file_write cut mid-escape on length is refused as truncated with append advice`() {
        val raw = """{"path":"/tmp/a.md","content":"hello\"""
        val o = dispatch("file_write", raw, "length")
        val m = assertMaxTokensRefusal(o, "file_write", expectAppend = true)
        assertTrue(m, m.contains("finish_reason=length"))
        assertTrue(m, m.contains("after ${raw.length} characters"))
        assertTrue(m, m.contains("Nothing was written to disk"))
    }

    @Test
    fun `file_write cut mid-key on length is refused as truncated`() {
        assertMaxTokensRefusal(dispatch("file_write", """{"path":"/tmp/a.md","con""", "length"), "file_write", true)
    }

    @Test
    fun `file_write cut right after the colon on length is refused as truncated`() {
        assertMaxTokensRefusal(dispatch("file_write", """{"path":"/tmp/a.md","content":""", "length"), "file_write", true)
    }

    @Test
    fun `file_write cut deep inside nesting on max_tokens is refused as truncated`() {
        val raw = """{"path":"/tmp/a.md","content":"x","meta":{"a":[{"b":"c\"""
        assertMaxTokensRefusal(dispatch("file_write", raw, "max_tokens"), "file_write", true)
    }

    @Test
    fun `every max_tokens spelling triggers the guard`() {
        for (reason in listOf("length", "max_tokens", "max_output_tokens")) {
            assertMaxTokensRefusal(dispatch("file_write", """{"path":"/tmp/a.md","con""", reason), "file_write", true)
        }
    }

    @Test
    fun `file_edit cut on length gets smaller-edit advice`() {
        val m = assertMaxTokensRefusal(
            dispatch("file_edit", """{"path":"/a","old_string":"x","new_str""", "length"), "file_edit", true,
        )
        assertTrue(m, m.contains("smaller edits"))
    }

    // ---- other tools ----

    @Test
    fun `shell_execute cut mid-JSON on length is refused as truncated`() {
        val m = assertMaxTokensRefusal(
            dispatch("shell_execute", """{"tool_title":"build","comm""", "length"), "shell_execute", false,
        )
        assertTrue(m, m.contains("Nothing was run."))
        assertTrue(m, m.contains("Shorten or split the arguments"))
    }

    @Test
    fun `subagent_task cut after a backslash on length is refused as truncated`() {
        assertMaxTokensRefusal(dispatch("subagent_task", """{"task":"do it\""", "length"), "subagent_task", false)
    }

    @Test
    fun `max_tokens with no streamed tail still names the truncation`() {
        val pre = ChatViewModel.preflightValidateToolCallImpl("file_write", JSONObject(), tools)
        val m = ToolArgTruncation.maxTokensRefusal("file_write", "length", pre, null)
        assertNotNull(m)
        assertFalse(m!!, m.contains(" characters"))
        assertTrue(m, m.contains("append=true"))
    }

    // ---- no false positives ----

    @Test
    fun `same empty args on tool_calls keeps the generic preflight error`() {
        for (reason in listOf("tool_calls", "stop", "end_turn", null)) {
            val o = dispatch("file_write", """{"path":"/tmp/a.md","con""", reason)
            assertTrue("reason=$reason got $o", o is Outcome.Generic)
            assertTrue((o as Outcome.Generic).message.contains("empty arguments"))
        }
    }

    @Test
    fun `a whole call with a missing field on a length turn keeps the generic error`() {
        // [FIX-261130-04] Only the call whose own stream was cut is "truncated".
        // An earlier call in the same batch arrived whole; its missing field is
        // the model's mistake and must keep the plain error (and markup hint).
        for (raw in listOf("""{"tool_title":"t"}""", "  {}  ", """{"tool_title":"t","command":""}""")) {
            val o = dispatch("shell_execute", raw, "length")
            assertTrue("raw=$raw got $o", o is Outcome.Generic)
        }
    }

    @Test
    fun `in one cut batch only the cut call gets the truncation refusal`() {
        val whole = dispatch("shell_execute", """{"tool_title":"t"}""", "length")
        val cut = dispatch("file_write", """{"path":"/tmp/a.md","content":"hello\""", "length")
        assertTrue(whole is Outcome.Generic)
        assertTrue(cut is Outcome.MaxTokens)
    }

    @Test
    fun `isWholeJson recognises complete and cut streams`() {
        assertTrue(ToolArgTruncation.isWholeJson("""{"a":1}"""))
        assertTrue(ToolArgTruncation.isWholeJson(" [1,2] "))
        for (raw in listOf(null, "", "   ", """{"a":""", """{"a":tru""", """{"a":"b\""", """{"a":1} trailing""", "42")) {
            assertFalse("raw=$raw", ToolArgTruncation.isWholeJson(raw))
        }
    }

    @Test
    fun `genuinely missing field on a non-length turn stays generic`() {
        val o = dispatch("shell_execute", """{"tool_title":"t"}""", "tool_calls")
        assertEquals(Outcome.Generic("Tool 'shell_execute' is missing required parameter(s): command."), o)
    }

    @Test
    fun `a call that passes preflight is never refused, even on length`() {
        val o = dispatch("shell_execute", """{"tool_title":"t","command":"ls"}""", "length")
        assertTrue(o is Outcome.Executed)
        assertNull(ToolArgTruncation.maxTokensRefusal("shell_execute", "length", null, "{}"))
    }

    // ---- ToolJsonRepair behaviour is unchanged ----

    @Test
    fun `a write ToolJsonRepair closes is still refused as truncated`() {
        val raw = """{"tool_title":"t","path":"/tmp/a.md","content":"hello wor"""
        for (reason in listOf("length", "tool_calls")) {
            val o = dispatch("file_write", raw, reason)
            assertTrue("reason=$reason got $o", o is Outcome.RepairedWriteRefused)
            assertTrue((o as Outcome.RepairedWriteRefused).tag.startsWith("truncation+"))
        }
        assertTrue(ToolArgTruncation.chunkingAdvice("file_write").contains("append=true"))
    }

    @Test
    fun `a non-write call ToolJsonRepair closes still runs repaired`() {
        val o = dispatch("shell_execute", """{"tool_title":"t","command":"ls -la""", "length")
        assertTrue("got $o", o is Outcome.Executed)
        o as Outcome.Executed
        assertEquals("ls -la", o.args.getString("command"))
        assertNotNull(o.repairTag)
    }

    // ---- source guards: the agent loop wires the guard ----

    @Test
    fun `agent loop passes the turn stop reason into the truncation guard`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("val dispatchFinishReason: String? = turnFinishReason"))
        assertTrue(
            vm.contains(
                "com.openminis.app.provider.ToolArgTruncation.maxTokensRefusal(\n" +
                    "                                name, dispatchFinishReason, preflightError, chunkRing.lastOrNull(),",
            ),
        )
        assertTrue(vm.contains("val modelMessage = maxTokensRefusal ?: com.openminis.app.agent.ToolArgMarkupHint.appending("))
        assertTrue(vm.contains("com.openminis.app.provider.ToolArgTruncation.UI_MESSAGE"))
        // The repaired-write refusal shares the chunking advice.
        assertTrue(vm.contains("append(com.openminis.app.provider.ToolArgTruncation.chunkingAdvice(name))"))
        // Guard runs in the preflight-failure branch, before the generic text.
        val guard = vm.indexOf("ToolArgTruncation.maxTokensRefusal(")
        val pre = vm.indexOf("val preflightError = preflightValidateToolCall(name, args, agentTools)")
        val generic = vm.indexOf("The arguments your client sent were empty or missing required fields")
        assertTrue(pre in 0 until guard)
        assertTrue(guard < generic)
    }

    @Test
    fun `guard keys on StopReasons isMaxTokens`() {
        val src = ProductionSources.read("provider/ToolArgTruncation.kt")
        assertTrue(src.contains("if (!StopReasons.isMaxTokens(stopReason)) return null"))
        assertTrue(src.contains("if (isWholeJson(rawTail)) return null"))
    }
}
