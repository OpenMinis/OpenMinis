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
 * [FIX-261031-07, GH #311] MiniMax M3+ on the Anthropic-compatible endpoint
 * turns thinking on with `{"type":"adaptive"}` and has it off when the field
 * is absent. It used to get Claude's legacy `enabled` + budget_tokens shape,
 * which is not MiniMax's switch, so thinking was mostly missing even with the
 * level set to High.
 */
class MiniMaxAdaptiveThinkingTest {

    private lateinit var server: MockWebServer

    @Before fun setUp() { server = MockWebServer(); server.start() }
    @After fun tearDown() { server.shutdown() }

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
            model = LLMModel(modelId, modelId, "MiniMax", supportsReasoning = true),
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

    @Test
    fun `M3 with thinking on sends the adaptive switch and nothing else`() {
        for (id in listOf("MiniMax-M3", "minimax-m3", "minimax/minimax-m3.5", "MiniMax-M4")) {
            for (level in listOf(ThinkingLevel.LOW, ThinkingLevel.HIGH, ThinkingLevel.MAX)) {
                val body = sentBody(id, level)
                assertEquals("$id $level", """{"type":"adaptive"}""", body.getJSONObject("thinking").toString())
                assertFalse("$id $level output_config", body.has("output_config"))
                assertFalse("$id $level temperature", body.has("temperature"))
            }
        }
    }

    @Test
    fun `M3 with thinking off sends no thinking field`() {
        assertFalse(sentBody("MiniMax-M3", ThinkingLevel.OFF).has("thinking"))
    }

    @Test
    fun `M2 and unversioned ids keep the old shape`() {
        for (id in listOf("MiniMax-M2.7", "minimax-m2", "minimax-text-01")) {
            val thinking = sentBody(id, ThinkingLevel.HIGH).getJSONObject("thinking")
            assertEquals(id, "enabled", thinking.getString("type"))
            assertTrue(id, thinking.has("budget_tokens"))
        }
    }

    @Test
    fun `the version match`() {
        assertTrue(AnthropicProvider.miniMaxUsesAdaptiveSwitch("MiniMax-M3"))
        assertTrue(AnthropicProvider.miniMaxUsesAdaptiveSwitch("openrouter/minimax/minimax-m3"))
        assertFalse(AnthropicProvider.miniMaxUsesAdaptiveSwitch("MiniMax-M2.7"))
        assertFalse(AnthropicProvider.miniMaxUsesAdaptiveSwitch("claude-sonnet-5-5"))
    }
}
