package com.openminis.app.agent

import com.openminis.app.ProductionSources
import com.openminis.app.browser.BrowserAction
import com.openminis.app.browser.BrowserActionInput
import com.openminis.app.data.model.AgentToolDefinition
import com.openminis.app.data.model.AgentToolParam
import com.openminis.app.ui.chat.ChatViewModel
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261105-01] Some GLM-family serving stacks leave raw
 * `<arg_key>K</arg_key><arg_value>V` markup inside a tool argument string.
 * Owner decision (option C): only the error of a call that ALREADY failed
 * argument validation changes; arguments, tool results and any call that
 * passes validation are left exactly as sent. Mirrors iOS
 * ToolArgMarkupHintTests and Windows preflight tests.
 */
class ToolArgMarkupHintTest {

    private val leaked = JSONObject().put("action", "execute_js<arg_key>script</arg_key><arg_value>return 1</arg_value>")

    @Test
    fun `hint is appended to a validation error keeping the original text`() {
        val error = "Error: Invalid browser_use input. Required: 'action' parameter."
        val hinted = ToolArgMarkupHint.appending(error, "browser_use", leaked, null)
        assertEquals(
            "Error: Invalid browser_use input. Required: 'action' parameter. " +
                "The arguments contain raw <arg_key>/<arg_value> markup; resend each one as its own JSON field.",
            hinted,
        )
        assertEquals("appended once", hinted, ToolArgMarkupHint.appending(hinted, "browser_use", leaked, null))
    }

    @Test
    fun `markup in a key, a nested value or only the raw stream counts`() {
        val error = "Error: Missing required 'command' parameter"
        val cases = listOf(
            JSONObject("""{"tool_title<arg_key>command</arg_key>":"ls"}""") to null,
            JSONObject("""{"a":[{"b":"<arg_value>x"}]}""") to null,
            JSONObject() to """{"command<arg_key>x""",
        )
        for ((args, raw) in cases) {
            assertTrue(
                "$args $raw",
                ToolArgMarkupHint.appending(error, "shell_execute", args, raw).endsWith(ToolArgMarkupHint.TEXT),
            )
        }
        // Android's unknown-tool answer is a validation error too.
        assertTrue(
            ToolArgMarkupHint.appending("Unknown tool: browser_use<arg_key>action", "browser_use<arg_key>action", null, null)
                .endsWith(ToolArgMarkupHint.TEXT),
        )
    }

    @Test
    fun `preflight refusal gets the hint`() {
        val refusal = "Error: Tool call rejected before execution. Tool 'shell_execute' is missing required parameter(s): command."
        val args = JSONObject().put("tool_title", "List<arg_key>command</arg_key><arg_value>ls</arg_value>")
        assertEquals("$refusal ${ToolArgMarkupHint.TEXT}", ToolArgMarkupHint.appending(refusal, "shell_execute", args, null))
    }

    @Test
    fun `runtime failures and clean arguments are left alone`() {
        val runtime = "Error: JavaScript timed out after 5s."
        assertEquals(runtime, ToolArgMarkupHint.appending(runtime, "browser_use", leaked, null))
        val clean = "Error: Missing required 'path' parameter"
        assertEquals(clean, ToolArgMarkupHint.appending(clean, "file_read", JSONObject().put("path", ""), """{"path":""}"""))
    }

    /**
     * A valid execute_js whose script holds literal `<arg_key>` text is parsed
     * with the script untouched and passes preflight, so it runs as sent; the
     * hint path is only reached by a failed call.
     */
    @Test
    fun `valid call with literal markup runs untouched`() {
        val script = "return '<arg_key>k</arg_key><arg_value>v</arg_value>'"
        val json = JSONObject().put("action", "execute_js").put("script", script)
        val input = BrowserActionInput.parse(json.toString())!!
        assertEquals(BrowserAction.EXECUTE_JS, input.action)
        assertEquals(script, input.script)
        val browser = AgentToolDefinition(
            name = "browser_use",
            description = "Browser",
            parameters = mapOf(
                "action" to AgentToolParam(type = "string", description = "Action"),
                "script" to AgentToolParam(type = "string", description = "Script"),
            ),
            required = listOf("action"),
        )
        assertNull(ChatViewModel.preflightValidateToolCallImpl("browser_use", json, listOf(browser)))
        // The leaked shape still fails to parse; the turn adds the hint.
        assertNull(BrowserActionInput.parse(leaked.toString()))
    }

    /** Both places a call fails validation route the error through the helper. */
    @Test
    fun `the tool loop routes refusals and failed results through the helper`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val preflight = vm.indexOf("val preflightError = preflightValidateToolCall(name, args, agentTools)")
        assertTrue(preflight > 0)
        val refusal = vm.indexOf("ToolArgMarkupHint.appending(", preflight)
        assertTrue("preflight refusal", refusal in preflight..vm.indexOf("return@withPermit", preflight))
        val run = vm.indexOf("executeTool(name, argsStr, id, allToolBlocks, assistantId, accumulatedText) }")
        val failed = vm.indexOf("ToolArgMarkupHint.appending(", run)
        assertTrue("failed result", run > 0 && failed in run..vm.indexOf("toolLoopDetector.record(", run))
    }
}
