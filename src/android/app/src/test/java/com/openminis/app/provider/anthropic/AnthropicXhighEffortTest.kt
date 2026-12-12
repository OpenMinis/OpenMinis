package com.openminis.app.provider.anthropic

import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ThinkingLevel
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
 * [FIX-261029-21] Extra high reaches the Anthropic wire as `output_config.effort =
 * "xhigh"` on Claude 4.7 and later. It used to go out as "max", together with Max
 * and Ultra. Claude 4.6 has no xhigh tier, so there it stays "max". Same rule as
 * Windows 6984c39b1.
 */
class AnthropicXhighEffortTest {

    private lateinit var server: MockWebServer

    @Before fun setUp() { server = MockWebServer(); server.start() }
    @After fun tearDown() { server.shutdown() }

    private val levels = listOf(
        ThinkingLevel.LOW, ThinkingLevel.MEDIUM, ThinkingLevel.HIGH,
        ThinkingLevel.XHIGH, ThinkingLevel.MAX, ThinkingLevel.ULTRA,
    )

    /** The request body the provider actually sends for [modelId] at [level]. */
    private fun sentBody(modelId: String, level: ThinkingLevel): JSONObject {
        server.enqueue(
            MockResponse().setHeader("Content-Type", "application/json").setBody(
                """{"id":"msg_1","type":"message","role":"assistant","content":[],""" +
                    """"model":"$modelId","stop_reason":"end_turn",""" +
                    """"usage":{"input_tokens":1,"output_tokens":1}}""",
            ),
        )
        val provider = AnthropicProvider(
            apiKey = "test-key",
            model = LLMModel(modelId, modelId, "Anthropic", supportsReasoning = true),
            basePath = server.url("/").toString().trimEnd('/'),
        )
        runCatching {
            runBlocking {
                provider.sendMessageClamped(
                    messages = listOf(LLMMessage(LLMMessage.Role.USER, "question")),
                    systemPrompt = null,
                    maxTokens = 32_000,
                    temperature = null,
                    imageParts = emptyList(),
                    tools = emptyList(),
                    thinkingLevel = level,
                )
            }
        }
        return JSONObject(server.takeRequest().body.readUtf8())
    }

    private fun sentEfforts(modelId: String): List<String?> = levels.map { level ->
        sentBody(modelId, level).optJSONObject("output_config")?.optString("effort")
    }

    @Test
    fun `extra high is xhigh on the wire for Claude 4_7 and later`() {
        for (id in listOf(
            "claude-opus-4-7", "claude-opus-4-8", "claude-opus-4.8",
            "claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-1",
            "anthropic/claude-opus-4.7",
        )) {
            assertEquals(id, listOf("low", "medium", "high", "xhigh", "max", "max"), sentEfforts(id))
        }
    }

    @Test
    fun `Claude 4_6 has no xhigh tier - extra high falls back to max, never an error`() {
        for (id in listOf("claude-opus-4-6", "claude-sonnet-4-6", "anthropic/claude-opus-4.6")) {
            assertEquals(id, listOf("low", "medium", "high", "max", "max", "max"), sentEfforts(id))
        }
    }

    @Test
    fun `the shape resolver agrees with the wire`() {
        assertEquals(
            mapOf("effort" to "xhigh"),
            com.openminis.app.provider.thinking.ThinkingRuleResolver
                .anthropicThinkingShape("claude-opus-4-8", true, ThinkingLevel.XHIGH, 32_000),
        )
        assertEquals(
            mapOf("effort" to "max"),
            com.openminis.app.provider.thinking.ThinkingRuleResolver
                .anthropicThinkingShape("claude-sonnet-4-6", true, ThinkingLevel.XHIGH, 32_000),
        )
    }

    @Test
    fun `which models take xhigh`() {
        assertTrue(AnthropicProvider.supportsXhighEffort("claude-opus-4-7"))
        assertTrue(AnthropicProvider.supportsXhighEffort("anthropic/claude-opus-4.7"))
        assertTrue(AnthropicProvider.supportsXhighEffort("claude-fable-5"))
        assertFalse(AnthropicProvider.supportsXhighEffort("claude-opus-4-6"))
        assertFalse(AnthropicProvider.supportsXhighEffort("claude-sonnet-4-5"))
        assertFalse(AnthropicProvider.supportsXhighEffort("relay-deepseek-x"))
    }
}
