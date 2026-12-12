package com.openminis.app.provider

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.AgentToolDefinition
import com.openminis.app.data.model.AgentToolParam
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ProviderCredential
import com.openminis.app.data.model.ProviderInstance
import com.openminis.app.data.model.ProviderType
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.provider.anthropic.AnthropicProvider
import com.openminis.app.ui.chat.EnhancedCacheVisibility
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
import org.junit.Before
import org.junit.Test

/**
 * [FEAT-261125-05] (OpenMinis/OpenMinis#598) Enhanced Cache is offered for
 * every Anthropic-type provider, including one behind a custom Base URL, and
 * an API-key request to such a relay carries the 1-hour TTL on every cache
 * breakpoint plus the extended-cache-ttl beta.
 */
class EnhancedCacheCustomBaseUrlTest {

    private lateinit var server: MockWebServer

    @Before fun setUp() { server = MockWebServer(); server.start() }
    @After fun tearDown() { server.shutdown() }

    private fun instance(type: ProviderType, base: String?, cred: ProviderCredential = ProviderCredential.apiKey) =
        ProviderInstance(id = "p", label = "p", providerType = type, credentialType = cred, customBaseURL = base)

    // ── Visibility ───────────────────────────────────────────────────────

    @Test fun `offered for the official anthropic api`() {
        assertTrue(EnhancedCacheVisibility.isOffered(instance(ProviderType.anthropic, null)))
        assertTrue(EnhancedCacheVisibility.isOffered(instance(ProviderType.anthropic, "")))
        assertTrue(EnhancedCacheVisibility.isOffered(instance(ProviderType.anthropic, null, ProviderCredential.oauth)))
    }

    @Test fun `offered for an anthropic provider with a custom base url`() {
        assertTrue(EnhancedCacheVisibility.isOffered(instance(ProviderType.anthropic, "https://relay.example.com")))
        assertTrue(EnhancedCacheVisibility.isOffered(instance(ProviderType.anthropic, "https://relay.example.com/v1/")))
    }

    @Test fun `not offered for other provider types or with no instance`() {
        assertFalse(EnhancedCacheVisibility.isOffered(null))
        for (t in ProviderType.values().filter { it != ProviderType.anthropic }) {
            assertFalse(t.name, EnhancedCacheVisibility.isOffered(instance(t, null)))
            assertFalse(t.name, EnhancedCacheVisibility.isOffered(instance(t, "https://relay.example.com")))
        }
    }

    @Test fun `the chat menu gate uses the shared rule and no base url check`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val gate = vm.substringAfter("val showEnhancedCacheToggle: StateFlow<Boolean> =").substringBefore(".stateIn(")
        assertTrue(gate, gate.contains("EnhancedCacheVisibility.isOffered(instance)"))
        assertFalse(gate, gate.contains("customBaseURL"))
    }

    // ── Wire format: API key + custom Base URL ───────────────────────────

    private val tool = AgentToolDefinition(
        name = "TEST_ZZ_tool",
        description = "test tool",
        parameters = mapOf("q" to AgentToolParam(type = "string", description = "q")),
        required = listOf("q"),
    )

    private fun send(enhanced: Boolean, basePath: String = server.url("/relay").toString().trimEnd('/')): RecordedRequest {
        server.enqueue(MockResponse().setBody("""{"content":[],"usage":{"input_tokens":0,"output_tokens":0}}"""))
        val provider = AnthropicProvider(apiKey = "sk-test", model = LLMModel.claudeSonnet5, basePath = basePath)
        provider.enhancedCache = enhanced
        runCatching {
            runBlocking {
                provider.sendMessage(
                    listOf(
                        LLMMessage(LLMMessage.Role.USER, "first"),
                        LLMMessage(LLMMessage.Role.ASSISTANT, "ok"),
                        LLMMessage(LLMMessage.Role.USER, "second"),
                    ),
                    "system prompt",
                    1024,
                    tools = listOf(tool),
                    thinkingLevel = ThinkingLevel.OFF,
                )
            }
        }
        return server.takeRequest()
    }

    /** Every `cache_control` object in the body, labelled by where it sits. */
    private fun cacheControls(body: JSONObject): List<Pair<String, JSONObject>> {
        val out = mutableListOf<Pair<String, JSONObject>>()
        fun scan(where: String, arr: JSONArray?) {
            if (arr == null) return
            for (i in 0 until arr.length()) {
                val o = arr.optJSONObject(i) ?: continue
                o.optJSONObject("cache_control")?.let { out += where to it }
                (o.opt("content") as? JSONArray)?.let { scan(where, it) }
            }
        }
        scan("system", body.optJSONArray("system"))
        scan("tools", body.optJSONArray("tools"))
        scan("messages", body.optJSONArray("messages"))
        return out
    }

    @Test fun `enhanced cache on a relay sends ttl 1h on tools, system and messages plus the beta`() {
        val r = send(enhanced = true)
        assertTrue(r.path!!, r.path!!.startsWith("/relay/v1/messages"))
        val body = JSONObject(r.body.readUtf8())
        val ccs = cacheControls(body)
        assertEquals(setOf("system", "tools", "messages"), ccs.map { it.first }.toSet())
        for ((where, cc) in ccs) {
            assertEquals(where, "ephemeral", cc.getString("type"))
            assertEquals(where, "1h", cc.optString("ttl"))
        }
        val beta = r.getHeader("anthropic-beta") ?: ""
        assertEquals(beta, 1, beta.split(",").count { it == "extended-cache-ttl-2025-04-11" })
        assertFalse(beta.contains("oauth-2025-04-20"))
    }

    @Test fun `enhanced cache off on a relay keeps the 5 minute default and no beta`() {
        val r = send(enhanced = false)
        val body = JSONObject(r.body.readUtf8())
        val ccs = cacheControls(body)
        assertEquals(setOf("system", "tools", "messages"), ccs.map { it.first }.toSet())
        for ((where, cc) in ccs) assertFalse(where, cc.has("ttl"))
        assertFalse((r.getHeader("anthropic-beta") ?: "").contains("extended-cache-ttl-2025-04-11"))
    }
}
