package com.openminis.app.provider

import com.openminis.app.auth.CopilotDeviceFlow
import com.openminis.app.data.model.AgentContentPart
import com.openminis.app.data.model.AgentToolDefinition
import com.openminis.app.data.model.AgentToolParam
import com.openminis.app.data.model.LLMError
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.LLMStreamChunk
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.provider.openai.EndpointRouting
import com.openminis.app.provider.openai.OpenAIProvider
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.runBlocking
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.RecordedRequest
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

/**
 * [FIX-261114-46] OpenMinis#574: GitHub Copilot serves its OpenAI and xAI
 * models through the Responses API only, and every Copilot request went to
 * `/chat/completions` - HTTP 400 for those models.
 *
 * Offline: the `/models` answer and the refusal body are fixtures in the shape
 * Copilot sends, and the requests go to a local mock server standing in for
 * api.githubcopilot.com. No real account was used and no token appears here.
 */
@RunWith(RobolectricTestRunner::class)
class CopilotEndpointRoutingTest {

    private lateinit var server: MockWebServer

    @Before
    fun setUp() {
        server = MockWebServer()
        server.start()
        EndpointRouting.Memory.resetForTest()
    }

    @After
    fun tearDown() {
        server.shutdown()
        EndpointRouting.Memory.resetForTest()
    }

    // ── Fixtures ────────────────────────────────────────────────────────

    /** `GET /models`, cut down to the fields the app reads plus the new one. */
    private val modelsJson = """
        {"data":[
          {"id":"gpt-5.5","name":"GPT-5.5","vendor":"OpenAI","model_picker_enabled":true,
           "supported_endpoints":["/responses"],
           "capabilities":{"type":"chat","limits":{"max_context_window_tokens":400000,"max_output_tokens":128000},
             "supports":{"vision":true,"reasoning_effort":["low","medium","high"],"tool_calls":true}}},
          {"id":"grok-code-fast-1","name":"Grok Code Fast 1","vendor":"xAI","model_picker_enabled":true,
           "supported_endpoints":["/responses"],
           "capabilities":{"type":"chat","supports":{"vision":false}}},
          {"id":"claude-sonnet-5","name":"Claude Sonnet 5","vendor":"Anthropic","model_picker_enabled":true,
           "supported_endpoints":["/chat/completions","/v1/messages"],
           "capabilities":{"type":"chat","supports":{"vision":true,"adaptive_thinking":true}}},
          {"id":"gpt-4.1","name":"GPT-4.1","vendor":"Azure OpenAI","model_picker_enabled":true,
           "supported_endpoints":["/chat/completions","/responses"],
           "capabilities":{"type":"chat","supports":{"vision":true}}},
          {"id":"gemini-3-pro","name":"Gemini 3 Pro","vendor":"Google","model_picker_enabled":true,
           "capabilities":{"type":"chat","supports":{"vision":true}}}
        ]}
    """.trimIndent()

    /** Copilot's refusal of a Responses-only model on Chat Completions. */
    private val refusedOnChat =
        """{"error":{"message":"model \"gpt-5.5\" is not accessible via the /chat/completions endpoint","code":"unsupported_api_for_model"}}"""

    private val refusedOnResponses =
        """{"error":{"message":"model \"gpt-5.5\" is not accessible via the /responses endpoint","code":"unsupported_api_for_model"}}"""

    private val responsesSse = """
        data: {"type":"response.output_text.delta","delta":"hello from responses"}

        data: {"type":"response.completed","response":{"status":"completed"}}

    """.trimIndent() + "\n"

    private val chatSse = """
        data: {"choices":[{"index":0,"delta":{"role":"assistant","content":"hello from chat"}}]}

        data: {"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

        data: [DONE]

    """.trimIndent() + "\n"

    private fun sse(body: String) = MockResponse().setHeader("Content-Type", "text/event-stream").setBody(body)
    private fun refusal(body: String) = MockResponse().setResponseCode(400).setBody(body)

    private fun model(id: String, endpoints: List<String>?, vision: Boolean = false) = LLMModel(
        id = id,
        displayName = id,
        provider = "GitHub Copilot",
        supportsReasoning = true,
        reasoningEffortValues = listOf("low", "medium", "high"),
        inputModalities = if (vision) listOf("text", "image") else listOf("text"),
        supportedEndpoints = endpoints,
    )

    /** The provider ProviderFactory builds for a Copilot instance, pointed at the mock server. */
    private fun copilot(model: LLMModel, endpointByModel: Boolean = true): OpenAIProvider =
        OpenAIProvider.oauthOpenAICompat(
            oauthTokenProvider = { "test-session-token" },
            model = model,
            basePath = server.url("/").toString().trimEnd('/'),
            extraHeaders = CopilotDeviceFlow.staticChatHeaders(),
            endpointByModel = endpointByModel,
        ).also { p -> p.perRequestHeaders = { body -> CopilotDeviceFlow.perRequestHeaders(body) } }

    private fun send(
        provider: OpenAIProvider,
        messages: List<LLMMessage> = listOf(LLMMessage(LLMMessage.Role.USER, "hi")),
        tools: List<AgentToolDefinition> = emptyList(),
        thinking: ThinkingLevel = ThinkingLevel.OFF,
    ): List<LLMStreamChunk> = runBlocking {
        provider.streamMessageClamped(
            messages = messages,
            systemPrompt = "You are a test.",
            maxTokens = 2048,
            temperature = null,
            imageParts = emptyList(),
            tools = tools,
            thinkingLevel = thinking,
        ).toList()
    }

    private fun text(chunks: List<LLMStreamChunk>) =
        chunks.filterIsInstance<LLMStreamChunk.Text>().joinToString("") { it.text }

    private fun body(request: RecordedRequest) = JSONObject(request.body.readUtf8())

    // ── /models decoding ────────────────────────────────────────────────

    @Test
    fun `the model list keeps each model's supported_endpoints`() {
        val byId = CopilotDeviceFlow.parseModelsDetailed(JSONObject(modelsJson)).models.associateBy { it.id }
        assertEquals(listOf("/responses"), byId.getValue("gpt-5.5").supportedEndpoints)
        assertEquals(listOf("/responses"), byId.getValue("grok-code-fast-1").supportedEndpoints)
        assertEquals(listOf("/chat/completions", "/v1/messages"), byId.getValue("claude-sonnet-5").supportedEndpoints)
        assertNull("no field in the answer is 'unknown', not an empty list", byId.getValue("gemini-3-pro").supportedEndpoints)
        // Everything read before is still read.
        assertEquals(400000, byId.getValue("gpt-5.5").contextWindow)
        assertEquals(5, byId.size)
    }

    @Test
    fun `the repository carries the list onto the stored model, and it survives a save`() {
        val repo = com.openminis.app.ProductionSources.read("data/repository/ProviderRepository.kt")
        assertTrue(repo.contains("supportedEndpoints = m.supportedEndpoints"))
        val json = kotlinx.serialization.json.Json { ignoreUnknownKeys = true }
        val saved = json.encodeToString(LLMModel.serializer(), model("gpt-5.5", listOf("/responses")))
        assertEquals(listOf("/responses"), json.decodeFromString(LLMModel.serializer(), saved).supportedEndpoints)
        // A model saved before the field existed decodes as "unknown".
        val old = """{"id":"gpt-5.5","displayName":"GPT-5.5","provider":"GitHub Copilot"}"""
        assertNull(json.decodeFromString(LLMModel.serializer(), old).supportedEndpoints)
    }

    // ── The choice ──────────────────────────────────────────────────────

    @Test
    fun `responses when the model lists it, chat completions otherwise`() {
        assertTrue(EndpointRouting.usesResponses(model("gpt-5.5", listOf("/responses")), null))
        assertTrue(EndpointRouting.usesResponses(model("gpt-4.1", listOf("/chat/completions", "/responses")), null))
        assertTrue("a versioned path is the same endpoint", EndpointRouting.usesResponses(model("x", listOf("/v1/responses")), null))
        assertFalse(EndpointRouting.usesResponses(model("claude-sonnet-5", listOf("/chat/completions", "/v1/messages")), null))
        assertFalse("no list: what was sent before", EndpointRouting.usesResponses(model("gemini-3-pro", null), null))
        assertFalse(EndpointRouting.usesResponses(model("gemini-3-pro", emptyList()), null))
    }

    @Test
    fun `what the endpoint said for the model wins over the list`() {
        assertTrue(EndpointRouting.usesResponses(model("gpt-5.5", null), learned = true))
        assertFalse(EndpointRouting.usesResponses(model("gpt-5.5", listOf("/responses")), learned = false))
    }

    @Test
    fun `only a 400 that names the api mismatch counts as a refusal of the api`() {
        assertTrue(EndpointRouting.refusedApi(400, refusedOnChat, sentToResponses = false))
        assertTrue(EndpointRouting.refusedApi(400, refusedOnResponses, sentToResponses = true))
        assertTrue(
            EndpointRouting.refusedApi(
                400, """{"error":{"message":"This model is only supported in the Responses API."}}""", sentToResponses = false,
            ),
        )
        // Not a 400, or a 400 about something else: the other API would refuse it too.
        assertFalse(EndpointRouting.refusedApi(404, refusedOnChat, sentToResponses = false))
        assertFalse(EndpointRouting.refusedApi(500, refusedOnChat, sentToResponses = false))
        assertFalse(EndpointRouting.refusedApi(400, """{"error":{"message":"Invalid value for reasoning_effort"}}""", false))
        assertFalse(EndpointRouting.refusedApi(400, """{"error":{"message":"prompt is too long","code":"context_length_exceeded"}}""", false))
        assertFalse(EndpointRouting.refusedApi(400, "", sentToResponses = false))
        // A message about the Responses API is no reason to leave the Responses API.
        assertFalse(
            EndpointRouting.refusedApi(
                400, """{"error":{"message":"This model is only supported in the Responses API."}}""", sentToResponses = true,
            ),
        )
    }

    // ── On the wire ─────────────────────────────────────────────────────

    @Test
    fun `a responses-only model is sent to responses with a responses body`() {
        server.enqueue(sse(responsesSse))
        val chunks = send(copilot(model("gpt-5.5", listOf("/responses"))), thinking = ThinkingLevel.HIGH)
        assertEquals("hello from responses", text(chunks))
        assertEquals("stop", chunks.filterIsInstance<LLMStreamChunk.Finished>().single().stopReason)

        val request = server.takeRequest()
        assertEquals("/responses", request.path)
        assertEquals("Bearer test-session-token", request.getHeader("Authorization"))
        // The editor identity and the per-request headers go out as on Chat Completions.
        assertEquals(CopilotDeviceFlow.staticChatHeaders()["Editor-Version"], request.getHeader("Editor-Version"))
        assertEquals(CopilotDeviceFlow.staticChatHeaders()["User-Agent"], request.getHeader("User-Agent"))
        assertEquals("user", request.getHeader("X-Initiator"))
        assertTrue(request.getHeader("X-Request-Id")!!.isNotEmpty())
        // Nothing of the ChatGPT-backend client identity.
        assertNull(request.getHeader("Originator"))
        assertNull(request.getHeader("Chatgpt-Account-Id"))
        assertNull(request.getHeader("Openai-Beta"))

        val b = body(request)
        assertEquals("gpt-5.5", b.getString("model"))
        assertTrue(b.getBoolean("stream"))
        assertTrue("Responses input", b.has("input"))
        assertFalse("no Chat Completions messages", b.has("messages"))
        assertEquals("high", b.getJSONObject("reasoning").getString("effort"))
        assertEquals(2048, b.getInt("max_output_tokens"))
        // Codex-only fields stay off a request that is not for the Codex backend.
        assertFalse(b.has("include"))
        assertFalse(b.has("prompt_cache_key"))
    }

    @Test
    fun `thinking off sends no forced reasoning block`() {
        server.enqueue(sse(responsesSse))
        send(copilot(model("gpt-5.5", listOf("/responses"))))
        assertFalse("the forced effort=low is the Codex backend's rule", body(server.takeRequest()).has("reasoning"))
    }

    @Test
    fun `a chat-completions model keeps going to chat completions`() {
        server.enqueue(sse(chatSse))
        val chunks = send(copilot(model("claude-sonnet-5", listOf("/chat/completions", "/v1/messages"))))
        assertEquals("hello from chat", text(chunks))
        val request = server.takeRequest()
        assertEquals("/chat/completions", request.path)
        val b = body(request)
        assertTrue(b.has("messages"))
        assertFalse(b.has("input"))
    }

    @Test
    fun `tools, a tool result and an image go out in responses shape with the agent and vision headers`() {
        server.enqueue(sse(responsesSse))
        val jpeg = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte()) + ByteArray(32)
        val history = listOf(
            LLMMessage(LLMMessage.Role.USER, "read the picture"),
            LLMMessage(
                role = LLMMessage.Role.ASSISTANT, content = "",
                contentParts = listOf(AgentContentPart.ToolUse(id = "call_1", name = "read_image", input = JSONObject())),
            ),
            LLMMessage(
                role = LLMMessage.Role.USER, content = "",
                contentParts = listOf(
                    AgentContentPart.ToolResult(
                        id = "call_1", name = "read_image", content = "ok", imageData = jpeg, imageMimeType = "image/jpeg",
                    ),
                ),
            ),
        )
        val tool = AgentToolDefinition(
            name = "read_image",
            description = "Read an image file.",
            parameters = mapOf("path" to AgentToolParam(type = "string", description = "File path")),
            required = listOf("path"),
        )
        send(copilot(model("gpt-5.5", listOf("/responses"), vision = true)), messages = history, tools = listOf(tool))

        val request = server.takeRequest()
        assertEquals("/responses", request.path)
        val b = body(request)
        val tools = b.getJSONArray("tools")
        assertEquals("function", tools.getJSONObject(0).getString("type"))
        assertEquals("read_image", tools.getJSONObject(0).getString("name"))
        val types = (0 until b.getJSONArray("input").length()).map {
            b.getJSONArray("input").getJSONObject(it).optString("type")
        }
        assertTrue("the call and its output are items: $types", types.containsAll(listOf("function_call", "function_call_output")))
        assertTrue("the image is sent as input_image", b.toString().contains("\"input_image\""))
        assertEquals("true", request.getHeader("Copilot-Vision-Request"))
    }

    @Test
    fun `a request that ends in a tool result is agent-initiated in both body shapes`() {
        val chat = JSONObject("""{"messages":[{"role":"user","content":"x"},{"role":"tool","tool_call_id":"c","content":"ok"}]}""")
        val responses = JSONObject(
            """{"input":[{"role":"user","content":[{"type":"input_text","text":"x"}]},
               {"type":"function_call","call_id":"c","name":"t","arguments":"{}"},
               {"type":"function_call_output","call_id":"c","output":"ok"}]}""",
        )
        val userTurn = JSONObject("""{"input":[{"role":"user","content":[{"type":"input_text","text":"x"}]}]}""")
        assertEquals("agent", CopilotDeviceFlow.perRequestHeaders(chat)["X-Initiator"])
        assertEquals("agent", CopilotDeviceFlow.perRequestHeaders(responses)["X-Initiator"])
        assertEquals("user", CopilotDeviceFlow.perRequestHeaders(userTurn)["X-Initiator"])
    }

    // ── The 400 fallback ────────────────────────────────────────────────

    @Test
    fun `a model saved without the list is re-sent to responses once, and goes there directly afterwards`() {
        server.enqueue(refusal(refusedOnChat))
        server.enqueue(sse(responsesSse))
        server.enqueue(sse(responsesSse))
        val provider = copilot(model("gpt-5.5", endpoints = null))

        assertEquals("hello from responses", text(send(provider)))
        assertEquals("/chat/completions", server.takeRequest().path)
        val retried = server.takeRequest()
        assertEquals("/responses", retried.path)
        assertTrue("the retry is a Responses body, not the refused one", body(retried).has("input"))

        // The next turn, and a new provider object for the same model, do not pay the refusal again.
        assertEquals("hello from responses", text(send(copilot(model("gpt-5.5", endpoints = null)))))
        assertEquals("/responses", server.takeRequest().path)
        assertEquals(3, server.requestCount)
    }

    @Test
    fun `a model the list wrongly puts on responses falls back to chat completions once`() {
        server.enqueue(refusal(refusedOnResponses))
        server.enqueue(sse(chatSse))
        assertEquals("hello from chat", text(send(copilot(model("gpt-4.1", listOf("/chat/completions", "/responses"))))))
        assertEquals("/responses", server.takeRequest().path)
        assertEquals("/chat/completions", server.takeRequest().path)
        assertEquals(2, server.requestCount)
    }

    @Test
    fun `refused by both apis - two requests, the first error, nothing remembered`() {
        server.enqueue(refusal(refusedOnChat))
        server.enqueue(refusal(refusedOnResponses))
        val provider = copilot(model("gpt-5.5", endpoints = null))
        try {
            send(provider)
            fail("expected the refusal to surface")
        } catch (e: LLMError.ProviderError) {
            assertEquals(400, e.httpStatus)
            assertTrue(e.detail, e.detail.contains("/chat/completions endpoint"))
        }
        assertEquals("never a third request", 2, server.requestCount)
        assertNull(EndpointRouting.Memory.get(EndpointRouting.Memory.key(server.url("/").toString(), "gpt-5.5")))
    }

    @Test
    fun `another 400 is not re-sent`() {
        server.enqueue(refusal("""{"error":{"message":"Invalid value for reasoning_effort","code":"invalid_request_body"}}"""))
        try {
            send(copilot(model("claude-sonnet-5", listOf("/chat/completions"))))
            fail("expected the 400 to surface")
        } catch (e: LLMError.ProviderError) {
            assertEquals(400, e.httpStatus)
        }
        assertEquals(1, server.requestCount)
    }

    // ── Who is NOT affected ─────────────────────────────────────────────

    @Test
    fun `an oauth-compatible provider without the switch stays on chat completions and never re-sends`() {
        // xAI and Kimi: same factory, no per-model routing.
        server.enqueue(refusal(refusedOnChat))
        val provider = copilot(model("grok-5", listOf("/responses")), endpointByModel = false)
        try {
            send(provider)
            fail("expected the 400 to surface")
        } catch (e: LLMError.ProviderError) {
            assertEquals(400, e.httpStatus)
        }
        assertEquals("/chat/completions", server.takeRequest().path)
        assertEquals(1, server.requestCount)
    }

    @Test
    fun `codex oauth still goes to the chatgpt backend with its own body`() {
        val codex = OpenAIProvider(
            oauthTokenProvider = { "test-token" },
            model = LLMModel("gpt-5.6-sol", "GPT-5.6", "OpenAI", supportsReasoning = true, supportedEndpoints = listOf("/chat/completions")),
        )
        val b = codex.buildResponsesAPIBody(listOf(LLMMessage(LLMMessage.Role.USER, "hi")), "system", 1024, true, emptyList())
        val request = runBlocking { codex.buildRequest(b.toString()) }
        assertEquals("https://chatgpt.com/backend-api/codex/responses", request.url.toString())
        assertEquals("reasoning.encrypted_content", b.getJSONArray("include").getString(0))
        assertEquals("low", b.getJSONObject("reasoning").getString("effort"))
        assertFalse(b.has("max_output_tokens"))
        assertTrue(b.has("prompt_cache_key"))
    }

    @Test
    fun `the factory turns the switch on for copilot only`() {
        val factory = com.openminis.app.ProductionSources.read("provider/ProviderFactory.kt")
        assertEquals(1, Regex("endpointByModel = true").findAll(factory).count())
        assertTrue(
            factory.substringAfter("ProviderType.githubCopilot -> {").substringBefore("p.perRequestHeaders = ")
                .contains("endpointByModel = true"),
        )
    }
}
