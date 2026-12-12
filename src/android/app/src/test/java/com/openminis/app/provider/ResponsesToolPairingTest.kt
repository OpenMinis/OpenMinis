package com.openminis.app.provider

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.provider.openai.OpenAIProvider
import com.openminis.app.provider.openai.ResponsesToolPairing
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-responses-orphan-tool-output] + [T-android-responses-tool-id-normalize]
 * Ports of iOS bc142f750 / ffbed35ca.
 *
 * Field report (iOS): every send failed with
 *   No tool call found for function call output with call_id call_… .
 * and kept failing on every retry and fallback model until the chat was
 * cleared, because the Responses request is rebuilt from the same history each
 * time and nothing checked its tool pairing.
 *
 * The wire tests drive the real OpenAIProvider.buildResponsesAPIBody.
 */
class ResponsesToolPairingTest {

    private val model = LLMModel(id = "gpt-5", displayName = "GPT-5", provider = "test")

    private fun provider() = OpenAIProvider(apiKey = "k", model = model,
        basePath = "https://example.invalid/v1", useResponsesAPI = true)

    private fun use(id: String, name: String = "shell_execute") =
        AgentContentPart.ToolUse(id = id, name = name, input = JSONObject())

    private fun res(id: String, name: String = "shell_execute", content: String = "ok $id") =
        AgentContentPart.ToolResult(id = id, name = name, content = content)

    private fun assistant(vararg parts: AgentContentPart) =
        LLMMessage(role = LLMMessage.Role.ASSISTANT, content = "", contentParts = parts.toList())

    private fun results(vararg parts: AgentContentPart) =
        LLMMessage(role = LLMMessage.Role.USER, content = "", contentParts = parts.toList())

    private fun user(text: String) = LLMMessage(LLMMessage.Role.USER, text)

    /** One token per input item: fc:<call>, out:<call>, or the item's role. */
    private fun wire(messages: List<LLMMessage>): List<String> {
        val input = provider().buildResponsesAPIBody(messages = messages, systemPrompt = null,
            maxTokens = 1024, stream = false).getJSONArray("input")
        return tokens(input)
    }

    private fun tokens(input: JSONArray): List<String> = (0 until input.length()).map { i ->
        val item = input.getJSONObject(i)
        when (item.optString("type")) {
            "function_call" -> "fc:" + item.getString("call_id")
            "function_call_output" -> "out:" + item.getString("call_id")
            else -> item.optString("role")
        }
    }

    private fun outputs(messages: List<LLMMessage>): List<JSONObject> {
        val input = provider().buildResponsesAPIBody(messages = messages, systemPrompt = null,
            maxTokens = 1024, stream = false).getJSONArray("input")
        return (0 until input.length()).map { input.getJSONObject(it) }
            .filter { it.optString("type") == "function_call_output" }
    }

    // ── on the wire ───────────────────────────────────────────────────────

    @Test
    fun `a stranded tool result never reaches the wire`() {
        // The reported shape: a result whose call is gone from the history.
        val seq = wire(listOf(
            user("hi"),
            results(res("call_gone|fc_gone")),
            user("next"),
        ))
        assertFalse("orphan output sent: $seq", seq.any { it.startsWith("out:") })
    }

    @Test
    fun `a call answered twice is sent with its first output only`() {
        val msgs = listOf(
            user("hi"),
            assistant(use("call_a|fc_a")),
            results(res("call_a|fc_a", content = "first")),
            results(res("call_a", content = "second")),
            user("next"),
        )
        val outs = outputs(msgs)
        assertEquals(1, outs.size)
        assertEquals("first", outs.single().getString("output"))
    }

    @Test
    fun `an unanswered call mid-history gets a placeholder after the whole call run`() {
        // Two parallel calls; only the second was answered, then the chat went on.
        val seq = wire(listOf(
            user("hi"),
            assistant(use("call_a|fc_a"), use("call_b|fc_b")),
            results(res("call_b|fc_b")),
            user("next"),
        ))
        // [FIX-261114-47] The real output first, then the placeholder.
        assertEquals(listOf("user", "fc:call_a", "fc:call_b", "out:call_b", "out:call_a", "user"), seq)
    }

    @Test
    fun `a request that ends on calls gets placeholders`() {
        // [FIX-261114-47] The endpoint refuses a request that ends on calls
        // ("No tool output found for tool call"), so the run is answered.
        val seq = wire(listOf(user("hi"), assistant(use("call_a|fc_a"), use("call_b|fc_b"))))
        assertEquals(listOf("user", "fc:call_a", "fc:call_b", "out:call_a", "out:call_b"), seq)
    }

    @Test
    fun `mixed id forms still pair on the wire`() {
        // Call stored combined, result stored with the bare call id (a model
        // switch or a relay): both are the same call on the wire.
        val seq = wire(listOf(user("hi"), assistant(use("call_a|fc_a")), results(res("call_a")), user("next")))
        assertEquals(listOf("user", "fc:call_a", "out:call_a", "user"), seq)
    }

    @Test
    fun `a well-formed history goes out unchanged`() {
        val seq = wire(listOf(
            user("hi"),
            assistant(use("call_a|fc_a"), use("call_b|fc_b")),
            results(res("call_a|fc_a"), res("call_b|fc_b")),
            user("next"),
        ))
        assertEquals(listOf("user", "fc:call_a", "fc:call_b", "out:call_a", "out:call_b", "user"), seq)
    }

    // ── the sanitizer on its own ──────────────────────────────────────────

    private fun fc(id: String) = JSONObject().put("type", "function_call").put("call_id", id).put("name", "t")
    private fun out(id: String, text: String = "ok") =
        JSONObject().put("type", "function_call_output").put("call_id", id).put("output", text)
    private fun msg(role: String) = JSONObject().put("role", role).put("content", "x")
    private fun arr(vararg items: JSONObject) = JSONArray().apply { items.forEach { put(it) } }

    @Test
    fun `nothing to repair returns the same array`() {
        val input = arr(msg("user"), fc("a"), out("a"), msg("user"))
        val r = ResponsesToolPairing.sanitize(input)
        assertSame(input, r.items)
        assertFalse(r.changed)
    }

    @Test
    fun `a placeholder lands after the run's real output, keeping outputs contiguous`() {
        val r = ResponsesToolPairing.sanitize(arr(fc("a"), fc("b"), out("b"), msg("user")))
        assertEquals(listOf("fc:a", "fc:b", "out:b", "out:a", "user"), tokens(r.items))
        assertEquals(listOf("a"), r.placeholderCalls)
        assertEquals(ResponsesToolPairing.PLACEHOLDER_OUTPUT,
            r.items.getJSONObject(3).getString("output"))
    }

    @Test
    fun `trailing calls under a reasoning head are answered too`() {
        val reasoning = JSONObject().put("type", "reasoning")
        val r = ResponsesToolPairing.sanitize(arr(msg("user"), reasoning, fc("a")))
        assertTrue(r.changed)
        assertEquals(listOf("a"), r.placeholderCalls)
    }

    @Test
    fun `distinct parallel outputs are untouched while a duplicate is dropped`() {
        val r = ResponsesToolPairing.sanitize(arr(fc("a"), fc("b"), out("a", "1"), out("b", "2"), out("a", "3"), msg("user")))
        assertEquals(listOf("fc:a", "fc:b", "out:a", "out:b", "user"), tokens(r.items))
        assertEquals(listOf("a"), r.droppedDuplicateOutputs)
        assertEquals("1", r.items.getJSONObject(2).getString("output"))
    }

    @Test
    fun `an orphan output is dropped and reported`() {
        val r = ResponsesToolPairing.sanitize(arr(msg("user"), out("gone"), msg("user")))
        assertEquals(listOf("user", "user"), tokens(r.items))
        assertEquals(listOf("gone"), r.droppedOrphanOutputs)
    }

    // ── #512: one call id in two assistant turns ──────────────────────────

    /**
     * #512 field shape: a scheduled task's prefilled call (call_sched_*) is
     * stored on two consecutive assistant turns; only the first has a result.
     * DeepSeek answered the request built from it with
     *   400 Duplicate 'call_id': call_sched_… .
     * Measured on the wire (issue §2): renaming the copy gives
     *   400 No tool output found for tool call …-2
     * and only dropping the later function_call is accepted.
     */
    private val schedHistory = listOf(
        user("go"),
        assistant(use("call_sched_228932e958e4408897d8dce7")),
        results(res("call_sched_228932e958e4408897d8dce7")),
        assistant(use("call_sched_228932e958e4408897d8dce7"), use("call-e548059e")),
        results(res("call-e548059e")),
    )

    @Test
    fun `a function_call repeated in a later turn is dropped, the first one wins`() {
        assertEquals(
            listOf("user", "fc:call_sched_228932e958e4408897d8dce7", "out:call_sched_228932e958e4408897d8dce7",
                "fc:call-e548059e", "out:call-e548059e"),
            wire(schedHistory),
        )
    }

    @Test
    fun `a duplicate call is reported and the first copy's arguments are kept`() {
        val first = fc("x").put("arguments", "{\"n\":1}")
        val again = fc("x").put("arguments", "{\"n\":2}")
        val r = ResponsesToolPairing.sanitize(arr(msg("user"), first, out("x"), again, fc("y"), out("y")))
        assertTrue(r.changed)
        assertEquals(listOf("x"), r.droppedDuplicateCalls)
        assertEquals(listOf("user", "fc:x", "out:x", "fc:y", "out:y"), tokens(r.items))
        assertEquals("{\"n\":1}", r.items.getJSONObject(1).getString("arguments"))
    }

    @Test
    fun `a duplicate call whose only output follows the copy stays answered`() {
        val r = ResponsesToolPairing.sanitize(arr(msg("user"), fc("x"), msg("user"), fc("x"), out("x")))
        // [FIX-261114-47] ...and its output moves up behind the first call.
        assertEquals(listOf("user", "fc:x", "out:x", "user"), tokens(r.items))
        assertEquals(emptyList<String>(), r.placeholderCalls)
    }

    @Test
    fun `a duplicate call in the trailing run is dropped too`() {
        val r = ResponsesToolPairing.sanitize(arr(msg("user"), fc("x"), out("x"), fc("x")))
        assertEquals(listOf("user", "fc:x", "out:x"), tokens(r.items))
    }

    @Test
    fun `chat completions path already survives the same history`() {
        // globallyDedupeToolCallIds renames the copy, ChatCompletionsToolPairing
        // then answers it with a placeholder right after its call: every call
        // id is unique and every call is answered at once.
        val body = OpenAIProvider(apiKey = "k", model = model, basePath = "https://example.invalid/v1")
            .buildRequestBody(messages = schedHistory, systemPrompt = null, maxTokens = 1024, stream = false,
                temperature = null, imageParts = emptyList())
        val msgs = body.getJSONArray("messages")
        val callIds = mutableListOf<String>()
        for (i in 0 until msgs.length()) {
            val m = msgs.getJSONObject(i)
            val calls = m.optJSONArray("tool_calls") ?: continue
            val ids = (0 until calls.length()).map { calls.getJSONObject(it).getString("id") }
            callIds += ids
            val replies = (1..ids.size).map { msgs.getJSONObject(i + it) }
            assertTrue(replies.all { it.getString("role") == "tool" })
            assertEquals(ids, replies.map { it.getString("tool_call_id") })
        }
        assertEquals(callIds.size, callIds.toSet().size)
        assertEquals(3, callIds.size)
    }

    // ── the history layer uses the same identity ─────────────────────────

    @Test
    fun `pairing key is the call id half, identity for ids without a bar`() {
        assertEquals("call_a", ToolPairing.key("call_a|fc_a"))
        assertEquals("call_a", ToolPairing.key("call_a"))
        assertEquals("toolu_01", ToolPairing.key("toolu_01"))
    }

    @Test
    fun `the builder and both history repairs go through the shared checks`() {
        val provider = ProductionSources.read("provider/openai/OpenAIProvider.kt")
        assertTrue(provider.contains("ResponsesToolPairing.sanitize(input)"))
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        // [T-ctx-builder] The sweep moved to RequestContextBuilder (ChatViewModel delegates).
        assertTrue(vm.contains("RequestContextBuilder.dropOrphanedToolParts(history, { activeSessionId })"))
        val drop = vm.substringAfter("    fun dropOrphanedToolParts(history: List<LLMMessage>, sessionId: () -> String").substringBefore("\n    }\n")
        val sanitize = vm.substringAfter("private fun sanitizeAgentHistory(").substringBefore("private fun unwrapFlowException(")
        assertTrue(drop.contains("ToolPairing.key("))
        assertTrue(sanitize.contains("ToolPairing.key("))
        assertFalse("raw-id comparison left in dropOrphanedToolParts", drop.contains("toolUseIds.add(part.id)"))
    }
}
