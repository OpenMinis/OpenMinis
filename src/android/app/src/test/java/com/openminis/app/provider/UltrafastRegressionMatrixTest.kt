package com.openminis.app.provider

import com.openminis.app.data.FastModePrefs
import com.openminis.app.data.SpeedTier
import com.openminis.app.data.SpeedTiers
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.provider.openai.OpenAIProvider
import com.openminis.app.provider.openai.ServiceTierFallback
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261118-02] Regression matrix for the Ultrafast rule change: every model
 * and route that shares the speed-tier code sends the same `service_tier`, and
 * shows the same menu state, as under the previous rule - except the cases the
 * change is about.
 *
 * [previousRule] is the rule as it stood before (catalogue declares it, OR the
 * id is whitelisted: gpt-6-astra, gpt-6.2-sol). The matrix is compared against
 * it value by value, so the test fails on any difference that is not listed
 * in [intended].
 */
class UltrafastRegressionMatrixTest {

    @Before
    fun reset() {
        ServiceTierFallback.resetForTest()
        FastModePrefs.recordCatalogUltrafast(null, emptyList(), emptyList())
        FastModePrefs.setCachedTierForTest(SpeedTier.STANDARD)
    }

    @After
    fun tearDown() = reset()

    private val previousWhitelist = listOf("gpt-6-astra", "gpt-6.2-sol", "gpt-6-2-sol")

    private fun previousRule(model: LLMModel, declared: Collection<String>): Boolean =
        model.serviceTiers?.contains("ultrafast") == true ||
            model.id.lowercase() in declared ||
            previousWhitelist.any { model.id.lowercase().startsWith(it) }

    private val ids = listOf(
        // gpt-5.x
        "gpt-5", "gpt-5.2", "gpt-5.3-codex", "gpt-5.4", "gpt-5.4-mini", "gpt-5.5",
        // gpt-5.6-*
        "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
        // gpt-6-*
        "gpt-6-sol", "gpt-6-luna", "gpt-6-astra",
        // gpt-6.1-*
        "gpt-6.1-sol", "gpt-6.1-terra",
        // gpt-6.2-*
        "gpt-6.2-astra", "gpt-6.2-sol",
        // older gpt, o-series
        "gpt-4o", "gpt-4.1", "o1", "o3", "o3-mini", "o4-mini",
        // other vendors that reach the same builders through a relay
        "grok-4.3", "kimi-k3.1", "deepseek-v4-flash", "claude-sonnet-5", "gemini-3-pro",
    )

    /** Catalogue situations: no entry, entry with priority only, entry with none, entry with both. */
    private val tierSets: List<List<String>?> = listOf(null, listOf("priority"), emptyList(), listOf("priority", "ultrafast"))

    private fun m(id: String, tiers: List<String>?) = LLMModel(id, id, "OpenAI", supportsReasoning = true, serviceTiers = tiers)

    /** The (id, own tiers) pairs whose answer is MEANT to differ from the previous rule. */
    private fun intended(id: String, tiers: List<String>?): Boolean =
        // gpt-6-astra left the whitelist: not offered unless its entry declares it.
        (id == "gpt-6-astra" && tiers?.contains("ultrafast") != true) ||
            // gpt-6.2-sol listed by the catalogue without ultrafast: the catalogue wins.
            (id == "gpt-6.2-sol" && tiers != null && !tiers.contains("ultrafast"))

    @Test
    fun `eligibility is unchanged for every model except the intended cases`() {
        val none = emptyList<String>()
        var compared = 0
        for (id in ids) for (tiers in tierSets) {
            val model = m(id, tiers)
            val now = SpeedTiers.supportsUltrafast(model, none, none)
            val before = previousRule(model, none)
            if (intended(id, tiers)) {
                assertTrue("$id $tiers was offered before", before)
                assertFalse("$id $tiers is no longer offered", now)
            } else {
                assertEquals("$id $tiers", before, now)
                compared += 1
            }
        }
        assertEquals(ids.size * tierSets.size - 5, compared)
    }

    // ── What goes on the wire ────────────────────────────────────────────

    private val history = listOf(LLMMessage(LLMMessage.Role.USER, "hello"))

    private enum class Route { OFFICIAL_RESPONSES, RELAY_RESPONSES, AZURE_RESPONSES, CODEX_OAUTH, OFFICIAL_CHAT, RELAY_CHAT, XAI_CHAT, XAI_RESPONSES }

    private fun provider(route: Route, model: LLMModel): OpenAIProvider = when (route) {
        Route.OFFICIAL_RESPONSES -> OpenAIProvider(apiKey = "k", model = model, basePath = "https://api.openai.com/v1", useResponsesAPI = true)
        Route.RELAY_RESPONSES -> OpenAIProvider(apiKey = "k", model = model, basePath = "https://relay.example.com/v1", useResponsesAPI = true)
        Route.AZURE_RESPONSES -> OpenAIProvider(
            apiKey = "k", model = model, basePath = "https://x.openai.azure.com/openai/v1", useResponsesAPI = true, isAzure = true,
        )
        Route.CODEX_OAUTH -> OpenAIProvider(oauthTokenProvider = { "t" }, model = model)
        Route.OFFICIAL_CHAT -> OpenAIProvider(apiKey = "k", model = model, basePath = "https://api.openai.com/v1")
        Route.RELAY_CHAT -> OpenAIProvider(apiKey = "k", model = model, basePath = "https://relay.example.com/v1")
        Route.XAI_CHAT -> OpenAIProvider(apiKey = "k", model = model, basePath = "https://api.x.ai/v1").also { it.supportsPriorityProcessing = true }
        Route.XAI_RESPONSES -> OpenAIProvider(apiKey = "k", model = model, basePath = "https://api.x.ai/v1", useResponsesAPI = true)
            .also { it.supportsPriorityProcessing = true }
    }

    private fun isChat(route: Route) = route == Route.OFFICIAL_CHAT || route == Route.RELAY_CHAT || route == Route.XAI_CHAT

    private fun sent(route: Route, model: LLMModel): String? {
        val p = provider(route, model)
        val body = if (isChat(route)) {
            p.buildRequestBody(
                messages = history, systemPrompt = null, maxTokens = 1024, stream = false,
                temperature = null, imageParts = emptyList(),
            )
        } else {
            p.buildResponsesAPIBody(messages = history, systemPrompt = null, maxTokens = 1024, stream = false, imageParts = emptyList())
        }
        return body.optString("service_tier", "").takeIf { it.isNotEmpty() }
    }

    /** The wire value the previous rule produced for this route. */
    private fun previousWire(route: Route, model: LLMModel, chosen: SpeedTier): String? = when {
        route == Route.XAI_CHAT || route == Route.XAI_RESPONSES -> if (chosen == SpeedTier.STANDARD) null else "priority"
        isChat(route) -> null
        !model.id.contains("gpt", ignoreCase = true) -> null
        chosen == SpeedTier.STANDARD -> null
        chosen == SpeedTier.FAST -> "priority"
        else -> if (previousRule(model, emptyList())) "ultrafast" else "priority"
    }

    @Test
    fun `service_tier is unchanged on every route for standard and fast`() {
        var checked = 0
        for (chosen in listOf(SpeedTier.STANDARD, SpeedTier.FAST)) {
            FastModePrefs.setCachedTierForTest(chosen)
            for (route in Route.entries) for (id in ids) for (tiers in tierSets) {
                val model = m(id, tiers)
                assertEquals("$route $id $tiers $chosen", previousWire(route, model, chosen), sent(route, model))
                checked += 1
            }
        }
        assertEquals(2 * Route.entries.size * ids.size * tierSets.size, checked)
    }

    @Test
    fun `with ultrafast chosen only the intended cases send something else`() {
        FastModePrefs.setCachedTierForTest(SpeedTier.ULTRAFAST)
        var same = 0
        var changed = 0
        for (route in Route.entries) for (id in ids) for (tiers in tierSets) {
            val model = m(id, tiers)
            val before = previousWire(route, model, SpeedTier.ULTRAFAST)
            val now = sent(route, model)
            // The intended cases only differ where Ultrafast could be sent at all.
            if (intended(id, tiers) && before == "ultrafast") {
                assertEquals("$route $id $tiers", "priority", now)
                changed += 1
            } else {
                assertEquals("$route $id $tiers", before, now)
                same += 1
            }
        }
        // 5 intended (id, tiers) pairs on the 4 gpt Responses routes that carry the tier.
        assertEquals(5 * 4, changed)
        assertEquals(Route.entries.size * ids.size * tierSets.size - changed, same)
    }

    @Test
    fun `fast stays available and shown wherever it was`() {
        // The Fast gate does not read the Ultrafast rule: displayed() only maps a
        // chosen Ultrafast to Fast when Ultrafast is not eligible.
        for (chosen in SpeedTier.entries) for (fast in listOf(true, false)) {
            val shownWithout = SpeedTiers.displayed(chosen, fastEligible = fast, ultrafastEligible = false)
            val expected = when {
                !fast -> SpeedTier.STANDARD
                chosen == SpeedTier.ULTRAFAST -> SpeedTier.FAST
                else -> chosen
            }
            assertEquals("$chosen fast=$fast", expected, shownWithout)
            if (fast) assertEquals(chosen, SpeedTiers.displayed(chosen, fastEligible = true, ultrafastEligible = true))
        }
        val vm = com.openminis.app.ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("fast = entry != null && instance != null && (isXAI || responsesGpt),"))
        assertTrue(vm.contains("ultrafast = responsesGpt && com.openminis.app.data.SpeedTiers.supportsUltrafast(entry!!.model),"))
    }

    @Test
    fun `no route other than official and codex ever takes the refusal fallback`() {
        val f = ServiceTierFallback
        for (base in listOf(
            "https://relay.example.com/v1", "https://api.x.ai/v1", "https://api.moonshot.cn/v1",
            "https://openrouter.ai/api/v1", "https://api.deepseek.com/v1", "http://192.168.1.10:8317/v1",
        )) {
            assertFalse(base, f.routeAllowed(isCodexOAuth = false, isAzure = false, basePath = base))
        }
        assertFalse(f.routeAllowed(isCodexOAuth = false, isAzure = true, basePath = "https://api.openai.com/v1"))
        // A remembered refusal never rewrites a body that does not carry ultrafast,
        // so a request that was not Ultrafast is byte-identical with or without it.
        val key = f.key("https://api.openai.com/v1", "gpt-5.5")
        f.record(key)
        FastModePrefs.setCachedTierForTest(SpeedTier.FAST)
        val body = provider(Route.OFFICIAL_RESPONSES, m("gpt-5.5", null))
            .buildResponsesAPIBody(messages = history, systemPrompt = null, maxTokens = 1024, stream = false, imageParts = emptyList())
        val copy = org.json.JSONObject(body.toString())
        assertFalse(f.applyTo(body, key))
        assertEquals(copy.toString(), body.toString())
        assertNull(sent(Route.OFFICIAL_CHAT, m("gpt-5.5", null)))
    }
}
