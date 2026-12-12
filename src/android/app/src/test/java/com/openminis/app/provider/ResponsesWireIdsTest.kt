package com.openminis.app.provider

import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.provider.openai.OpenAIProvider
import com.openminis.app.provider.openai.ResponsesWireIds
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261102-10] A long session that reached GPT over the Responses API was
 * refused on every retry with
 *     400 Invalid 'input[11].id': 'fc_syn_shell_execute:3'
 * The upstream's call id `shell_execute:3` went straight into the item id.
 * OpenAI takes letters, digits, underscores and dashes, and the item id has to
 * start with `fc`. These tests read what the real provider puts on the wire.
 */
class ResponsesWireIdsTest {

    private lateinit var server: MockWebServer

    @Before fun setUp() { server = MockWebServer(); server.start() }
    @After fun tearDown() { server.shutdown() }

    private val itemId = Regex("^fc_[A-Za-z0-9_-]+$")
    private val callId = Regex("^[A-Za-z0-9_-]+$")

    private fun use(id: String) = AgentContentPart.ToolUse(id, "shell_execute", JSONObject().put("command", "ls"))
    private fun res(id: String) = AgentContentPart.ToolResult(id, "shell_execute", "ok")
    private fun assistant(vararg ids: String) =
        LLMMessage(LLMMessage.Role.ASSISTANT, "", contentParts = ids.map(::use))
    private fun results(vararg ids: String) =
        LLMMessage(LLMMessage.Role.USER, "", contentParts = ids.map(::res))

    private fun rounds(ids: List<String>): List<LLMMessage> =
        listOf(LLMMessage(LLMMessage.Role.USER, "go")) +
            ids.flatMap { listOf(assistant(it), results(it)) } +
            LLMMessage(LLMMessage.Role.USER, "next")

    private fun model() = LLMModel(id = "gpt-5", displayName = "GPT-5", provider = "test", supportsReasoning = false)

    private fun provider(base: String = "https://example.invalid/v1") =
        OpenAIProvider(apiKey = "test-key", model = model(), basePath = base, useResponsesAPI = true)

    private fun built(messages: List<LLMMessage>): List<JSONObject> {
        val input = provider().buildResponsesAPIBody(
            messages = messages, systemPrompt = null, maxTokens = 1024, stream = false,
        ).getJSONArray("input")
        return (0 until input.length()).map { input.getJSONObject(it) }
    }

    /** The request as serialized and sent, not as built. */
    private fun sent(messages: List<LLMMessage>): List<JSONObject> {
        server.enqueue(MockResponse().setHeader("Content-Type", "text/event-stream").setBody("data: [DONE]\n\n"))
        val provider = provider(server.url("/v1").toString().trimEnd('/'))
        runCatching {
            runBlocking {
                provider.streamMessageClamped(
                    messages = messages, systemPrompt = null, maxTokens = 256, temperature = null,
                    imageParts = emptyList(), tools = emptyList(), thinkingLevel = ThinkingLevel.OFF,
                ).toList()
            }
        }
        val input = JSONObject(server.takeRequest().body.readUtf8()).getJSONArray("input")
        return (0 until input.length()).map { input.getJSONObject(it) }
    }

    private fun List<JSONObject>.calls() = filter { it.optString("type") == "function_call" }
    private fun List<JSONObject>.outputs() = filter { it.optString("type") == "function_call_output" }

    private fun assertLegal(items: List<JSONObject>) {
        for (call in items.calls()) {
            assertTrue("item id ${call.getString("id")}", itemId.matches(call.getString("id")))
            assertTrue("item id length ${call.getString("id")}", call.getString("id").length <= 64)
            assertTrue("call_id ${call.getString("call_id")}", callId.matches(call.getString("call_id")))
            assertTrue("call_id length ${call.getString("call_id")}", call.getString("call_id").length <= 64)
        }
        for (out in items.outputs()) {
            assertTrue("output call_id ${out.getString("call_id")}", callId.matches(out.getString("call_id")))
        }
        assertEquals(
            "every output answers a call under the id the call went out with",
            items.calls().map { it.getString("call_id") }.toSet(),
            items.outputs().map { it.getString("call_id") }.toSet(),
        )
    }

    @Test
    fun `the reported history goes out with a legal id at the reported position`() {
        val ids = listOf(
            "call_00_T2wGaOpalSfEj4bEk1i60736",
            "call_00_8r4cc3mc8vr94dkznjy7lf5l",
            "call_00_abcdefghijklmnopqrstuvwx",
            "shell_execute:3",
        )
        // The filler reaches the report's index 11 on a history of this shape.
        val messages = listOf(LLMMessage(LLMMessage.Role.USER, "a"), LLMMessage(LLMMessage.Role.USER, "b")) + rounds(ids)
        val items = sent(messages)
        assertLegal(items)
        val reported = items.calls().last()
        assertEquals("shell_execute-3", reported.getString("call_id"))
        assertEquals("fc_syn_shell_execute-3", reported.getString("id"))
        assertEquals(reported.getString("call_id"), items.outputs().last().getString("call_id"))
    }

    @Test
    fun `kimi's own shape and non-ascii ids are legal once sent`() {
        val items = sent(rounds(listOf("functions.shell_execute:3", "中文", "::", "a b/c")))
        assertLegal(items)
        assertEquals(4, items.calls().map { it.getString("call_id") }.toSet().size)
    }

    @Test
    fun `a captured item id that is not a legal fc_ id is replaced`() {
        for (bad in listOf("msg_123", "fc_bad:id", "fc_", "item.1", "")) {
            val items = built(rounds(listOf("call_a|$bad")))
            assertLegal(items)
            assertEquals("fc_syn_call_a", items.calls().single().getString("id"))
            assertEquals("call_a", items.calls().single().getString("call_id"))
        }
    }

    @Test
    fun `legal ids stay byte for byte`() {
        val cases = listOf(
            "call_abc123def456ghi789jkl012" to "fc_syn_abc123def456ghi789jkl012",
            "call_2" to "fc_syn_call_2",
            "call-x_9|fc_0a1B-2_c" to "fc_0a1B-2_c",
        )
        for ((raw, id) in cases) {
            val call = built(rounds(listOf(raw))).calls().single()
            assertEquals(id, call.getString("id"))
            assertEquals(raw.substringBefore('|'), call.getString("call_id"))
        }
    }

    @Test
    fun `a result stored without its item id still answers the call`() {
        val items = built(
            listOf(
                LLMMessage(LLMMessage.Role.USER, "go"),
                assistant("shell_execute:3|fc_ok"),
                results("shell_execute:3"),
                LLMMessage(LLMMessage.Role.USER, "next"),
            ),
        )
        assertLegal(items)
        assertEquals("fc_ok", items.calls().single().getString("id"))
    }

    @Test
    fun `an id that sanitizes onto a legal one never takes it, whatever the order`() {
        for (order in listOf(listOf("x:1", "x-1"), listOf("x-1", "x:1"))) {
            val items = built(rounds(order))
            assertLegal(items)
            val byOrder = items.calls().map { it.getString("call_id") }
            assertEquals(2, byOrder.toSet().size)
            assertEquals("x-1", byOrder[order.indexOf("x-1")])
        }
    }

    @Test
    fun `calls sharing their last 24 characters get separate item ids`() {
        val tail = "t".repeat(24)
        val items = built(rounds(listOf("aaa$tail", "bbb$tail")))
        assertLegal(items)
        assertEquals(2, items.calls().map { it.getString("id") }.toSet().size)
    }

    @Test
    fun `long ids that share their first 64 characters stay apart`() {
        val head = "c".repeat(64)
        val items = built(rounds(listOf(head + "1", head + "2")))
        assertLegal(items)
        assertEquals(2, items.calls().map { it.getString("call_id") }.toSet().size)
    }

    @Test
    fun `parallel calls sharing a call_id keep their own captured item ids`() {
        val history = listOf(
            LLMMessage(LLMMessage.Role.USER, "go"),
            assistant("a:1|fc_1", "a:1|fc_2"),
            results("a:1|fc_1", "a:1|fc_2"),
            LLMMessage(LLMMessage.Role.USER, "next"),
        )
        val ids = ResponsesWireIds(history)
        assertEquals("fc_1", ids.itemId("a:1", "fc_1"))
        assertEquals("fc_2", ids.itemId("a:1", "fc_2"))
        // On the wire one call_id may appear once (#512: DeepSeek 400
        // "Duplicate 'call_id'"), so ResponsesToolPairing keeps the first call.
        val items = built(history)
        assertEquals(listOf("fc_1"), items.calls().map { it.getString("id") })
        assertEquals(listOf("a-1"), items.calls().map { it.getString("call_id") })
    }

    @Test
    fun `pairing repair works on the rewritten ids`() {
        val orphan = built(
            listOf(
                LLMMessage(LLMMessage.Role.USER, "go"),
                results("gone:1"),
                assistant("a:1"),
                results("a:1", "a:1"),
                assistant("b:2"),
                LLMMessage(LLMMessage.Role.USER, "next"),
                assistant("c:3"),
            ),
        )
        assertEquals(listOf("a-1", "b-2", "c-3"), orphan.calls().map { it.getString("call_id") })
        // [FIX-261114-47] The trailing call is answered too: the endpoint
        // refuses a request that ends on calls.
        assertEquals(listOf("a-1", "b-2", "c-3"), orphan.outputs().map { it.getString("call_id") })
    }

    @Test
    fun `rewritten ids do not change between rebuilds`() {
        val history = rounds(listOf("shell_execute:3", "x:1", "x-1", "中文"))
        assertEquals(built(history).map { it.toString() }, built(history).map { it.toString() })
    }

    @Test
    fun `the stored history keeps the raw ids`() {
        val history = rounds(listOf("shell_execute:3"))
        built(history)
        val stored = history.flatMap { it.contentParts }.filterIsInstance<AgentContentPart.ToolUse>().single()
        assertEquals("shell_execute:3", stored.id)
        assertFalse(stored.id.contains('-'))
    }
}
