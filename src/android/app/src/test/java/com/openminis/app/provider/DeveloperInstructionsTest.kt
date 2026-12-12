package com.openminis.app.provider

import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.AgentToolDefinition
import com.openminis.app.data.model.AgentToolParam
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.LLMStreamChunk
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.provider.openai.DeveloperInstructions
import com.openminis.app.provider.openai.OpenAIProvider
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * [FIX-261119-30] GPT-6.2 and newer on the Responses API: the system prompt
 * is the first input item (a developer message) and `instructions` is "";
 * older models are untouched; a refusal sends it the old way once and is
 * remembered.
 */
@RunWith(RobolectricTestRunner::class)
class DeveloperInstructionsTest {

    private lateinit var server: MockWebServer
    private val prompt = "You are Pikachu.\nLine two with \"quotes\" and 中文.\n"

    @Before
    fun setUp() {
        DeveloperInstructions.Memory.resetForTest()
        server = MockWebServer()
        server.start()
    }

    @After
    fun tearDown() {
        server.shutdown()
        DeveloperInstructions.Memory.resetForTest()
    }

    private fun model(id: String) = LLMModel(id, id, "OpenAI", supportsReasoning = true, supportedEndpoints = listOf("/responses"))

    private fun official(id: String) =
        OpenAIProvider(apiKey = "k", model = model(id), basePath = "https://api.openai.com/v1", useResponsesAPI = true)

    private fun codex(id: String) = OpenAIProvider(oauthTokenProvider = { "test-token" }, model = model(id))

    /** A Responses-path provider pointed at the mock server (a relay). */
    private fun relay(id: String): OpenAIProvider = OpenAIProvider.oauthOpenAICompat(
        oauthTokenProvider = { "test-token" },
        model = model(id),
        basePath = server.url("/").toString().trimEnd('/'),
        endpointByModel = true,
    )

    private val tools = listOf(
        AgentToolDefinition("shell_execute", "Run a command.", mapOf("command" to AgentToolParam("string", "The command")), listOf("command")),
        AgentToolDefinition("file_read", "Read a file.", mapOf("path" to AgentToolParam("string", "File path")), listOf("path")),
        AgentToolDefinition("web_search", "Search.", mapOf("q" to AgentToolParam("string", "Query")), listOf("q")),
    )

    private val history = listOf(
        LLMMessage(LLMMessage.Role.USER, "list the files"),
        LLMMessage(
            role = LLMMessage.Role.ASSISTANT, content = "",
            contentParts = listOf(AgentContentPart.ToolUse(id = "call_1", name = "shell_execute", input = JSONObject().put("command", "ls"))),
        ),
        LLMMessage(
            role = LLMMessage.Role.USER, content = "",
            contentParts = listOf(AgentContentPart.ToolResult(id = "call_1", name = "shell_execute", content = "a.txt")),
        ),
        LLMMessage(LLMMessage.Role.ASSISTANT, "There is one file."),
        LLMMessage(LLMMessage.Role.USER, "thanks"),
    )

    private fun build(p: OpenAIProvider, messages: List<LLMMessage> = history, system: String? = prompt) =
        p.buildResponsesAPIBody(messages, system, 2048, true, emptyList(), tools, ThinkingLevel.LOW)

    // ── which models ─────────────────────────────────────────────────────

    @Test
    fun `gpt-6_2 and newer qualify in every spelling, older and other models do not`() {
        for (id in listOf(
            "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.2", "gpt-6-2-sol", "GPT-6.2-Sol", "openai/gpt-6.2-sol", "gpt-6.2-sol-2026-11-01",
            "gpt-6.3-luna", "gpt-6.10", "gpt-7", "gpt-7-sol", "gpt-7.1-astra", "gpt-10",
        )) assertTrue(id, DeveloperInstructions.appliesTo(id))
        for (id in listOf(
            "gpt-6.1-sol", "gpt-6.1-terra", "gpt-6-1-sol", "gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "gpt-6", "gpt-6-2026-01-01",
            "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.5", "gpt-5", "gpt-4.1", "gpt-4o", "o3", "o4-mini", "gpt-image-2",
            "claude-sonnet-5", "deepseek-v4.1-flash", "grok-5", "kimi-k3", "my-gpt-like-6.2", "",
        )) assertFalse(id, DeveloperInstructions.appliesTo(id))
    }

    // ── the body ─────────────────────────────────────────────────────────

    @Test
    fun `the prompt is the first input item as a developer message and instructions is empty`() {
        for (p in listOf(official("gpt-6.2-sol"), codex("gpt-6.2-sol"), official("gpt-6.2-astra"), official("gpt-7"))) {
            val b = build(p)
            assertTrue("the field stays in the body", b.has("instructions"))
            assertEquals("", b.getString("instructions"))
            val first = b.getJSONArray("input").getJSONObject(0)
            assertEquals("message", first.getString("type"))
            assertEquals("developer", first.getString("role"))
            val content = first.getJSONArray("content")
            assertEquals(1, content.length())
            assertEquals("input_text", content.getJSONObject(0).getString("type"))
            assertEquals("byte for byte the system prompt", prompt, content.getJSONObject(0).getString("text"))
        }
    }

    @Test
    fun `older models keep instructions and get no developer message`() {
        for (id in listOf("gpt-6.1-sol", "gpt-6-astra", "gpt-5.6-sol", "gpt-5.5", "o3")) {
            for (p in listOf(official(id), codex(id))) {
                val b = build(p)
                assertEquals(id, prompt, b.getString("instructions"))
                val input = b.getJSONArray("input")
                for (i in 0 until input.length()) assertFalse(id, input.getJSONObject(i).optString("role") == "developer")
            }
        }
    }

    @Test
    fun `everything else in the request is what it was - only the prompt moved`() {
        for (make in listOf<(String) -> OpenAIProvider>(::official, ::codex)) {
            val moved = build(make("gpt-6.2-sol"))
            // The same provider with the endpoint's refusal remembered builds the old shape.
            val p = make("gpt-6.2-sol")
            // Both are built on the default official base path.
            DeveloperInstructions.Memory.record(DeveloperInstructions.Memory.key("https://api.openai.com/v1", "gpt-6.2-sol"))
            val old = build(p)
            DeveloperInstructions.Memory.resetForTest()
            assertEquals(prompt, old.getString("instructions"))

            val input = moved.getJSONArray("input")
            val rest = JSONArray().also { for (i in 1 until input.length()) it.put(input.get(i)) }
            assertEquals("history, tool calls and results are untouched", old.getJSONArray("input").toString(), rest.toString())
            assertEquals("tools and their order", old.getJSONArray("tools").toString(), moved.getJSONArray("tools").toString())
            assertEquals(listOf("shell_execute", "file_read", "web_search"), (0 until 3).map { moved.getJSONArray("tools").getJSONObject(it).getString("name") })
            for (key in old.keys()) {
                if (key == "input" || key == "instructions") continue
                assertEquals(key, old.get(key).toString(), moved.get(key).toString())
            }
            assertEquals(old.length(), moved.length())
        }
    }

    @Test
    fun `the prefix is the same bytes turn after turn while the chat grows`() {
        val p = codex("gpt-6.2-sol")
        val turn1 = build(p, history.take(1))
        val turn2 = build(p, history.take(4))
        val turn3 = build(p, history)
        fun first(b: JSONObject) = b.getJSONArray("input").getJSONObject(0).toString()
        assertEquals(first(turn1), first(turn2))
        assertEquals(first(turn2), first(turn3))
        assertEquals(turn1.getJSONArray("tools").toString(), turn3.getJSONArray("tools").toString())
        assertEquals(turn1.getString("prompt_cache_key"), turn3.getString("prompt_cache_key"))
        // Each turn's input starts with the whole of the turn before.
        val a = turn2.getJSONArray("input"); val b = turn3.getJSONArray("input")
        for (i in 0 until a.length()) assertEquals(a.get(i).toString(), b.get(i).toString())
    }

    @Test
    fun `no system prompt - nothing is added and nothing is emptied`() {
        val b = build(official("gpt-6.2-sol"), system = null)
        assertFalse(b.has("instructions"))
        assertEquals("user", b.getJSONArray("input").getJSONObject(0).optString("role"))
    }

    @Test
    fun `moving is done once - a body that already starts with the message is not given a second`() {
        val body = JSONObject().put("instructions", prompt).put("input", JSONArray().put(JSONObject().put("role", "user").put("content", "hi")))
        assertTrue(DeveloperInstructions.moveToInput(body))
        assertEquals(2, body.getJSONArray("input").length())
        assertFalse("instructions is empty now: nothing to move", DeveloperInstructions.moveToInput(body))
        body.put("instructions", prompt)
        assertTrue(DeveloperInstructions.moveToInput(body))
        assertEquals("still one developer message", 2, body.getJSONArray("input").length())
        assertEquals("", body.getString("instructions"))
    }

    // ── refusal ──────────────────────────────────────────────────────────

    @Test
    fun `only a 400 or 422 that points at the developer message counts as its refusal`() {
        val yes = listOf(
            400 to """{"error":{"message":"Invalid value: 'developer'. Supported values are: 'user', 'assistant' and 'system'.","param":"input[0].role"}}""",
            422 to """{"detail":"role developer is not supported"}""",
            400 to """{"error":{"message":"Instructions are required"}}""",
            400 to """{"error":{"message":"Invalid 'input[0]': unknown message"}}""",
        )
        for ((status, text) in yes) assertTrue(text, DeveloperInstructions.isRejection(status, text))
        val no = listOf(
            500 to "developer", 401 to "developer", 429 to "instructions",
            400 to """{"error":{"message":"This model's maximum context length is 272000 tokens","code":"context_length_exceeded"}}""",
            400 to """{"error":{"message":"Unsupported value: 'ultrafast' for service_tier"}}""",
            400 to """{"error":{"message":"No tool output found for function call call_1"}}""",
            400 to """{"error":{"message":"Unsupported value: reasoning.effort 'max'"}}""",
            400 to """{"error":{"message":"Invalid model"}}""",
        )
        for ((status, text) in no) assertFalse(text, DeveloperInstructions.isRejection(status, text))
    }

    private val sse = "data: {\"type\":\"response.output_text.delta\",\"delta\":\"pika\"}\n\n" +
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n"

    private fun ok() = MockResponse().setHeader("Content-Type", "text/event-stream").setBody(sse)

    private fun send(p: OpenAIProvider): List<LLMStreamChunk> = runBlocking {
        p.streamMessageClamped(history, prompt, 2048, null, emptyList(), tools, ThinkingLevel.LOW).toList()
    }

    private fun body(r: RecordedRequest) = JSONObject(r.body.readUtf8())

    @Test
    fun `a refused developer message is sent again with instructions, and directly that way afterwards`() {
        server.enqueue(MockResponse().setResponseCode(400).setBody("""{"error":{"message":"Invalid value: 'developer'","param":"input[0].role"}}"""))
        server.enqueue(ok())
        val p = relay("gpt-6.2-sol")
        val text = send(p).filterIsInstance<LLMStreamChunk.Text>().joinToString("") { it.text }
        assertEquals("the user sees the reply, not the refusal", "pika", text)

        val first = body(server.takeRequest())
        assertEquals("", first.getString("instructions"))
        assertEquals("developer", first.getJSONArray("input").getJSONObject(0).getString("role"))
        val second = body(server.takeRequest())
        assertEquals(prompt, second.getString("instructions"))
        assertEquals("user", second.getJSONArray("input").getJSONObject(0).optString("role"))
        assertEquals("the rest of the input is the same", first.getJSONArray("input").length() - 1, second.getJSONArray("input").length())

        // Remembered for this endpoint and model: the next request needs no second try.
        server.enqueue(ok())
        send(relay("gpt-6.2-sol"))
        assertEquals(prompt, body(server.takeRequest()).getString("instructions"))
        assertEquals(3, server.requestCount)
        // Another model on the same endpoint is not affected by the lesson.
        server.enqueue(ok())
        send(relay("gpt-6.2-astra"))
        assertEquals("", body(server.takeRequest()).getString("instructions"))
    }

    @Test
    fun `another 400 is not sent again, and an old model's 400 never is`() {
        server.enqueue(MockResponse().setResponseCode(400).setBody("""{"error":{"message":"Invalid model"}}"""))
        try {
            send(relay("gpt-6.2-sol")); fail("expected the error")
        } catch (_: Exception) {
        }
        assertEquals(1, server.requestCount)
        // gpt-6.1 sends instructions; a 400 that mentions them is its own error, not a refusal to step down from.
        server.enqueue(MockResponse().setResponseCode(400).setBody("""{"error":{"message":"instructions too weird"}}"""))
        try {
            send(relay("gpt-6.1-sol")); fail("expected the error")
        } catch (_: Exception) {
        }
        assertEquals(2, server.requestCount)
        assertFalse(DeveloperInstructions.Memory.isRefused(DeveloperInstructions.Memory.key(server.url("/").toString(), "gpt-6.1-sol")))
    }

    @Test
    fun `a refusal of the old shape as well surfaces after exactly two requests`() {
        repeat(2) { server.enqueue(MockResponse().setResponseCode(400).setBody("""{"error":{"message":"developer role not supported"}}""")) }
        try {
            send(relay("gpt-6.2-sol")); fail("expected the error")
        } catch (_: Exception) {
        }
        assertEquals(2, server.requestCount)
    }
}
