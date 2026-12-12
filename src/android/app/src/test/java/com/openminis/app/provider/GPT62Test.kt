package com.openminis.app.provider

import com.openminis.app.data.SpeedTier
import com.openminis.app.data.SpeedTiers
import com.openminis.app.data.model.LLMMessage
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.data.model.inferContextWindowTokens
import com.openminis.app.provider.openai.OpenAIModelsApi
import com.openminis.app.provider.openai.OpenAIProvider
import com.openminis.app.provider.thinking.ThinkingRuleResolver
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261118-02] GPT-6.2 Astra / Sol: the built-in Codex list, the thinking
 * ceiling, the off tier (the API rejects effort "none"), the context window on
 * an API key or a relay, and Ultrafast (Sol only).
 */
class GPT62Test {

    private val ids = listOf("gpt-6.2-astra", "gpt-6.2-sol")

    private fun model(id: String, tiers: List<String>? = null, ctx: Int? = null) = LLMModel(
        id = id,
        displayName = id,
        provider = "OpenAI",
        contextWindow = ctx,
        supportsReasoning = true,
        reasoningEffortValues = tiers,
    )

    // ── Built-in list ────────────────────────────────────────────────────

    @Test
    fun `both ids lead the codex oauth list with explicit reasoning and limits`() {
        val list = OpenAIModelsApi.fetchModelsOAuth()
        assertEquals(ids, list.take(2).map { it.id })
        val astra = list.first { it.id == "gpt-6.2-astra" }
        val sol = list.first { it.id == "gpt-6.2-sol" }
        assertEquals(true, astra.supportsReasoning)
        assertEquals(true, sol.supportsReasoning)
        assertEquals(272_000, astra.contextWindow)
        assertEquals(500_000, sol.contextWindow)
        assertEquals(128_000, astra.maxOutputTokens)
        assertEquals(128_000, sol.maxOutputTokens)
        // The explicit Codex window wins over the API-route id rule.
        assertEquals(272_000, astra.contextWindowTokens)
        assertEquals(500_000, sol.contextWindowTokens)
        assertEquals(list.size, list.map { it.id }.distinct().size)
    }

    // ── Thinking ceiling ─────────────────────────────────────────────────

    @Test
    fun `the ceiling is MAX for both spellings, and neighbours are unchanged`() {
        for (id in ids + listOf("gpt-6-2-astra", "gpt-6-2-sol", "GPT-6.2-Sol", "gpt-6.2-sol-2026-11-01")) {
            assertEquals(id, ThinkingLevel.MAX, ThinkingLevelCatalog.declaredMaxLevel(id))
        }
        for (m in OpenAIModelsApi.fetchModelsOAuth().filter { it.id in ids }) {
            assertEquals(m.id, ThinkingLevel.MAX, m.catalogMaxThinkingLevel)
        }
        // "gpt-6-sol" is not a prefix of "gpt-6.2-sol": the 6.2 rule is its own.
        assertFalse("gpt-6.2-sol".startsWith("gpt-6-sol"))
        assertFalse("gpt-6.2-astra".startsWith("gpt-6-astra"))
        assertEquals(ThinkingLevel.MAX, ThinkingLevelCatalog.declaredMaxLevel("gpt-6-astra"))
        assertEquals(ThinkingLevel.MAX, ThinkingLevelCatalog.declaredMaxLevel("gpt-6.1-sol"))
        assertEquals(ThinkingLevel.XHIGH, ThinkingLevelCatalog.declaredMaxLevel("gpt-5.5"))
    }

    @Test
    fun `gpt-6_2 stays inside the gpt-6 reasoning family`() {
        for (id in ids) assertTrue(id.startsWith("gpt-6"))
        val src = com.openminis.app.ProductionSources.read("provider/thinking/ThinkingRuleResolver.kt")
        assertTrue(src.contains("ThinkingRule.Scope.ModelPattern(\"gpt-6*\")"))
        assertTrue(src.contains("lid.startsWith(\"gpt-6\")"))
    }

    // ── Off tier ─────────────────────────────────────────────────────────

    @Test
    fun `off never becomes none for gpt-6_2`() {
        val r = ThinkingRuleResolver
        for (id in ids + listOf("gpt-6-2-sol", "openai/gpt-6.2-astra")) {
            assertEquals(id, "low", r.offEffortForModel("none", id, null))
            assertEquals(id, "low", r.offEffortForModel("none", id, emptyList()))
            assertEquals(id, "low", r.offEffortForModel("none", id, listOf("low", "medium", "high", "xhigh", "max", "ultra")))
            // A list that claims "none" does not bring it back.
            assertEquals(id, "low", r.offEffortForModel("none", id, listOf("none", "low", "high"), clampDeclared = true))
            // Lowest declared tier, never higher than it has to be.
            assertEquals(id, "medium", r.offEffortForModel("none", id, listOf("max", "medium")))
            // Another vendor's off value is not this rule's business.
            assertEquals(id, "minimal", r.offEffortForModel("minimal", id, null))
        }
    }

    @Test
    fun `other models keep their off tier`() {
        val r = ThinkingRuleResolver
        for (id in listOf("gpt-6-astra", "gpt-6.1-sol", "gpt-5.5", "o4-mini", "gpt-6-2026-01-01")) {
            assertEquals(id, "none", r.offEffortForModel("none", id, null))
            assertEquals(id, "none", r.offEffortForModel("none", id, listOf("low", "high")))
            assertEquals(id, "low", r.offEffortForModel("none", id, listOf("low", "high"), clampDeclared = true))
        }
    }

    private fun provider(m: LLMModel, responses: Boolean) = OpenAIProvider(
        apiKey = "k",
        model = m,
        basePath = "https://api.openai.com/v1",
        useResponsesAPI = responses,
    )

    private fun responsesEffort(m: LLMModel, level: ThinkingLevel = ThinkingLevel.OFF): String? =
        provider(m, responses = true).buildResponsesAPIBody(
            messages = listOf(LLMMessage(LLMMessage.Role.USER, "hi")),
            systemPrompt = null,
            maxTokens = 4096,
            stream = false,
            thinkingLevel = level,
        ).optJSONObject("reasoning")?.optString("effort")?.takeIf { it.isNotEmpty() }

    private fun chatEffort(m: LLMModel, level: ThinkingLevel = ThinkingLevel.OFF): String? {
        val b: JSONObject = provider(m, responses = false).buildRequestBody(
            messages = listOf(LLMMessage(LLMMessage.Role.USER, "hi")),
            systemPrompt = null,
            maxTokens = 4096,
            stream = false,
            temperature = null,
            imageParts = emptyList(),
            tools = emptyList(),
            thinkingLevel = level,
        )
        return b.optString("reasoning_effort").takeIf { it.isNotEmpty() }
    }

    @Test
    fun `official openai sends low for off on both request shapes`() {
        for (id in ids) {
            // No declared tiers: what /v1/models gives before any enrichment.
            assertEquals(id, "low", responsesEffort(model(id)))
            assertEquals(id, "low", chatEffort(model(id)))
            // Declared tiers, with and without a wrong "none".
            val declared = model(id, listOf("low", "medium", "high", "xhigh", "max"))
            assertEquals(id, "low", responsesEffort(declared))
            assertEquals(id, "low", chatEffort(declared))
            val wrong = model(id, listOf("none", "low", "medium"))
            assertNotEquals(id, "none", responsesEffort(wrong))
            assertNotEquals(id, "none", chatEffort(wrong))
        }
    }

    @Test
    fun `an enabled level is sent as chosen`() {
        for (id in ids) {
            assertEquals("high", responsesEffort(model(id), ThinkingLevel.HIGH))
            assertEquals("high", chatEffort(model(id), ThinkingLevel.HIGH))
            assertEquals("max", responsesEffort(model(id), ThinkingLevel.MAX))
        }
    }

    @Test
    fun `off on the older models is what it was`() {
        assertEquals("none", responsesEffort(model("gpt-5.3")))
        assertEquals("none", chatEffort(model("gpt-5.3")))
        assertEquals("none", chatEffort(model("gpt-6-astra", listOf("low", "medium", "high", "xhigh", "max"))))
        assertEquals("low", responsesEffort(model("gpt-6-astra", listOf("low", "medium", "high", "xhigh", "max"))))
    }

    // ── Context window ───────────────────────────────────────────────────

    @Test
    fun `an uncatalogued gpt-6_2 is 1_05M on both heuristics`() {
        for (id in ids + listOf("gpt-6-2-astra", "gpt-6-2-sol", "openai/gpt-6.2-sol", "gpt-6.2-sol-2026-11-01")) {
            val m = model(id)
            assertEquals(id, 1_050_000, m.contextWindowTokens)
            assertEquals(id, 1_050_000, inferContextWindowTokens(m))
        }
        // A reported window still wins.
        assertEquals(272_000, model("gpt-6.2-astra", ctx = 272_000).contextWindowTokens)
        assertEquals(272_000, inferContextWindowTokens(model("gpt-6.2-astra", ctx = 272_000)))
        // A dated gpt-6 id is not taken for 6.2.
        assertNotEquals(1_050_000, model("gpt-6-2026-01-01").contextWindowTokens)
        assertNotEquals(1_050_000, inferContextWindowTokens(model("gpt-6-2026-01-01")))
        assertEquals(400_000, model("gpt-5.6-sol").contextWindowTokens)
    }

    // ── Speed tier ───────────────────────────────────────────────────────

    @Test
    fun `ultrafast is offered on 6_2 sol and not on 6_2 astra`() {
        val none = emptyList<String>()
        assertTrue(SpeedTiers.supportsUltrafast(model("gpt-6.2-sol"), none))
        assertFalse(SpeedTiers.supportsUltrafast(model("gpt-6.2-astra"), none))
        assertEquals(SpeedTier.ULTRAFAST, SpeedTiers.effective(SpeedTier.ULTRAFAST, model("gpt-6.2-sol"), catalogIds = none))
        assertEquals(SpeedTier.FAST, SpeedTiers.effective(SpeedTier.ULTRAFAST, model("gpt-6.2-astra"), catalogIds = none))
        assertEquals(SpeedTier.FAST, SpeedTiers.effective(SpeedTier.FAST, model("gpt-6.2-astra"), catalogIds = none))
    }

    @Test
    fun `the catalogue's own declaration decides first`() {
        val none = emptyList<String>()
        // Astra with only "priority" declared: Fast, no Ultrafast.
        val astra = model("gpt-6.2-astra").copy(serviceTiers = listOf("priority"))
        assertFalse(SpeedTiers.catalogDeclaresUltrafast(astra, none))
        assertFalse(SpeedTiers.supportsUltrafast(astra, none))
        // Sol as the catalogue describes it.
        val sol = model("gpt-6.2-sol").copy(serviceTiers = listOf("priority", "ultrafast"))
        assertTrue(SpeedTiers.catalogDeclaresUltrafast(sol, none))
        // A later catalogue that declares it for another model is followed.
        val later = model("gpt-6.3-terra").copy(serviceTiers = listOf("ultrafast"))
        assertTrue(SpeedTiers.supportsUltrafast(later, none))
    }
}
