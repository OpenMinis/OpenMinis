package com.openminis.app.provider

import com.openminis.app.ProductionSources
import com.openminis.app.data.FastModePrefs
import com.openminis.app.data.SpeedTier
import com.openminis.app.data.SpeedTiers
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.provider.openai.OpenAIProvider
import com.openminis.app.provider.openai.ServiceTierFallback
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261118-02] One Ultrafast rule: the catalogue decides for a model it
 * describes, the whitelist (gpt-6.2-sol) for one it does not; a refused
 * Ultrafast is re-sent as Fast on the official / Codex route only.
 */
class UltrafastRuleTest {

    private val none = emptyList<String>()
    private fun m(id: String, tiers: List<String>? = null) = LLMModel(id, id, "OpenAI", supportsReasoning = true, serviceTiers = tiers)

    @Before
    fun reset() {
        ServiceTierFallback.resetForTest()
        FastModePrefs.recordCatalogUltrafast(null, emptyList(), emptyList())
        FastModePrefs.setCachedTierForTest(SpeedTier.STANDARD)
    }

    @After
    fun tearDown() = reset()

    // ── The three catalogue situations, for the three models ─────────────

    @Test
    fun `the model's own catalogue entry is final`() {
        // The real catalogue: only 6.2 Sol declares ultrafast.
        assertTrue(SpeedTiers.supportsUltrafast(m("gpt-6.2-sol", listOf("priority", "ultrafast")), none, none))
        assertFalse(SpeedTiers.supportsUltrafast(m("gpt-6.2-astra", listOf("priority")), none, none))
        assertFalse(SpeedTiers.supportsUltrafast(m("gpt-6-astra", listOf("priority")), none, none))
        // Listed without it: no, even for the whitelisted id, even when an older record says yes.
        assertFalse(SpeedTiers.supportsUltrafast(m("gpt-6.2-sol", listOf("priority")), none, none))
        assertFalse(SpeedTiers.supportsUltrafast(m("gpt-6.2-sol", emptyList()), listOf("gpt-6.2-sol"), none))
        // Declared for a model the app has never heard of: yes.
        assertTrue(SpeedTiers.supportsUltrafast(m("gpt-7-nova", listOf("ultrafast")), none, none))
    }

    @Test
    fun `without an own entry the last recorded catalogue decides`() {
        val declared = listOf("gpt-6.2-sol")
        val tiered = listOf("gpt-6.2-sol", "gpt-6.2-astra", "gpt-6-astra", "gpt-5.5")
        assertEquals(true, SpeedTiers.catalogVerdict(m("gpt-6.2-sol"), declared, tiered))
        assertEquals(false, SpeedTiers.catalogVerdict(m("gpt-6.2-astra"), declared, tiered))
        assertEquals(false, SpeedTiers.catalogVerdict(m("gpt-6-astra"), declared, tiered))
        assertEquals(false, SpeedTiers.catalogVerdict(m("GPT-5.5"), declared, tiered))
        // The catalogue stopped declaring it for Sol: the whitelist does not bring it back.
        assertFalse(SpeedTiers.supportsUltrafast(m("gpt-6.2-sol"), none, tiered))
        // Not listed at all: no verdict.
        assertNull(SpeedTiers.catalogVerdict(m("gpt-6.3-terra"), declared, tiered))
    }

    @Test
    fun `with no catalogue at all only the whitelist speaks`() {
        assertTrue(SpeedTiers.supportsUltrafast(m("gpt-6.2-sol"), none, none))
        assertTrue(SpeedTiers.supportsUltrafast(m("gpt-6-2-sol"), none, none))
        assertFalse(SpeedTiers.supportsUltrafast(m("gpt-6.2-astra"), none, none))
        assertFalse(SpeedTiers.supportsUltrafast(m("gpt-6-astra"), none, none))
        for (id in listOf("gpt-6-sol", "gpt-6-luna", "gpt-6.1-sol", "gpt-6.1-terra", "gpt-5.6-sol", "gpt-5.5", "gpt-5.4-mini", "o3", "o4-mini", "grok-4", "kimi-k3")) {
            assertFalse(id, SpeedTiers.supportsUltrafast(m(id), none, none))
        }
    }

    @Test
    fun `a failed discovery leaves the last record in place`() {
        // Only a successful discovery calls recordUltrafast: the failure paths return before it.
        val src = ProductionSources.read("provider/openai/CodexModelsApi.kt")
        assertEquals(2, src.split("recordUltrafast(context, ").size - 1)
        assertTrue(src.contains("val tiered = models.filter { it.serviceTiers != null }.map { it.id.lowercase() }"))
        // The record is what the default arguments read.
        FastModePrefs.recordCatalogUltrafast(null, listOf("GPT-6.2-Sol"), listOf("gpt-6.2-sol", "GPT-6-Astra"))
        assertEquals(listOf("gpt-6.2-sol"), FastModePrefs.catalogUltrafastIds())
        assertEquals(listOf("gpt-6.2-sol", "gpt-6-astra"), FastModePrefs.catalogTieredIds())
        assertTrue(SpeedTiers.supportsUltrafast(m("gpt-6.2-sol")))
        assertFalse(SpeedTiers.supportsUltrafast(m("gpt-6-astra")))
        // An older caller that passes no listed ids does not wipe them.
        FastModePrefs.recordCatalogUltrafast(null, emptyList())
        assertEquals(listOf("gpt-6.2-sol", "gpt-6-astra"), FastModePrefs.catalogTieredIds())
    }

    // ── A stored Ultrafast choice on gpt-6-astra ─────────────────────────

    private fun provider(model: LLMModel, base: String = "https://api.openai.com/v1") =
        OpenAIProvider(apiKey = "k", model = model, basePath = base, useResponsesAPI = true)

    private fun sentTier(model: LLMModel, base: String = "https://api.openai.com/v1"): String? =
        provider(model, base)
            .buildResponsesAPIBody(listOf(LLMMessage(LLMMessage.Role.USER, "hi")), null, 1024, false, emptyList())
            .optString("service_tier", "").takeIf { it.isNotEmpty() }

    @Test
    fun `a stored ultrafast choice on gpt-6-astra is sent and shown as fast, and kept`() {
        FastModePrefs.setCachedTierForTest(SpeedTier.ULTRAFAST)
        for (astra in listOf(m("gpt-6-astra"), m("gpt-6-astra", listOf("priority")), m("gpt-6.2-astra", listOf("priority")))) {
            assertEquals("priority", sentTier(astra))
            val eligible = SpeedTiers.supportsUltrafast(astra)
            assertFalse(eligible)
            // The menu: no Ultrafast row, and the single switch reads Fast (on).
            assertEquals(SpeedTier.FAST, SpeedTiers.displayed(SpeedTier.ULTRAFAST, fastEligible = true, ultrafastEligible = eligible))
        }
        // The stored choice itself is untouched, so 6.2 Sol gets Ultrafast again.
        assertEquals(SpeedTier.ULTRAFAST, FastModePrefs.tier())
        assertEquals("ultrafast", sentTier(m("gpt-6.2-sol", listOf("priority", "ultrafast"))))
        assertEquals("ultrafast", sentTier(m("gpt-6.2-sol")))
    }

    // ── Refused Ultrafast ────────────────────────────────────────────────

    @Test
    fun `only a 400 or 422 that points at the tier is a tier refusal`() {
        val f = ServiceTierFallback
        assertTrue(f.isTierRejection(400, """{"error":{"message":"Unsupported value: 'ultrafast' is not supported with this model.","param":"service_tier"}}"""))
        assertTrue(f.isTierRejection(422, "Invalid service_tier"))
        assertTrue(f.isTierRejection(400, "The Ultrafast tier is not available for your plan"))
        assertTrue(f.isTierRejection(400, "unknown service tier"))
        // Other statuses, other parameters, size errors.
        assertFalse(f.isTierRejection(401, "service_tier"))
        assertFalse(f.isTierRejection(403, "service_tier"))
        assertFalse(f.isTierRejection(429, "service_tier ultrafast rate limited"))
        assertFalse(f.isTierRejection(500, "service_tier"))
        assertFalse(f.isTierRejection(400, "reasoning.effort: 'none' is not supported"))
        assertFalse(f.isTierRejection(400, "Invalid model"))
        assertFalse(f.isTierRejection(400, "context_length_exceeded while using service_tier ultrafast"))
    }

    @Test
    fun `the fallback is for the official base and the codex route only`() {
        val f = ServiceTierFallback
        assertTrue(f.routeAllowed(isCodexOAuth = true, isAzure = false, basePath = "https://chatgpt.com/backend-api/codex"))
        assertTrue(f.routeAllowed(isCodexOAuth = false, isAzure = false, basePath = "https://api.openai.com/v1"))
        assertFalse(f.routeAllowed(isCodexOAuth = false, isAzure = false, basePath = "https://relay.example.com/v1"))
        assertFalse(f.routeAllowed(isCodexOAuth = false, isAzure = true, basePath = "https://x.openai.azure.com"))
        assertFalse(f.routeAllowed(isCodexOAuth = false, isAzure = false, basePath = "https://api.x.ai/v1"))
    }

    @Test
    fun `a remembered refusal turns ultrafast into priority and nothing else`() {
        val f = ServiceTierFallback
        val key = f.key("https://api.openai.com/v1/", "GPT-6.2-Sol")
        assertEquals(key, f.key("https://api.openai.com/v1", "gpt-6.2-sol"))
        // Nothing remembered: untouched.
        val fresh = JSONObject().put("service_tier", "ultrafast")
        assertFalse(f.applyTo(fresh, key))
        assertEquals("ultrafast", fresh.getString("service_tier"))
        f.record(key)
        assertTrue(f.isRefused(key))
        val body = JSONObject().put("service_tier", "ultrafast")
        assertTrue(f.applyTo(body, key))
        assertEquals("priority", body.getString("service_tier"))
        // Fast and Standard requests are never rewritten.
        val fast = JSONObject().put("service_tier", "priority")
        assertFalse(f.applyTo(fast, key))
        assertEquals("priority", fast.getString("service_tier"))
        val standard = JSONObject()
        assertFalse(f.applyTo(standard, key))
        assertFalse(standard.has("service_tier"))
        // Another model, another endpoint: not affected.
        assertFalse(f.applyTo(JSONObject().put("service_tier", "ultrafast"), f.key("https://api.openai.com/v1", "gpt-7")))
        assertFalse(f.applyTo(JSONObject().put("service_tier", "ultrafast"), f.key("https://relay.example.com/v1", "gpt-6.2-sol")))
    }

    @Test
    fun `the request path re-sends once, and only for ultrafast on an allowed route`() {
        val src = ProductionSources.read("provider/openai/OpenAIProvider.kt")
        // The rewrite happens before the sent tier is read (log, routing hint, refusal check).
        val apply = src.indexOf("ServiceTierFallback.applyTo(body, tierKey)")
        val requested = src.indexOf("val requestedServiceTier = body.optString(\"service_tier\", \"\")")
        assertTrue(apply in 0 until requested)
        assertTrue(src.contains("ServiceTierFallback.routeAllowed(isCodexOAuth, isAzure, basePath)"))
        assertTrue(src.contains("tierFallbackAllowed && requestedServiceTier == ServiceTierFallback.ULTRAFAST &&"))
        assertTrue(src.contains("throw ServiceTierRejectedRetry(mapped)"))
        // One re-send: the catch block runs the attempt once more, with no loop.
        val retry = src.substring(src.indexOf("private fun retryOnTierRejection"))
            .substringBefore("private fun retryOnEndpointMismatch")
        assertEquals(2, retry.split("attempt().collect { emit(it) }").size - 1)
        assertFalse(retry.contains("while"))
        assertEquals(1, src.split("retryOnTierRejection {").size - 1)
    }
}
