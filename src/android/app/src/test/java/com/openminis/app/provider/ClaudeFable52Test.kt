package com.openminis.app.provider

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.data.model.effectiveInputModalities
import com.openminis.app.provider.anthropic.AnthropicProvider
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
import org.junit.Before
import org.junit.Test

/**
 * [PAR-261110-01] Claude Fable 5.2 (`claude-fable-5-2`) and the Claude Code
 * 2.1.321 client profile it needs, ported from router-for-me/CLIProxyAPI
 * 19a0a854 (registry), b4e7dbd2 (2.1.321 fingerprint and Anthropic-Beta order)
 * and 6db7d4b8 (per-model rules).
 *
 * Anthropic refuses Claude Code below 2.1.290 on Fable 5.2, with a 400 that
 * reads "Claude Code 2.1.280 does not support this model".
 */
class ClaudeFable52Test {

    private lateinit var server: MockWebServer

    @Before fun setUp() { server = MockWebServer(); server.start() }
    @After fun tearDown() { server.shutdown() }

    private val fable52: LLMModel get() = LLMModel.claudeFable52

    // ── Catalog entry ────────────────────────────────────────────────────

    @Test
    fun `fable 5 2 is listed first with upstream's specs`() {
        assertEquals(fable52, LLMModel.allAnthropic.first())
        assertEquals("claude-fable-5-2", fable52.id)
        assertEquals("Claude Fable 5.2", fable52.displayName)
        assertEquals("Anthropic", fable52.provider)
        assertEquals(1_000_000, fable52.contextWindow)
        assertEquals(128_000, fable52.maxOutputTokens)
        assertEquals(true, fable52.supportsReasoning)
        assertEquals(true, fable52.effectiveInputModalities?.contains("image"))
    }

    @Test
    fun `its thinking ceiling is max although models dev has no entry for it`() {
        assertTrue(fable52.selectableThinkingLevels.isEmpty())
        assertEquals(ThinkingLevel.MAX, fable52.catalogMaxThinkingLevel)
        assertEquals(ThinkingLevel.MAX, ThinkingLevelCatalog.declaredMaxLevel("claude-fable-5.2"))
        assertNull(
            "relay ids keep their own ladder",
            ThinkingLevelCatalog.declaredMaxLevel("anthropic/claude-fable-5.2"),
        )
    }

    @Test
    fun `it takes the 5-series wire path and thinking cannot be turned off`() {
        assertTrue(AnthropicProvider.modelRejectsTemperature(fable52.id))
        assertTrue(AnthropicProvider.modelUsesAdaptiveThinking(fable52.id))
        assertTrue(AnthropicProvider.supportsXhighEffort(fable52.id))
        // Upstream: zero_allowed = false. Off is adaptive + low effort.
        assertEquals(AnthropicProvider.OffThinking.LOW_EFFORT, AnthropicProvider.offThinking(fable52.id))
    }

    // ── 2.1.321 client profile on the OAuth chat request ─────────────────

    private fun oauthRequest(model: LLMModel, level: ThinkingLevel): RecordedRequest {
        server.enqueue(
            MockResponse().setHeader("Content-Type", "application/json").setBody(
                """{"id":"msg_1","type":"message","role":"assistant","content":[],""" +
                    """"model":"${model.id}","stop_reason":"end_turn",""" +
                    """"usage":{"input_tokens":1,"output_tokens":1}}""",
            ),
        )
        val provider = AnthropicProvider(
            apiKey = "oauth-token",
            model = model,
            basePath = server.url("/").toString().trimEnd('/'),
            isOAuth = true,
        )
        runCatching {
            runBlocking {
                provider.sendMessage(
                    listOf(LLMMessage(LLMMessage.Role.USER, "hi")), null, 4096,
                    thinkingLevel = level,
                )
            }
        }
        return server.takeRequest()
    }

    @Test
    fun `a fable 5 2 request goes out as claude-cli 2_1_321 with its sdk and runtime`() {
        val r = oauthRequest(fable52, ThinkingLevel.HIGH)
        assertEquals("claude-cli/2.1.321 (external, cli)", r.getHeader("User-Agent"))
        assertEquals("0.128.0", r.getHeader("X-Stainless-Package-Version"))
        assertEquals("v26.12.1", r.getHeader("X-Stainless-Runtime-Version"))
        val body = JSONObject(r.body.readUtf8())
        assertEquals("claude-fable-5-2", body.getString("model"))
        assertEquals("adaptive", body.getJSONObject("thinking").getString("type"))
        assertEquals("high", body.getJSONObject("output_config").getString("effort"))
        assertFalse(body.has("temperature"))
    }

    @Test
    fun `the beta list follows the 2_1_321 order`() {
        val beta = oauthRequest(fable52, ThinkingLevel.HIGH).getHeader("anthropic-beta")
        assertEquals(
            listOf(
                "claude-code-20250219",
                "oauth-2025-04-20",
                "interleaved-thinking-2025-05-14",
                "context-management-2025-06-27",
                "prompt-caching-scope-2026-01-05",
                "effort-2025-11-24",
                "extended-cache-ttl-2025-04-11",
            ).joinToString(","),
            beta,
        )
    }

    @Test
    fun `fable 5 2 with thinking off still carries effort`() {
        // Off on Fable 5.2 is adaptive + low effort, never `disabled`.
        val beta = oauthRequest(fable52, ThinkingLevel.OFF).getHeader("anthropic-beta")!!
        assertTrue(beta, beta.contains("effort-2025-11-24"))
    }

    @Test
    fun `a disabled thinking body drops effort`() {
        // Sonnet 5 takes `thinking.type = "disabled"` for off.
        val beta = oauthRequest(LLMModel.claudeSonnet5, ThinkingLevel.OFF).getHeader("anthropic-beta")!!
        assertFalse(beta, beta.contains("effort-2025-11-24"))
        assertTrue(beta.startsWith("claude-code-20250219,"))
    }

    @Test
    fun `haiku 4 5 carries no effort beta`() {
        val beta = oauthRequest(LLMModel.claudeHaiku45, ThinkingLevel.HIGH).getHeader("anthropic-beta")!!
        assertFalse(beta, beta.contains("effort-2025-11-24"))
    }

    @Test
    fun `haiku 5 5 moves claude-code after prompt-caching-scope and keeps effort`() {
        for (id in listOf("claude-haiku-5-5", "claude-haiku-5.5", "anthropic/claude-haiku-5-5-20261101")) {
            val betas = AnthropicProvider.oauthBetas(JSONObject().put("model", id))
            assertEquals(
                id,
                listOf(
                    "oauth-2025-04-20",
                    "interleaved-thinking-2025-05-14",
                    "context-management-2025-06-27",
                    "prompt-caching-scope-2026-01-05",
                    "claude-code-20250219",
                    "effort-2025-11-24",
                    "extended-cache-ttl-2025-04-11",
                ),
                betas,
            )
        }
        assertFalse(AnthropicProvider.isClaudeHaiku55("claude-haiku-5-50"))
        assertFalse(AnthropicProvider.isClaudeHaiku55("claude-haiku-4-5"))
    }

    @Test
    fun `api key requests get none of the claude code betas or fingerprint`() {
        server.enqueue(MockResponse().setBody("""{"content":[],"usage":{"input_tokens":0,"output_tokens":0}}"""))
        val provider = AnthropicProvider(
            apiKey = "sk-ant",
            model = fable52,
            basePath = server.url("/").toString().trimEnd('/'),
        )
        runCatching {
            runBlocking {
                provider.sendMessage(listOf(LLMMessage(LLMMessage.Role.USER, "hi")), null, 4096, thinkingLevel = ThinkingLevel.HIGH)
            }
        }
        val r = server.takeRequest()
        val beta = r.getHeader("anthropic-beta") ?: ""
        assertFalse(beta.contains("claude-code-20250219"))
        assertFalse(beta.contains("oauth-2025-04-20"))
        assertNull(r.getHeader("X-Stainless-Package-Version"))
    }

    @Test
    fun `the token path and the chat path share the 2_1_321 identity`() {
        val src = ProductionSources.read("auth/ClaudeCliMimicryHeaders.kt")
        assertTrue(src.contains(""""User-Agent" to "claude-cli/2.1.321 (external, cli)""""))
        assertTrue(src.contains(""""X-Stainless-Package-Version" to "0.128.0""""))
        assertTrue(src.contains(""""X-Stainless-Runtime-Version" to "v26.12.1""""))
    }
}
