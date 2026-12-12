package com.openminis.app.provider

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ModelEntry
import com.openminis.app.data.model.ModelOverrides
import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.provider.anthropic.AnthropicProvider
import com.openminis.app.provider.openai.OpenAIModelsApi
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261126-02] Port of iOS 8cc76bb25 (OpenMinis#616) causes 2-4:
 * the request clamp honours the entry's thinking ceiling, a custom
 * endpoint's /v1/models reasoning fields are read, and a models.dev
 * cross-provider guess cannot overwrite the endpoint's own answer.
 */
class ThinkingOverrideAndDiscoveryTest {

    // ── Cause 2: the request clamp follows overrides.maxThinkingLevel ────

    private val plain = LLMModel("flash-next", "Flash Next", "Custom", supportsReasoning = false)

    private fun entry(overrides: ModelOverrides) =
        ModelEntry(providerInstanceId = "p", baseModel = plain, overrides = overrides)

    private fun clamp(model: LLMModel, level: ThinkingLevel) =
        AnthropicProvider(apiKey = "k", model = model).clampThinkingLevel(level)

    @Test fun `an enabled ceiling on a non-reasoning model is sent, not cut to Off`() {
        val e = entry(ModelOverrides(maxThinkingLevel = ThinkingLevel.HIGH))
        val m = e.model
        assertEquals(ThinkingLevel.OFF, plain.catalogMaxThinkingLevel)
        assertEquals(ThinkingLevel.HIGH, m.thinkingCeilingOverride)
        assertEquals(ThinkingLevel.HIGH, m.requestMaxThinkingLevel)
        assertEquals(e.effectiveMaxThinkingLevel, m.requestMaxThinkingLevel)
        assertEquals(true, m.supportsReasoning)
        assertEquals(ThinkingLevel.HIGH, clamp(m, ThinkingLevel.HIGH))
        assertEquals("still clamped to the ceiling", ThinkingLevel.HIGH, clamp(m, ThinkingLevel.MAX))
        assertEquals(ThinkingLevel.LOW, clamp(m, ThinkingLevel.LOW))
    }

    @Test fun `an explicit reasoning override still wins`() {
        val m = entry(ModelOverrides(supportsReasoning = false, maxThinkingLevel = ThinkingLevel.HIGH)).model
        assertEquals(false, m.supportsReasoning)
        assertEquals(ThinkingLevel.HIGH, m.thinkingCeilingOverride)
    }

    @Test fun `an Off ceiling does not mark the model reasoning, and no override stays Off`() {
        val off = entry(ModelOverrides(maxThinkingLevel = ThinkingLevel.OFF)).model
        assertEquals(false, off.supportsReasoning)
        assertEquals(ThinkingLevel.OFF, clamp(off, ThinkingLevel.HIGH))
        val none = entry(ModelOverrides()).model
        assertNull(none.thinkingCeilingOverride)
        assertEquals(false, none.supportsReasoning)
        assertEquals(ThinkingLevel.OFF, none.requestMaxThinkingLevel)
        assertEquals(ThinkingLevel.OFF, clamp(none, ThinkingLevel.HIGH))
        assertEquals("no override: the catalog ceiling", plain.catalogMaxThinkingLevel, plain.requestMaxThinkingLevel)
    }

    @Test fun `a model the catalog left unknown keeps its unknown flag`() {
        val unknown = plain.copy(supportsReasoning = null)
        val m = ModelEntry(providerInstanceId = "p", baseModel = unknown,
            overrides = ModelOverrides(maxThinkingLevel = ThinkingLevel.HIGH)).model
        assertNull(m.supportsReasoning)
    }

    @Test fun `the runtime ceiling is never encoded`() {
        val json = Json { encodeDefaults = true }
        val m = entry(ModelOverrides(maxThinkingLevel = ThinkingLevel.HIGH)).model
        val encoded = json.encodeToString(m)
        assertFalse(encoded, encoded.contains("thinkingCeilingOverride"))
        assertEquals("byte-for-byte what the same model without it encodes",
            json.encodeToString(m.copy(thinkingCeilingOverride = null)), encoded)
        assertNull(json.decodeFromString<LLMModel>(encoded).thinkingCeilingOverride)
        val stored = json.encodeToString(entry(ModelOverrides(maxThinkingLevel = ThinkingLevel.HIGH)))
        assertFalse(stored.contains("thinkingCeilingOverride"))
    }

    @Test fun `LLMProvider clamps to requestMaxThinkingLevel`() {
        val src = ProductionSources.read("provider/LLMProvider.kt")
        val fn = src.substringAfter("fun clampThinkingLevel(").substringBefore("\n    }\n")
        assertTrue(fn.contains("val ceiling = model.requestMaxThinkingLevel"))
    }

    // ── Cause 3: /v1/models reasoning fields ─────────────────────────────

    private fun rr(json: String) = OpenAIModelsApi.reportedReasoning(JSONObject(json))

    @Test fun `strict booleans are read in order`() {
        assertEquals(true, rr("""{"id":"m","reasoning":true}"""))
        assertEquals(false, rr("""{"id":"m","reasoning":false}"""))
        assertEquals(true, rr("""{"id":"m","supports_reasoning":true}"""))
        assertEquals(false, rr("""{"id":"m","supports_reasoning":false}"""))
        assertEquals(true, rr("""{"id":"m","capabilities":{"reasoning":true}}"""))
        assertEquals(false, rr("""{"id":"m","capabilities":{"reasoning":false}}"""))
        assertEquals("reasoning before supports_reasoning", false, rr("""{"reasoning":false,"supports_reasoning":true}"""))
    }

    @Test fun `numbers, strings and objects are not booleans`() {
        assertNull(rr("""{"reasoning":1}"""))
        assertNull(rr("""{"reasoning":0}"""))
        assertNull(rr("""{"reasoning":"true"}"""))
        assertNull(rr("""{"supports_reasoning":"false"}"""))
        assertNull(rr("""{"reasoning":{"effort":"high"}}"""))
        assertNull(rr("""{"capabilities":{"reasoning":"yes"}}"""))
        assertEquals("a non-boolean falls through to the next field", true, rr("""{"reasoning":"x","supports_reasoning":true}"""))
        assertNull(rr("""{"id":"m"}"""))
    }

    @Test fun `supported_parameters naming a reasoning parameter means true`() {
        for (p in listOf("reasoning", "reasoning_effort", "include_reasoning", "thinking", "enable_thinking", "Reasoning_Effort", "ENABLE_THINKING")) {
            assertEquals(p, true, rr("""{"supported_parameters":["temperature","$p"]}"""))
        }
        assertNull("a list without one stays unknown", rr("""{"supported_parameters":["temperature","top_p","tools"]}"""))
        assertNull(rr("""{"supported_parameters":[]}"""))
        assertNull("non-string entries are skipped", rr("""{"supported_parameters":[1,{"reasoning":true}]}"""))
        assertEquals("an explicit boolean beats the list", false,
            rr("""{"reasoning":false,"supported_parameters":["reasoning_effort"]}"""))
    }

    @Test fun `the parser stamps the endpoint's answer before the id guess`() {
        val src = ProductionSources.read("provider/openai/OpenAIModelsApi.kt")
        assertTrue(src.contains("supportsReasoning = reportedReasoning(obj) ?: if (knownReasoning) true else null,"))
    }

    // ── Cause 4: models.dev merge ────────────────────────────────────────

    @Test fun `the model's own provider wins`() {
        assertEquals(false, ModelsDevApi.mergedReasoning(true, false, authoritative = true))
        assertEquals(true, ModelsDevApi.mergedReasoning(false, true, authoritative = true))
        assertEquals(true, ModelsDevApi.mergedReasoning(null, true, authoritative = true))
    }

    @Test fun `a cross-provider guess only fills an unknown`() {
        assertEquals(true, ModelsDevApi.mergedReasoning(true, false, authoritative = false))
        assertEquals(false, ModelsDevApi.mergedReasoning(false, true, authoritative = false))
        assertEquals(true, ModelsDevApi.mergedReasoning(null, true, authoritative = false))
        assertEquals(false, ModelsDevApi.mergedReasoning(null, false, authoritative = false))
    }

    @Test fun `a silent catalog keeps the current value`() {
        for (auth in listOf(true, false)) {
            assertEquals(true, ModelsDevApi.mergedReasoning(true, null, auth))
            assertEquals(false, ModelsDevApi.mergedReasoning(false, null, auth))
            assertNull(ModelsDevApi.mergedReasoning(null, null, auth))
        }
    }

    private fun dev(reasoning: Boolean?) = ModelsDevApi.ModelDevEntry(
        id = "inkling", name = "Inkling", family = null,
        contextWindow = null, maxOutputTokens = null, reasoning = reasoning, interleavedField = null,
        inputModalities = null, outputModalities = null, reasoningEffortValues = null,
        releaseDate = null, outputCost = null,
    )

    @Test fun `applyDevData applies the merge and the match carries authority`() {
        val reported = LLMModel("inkling", "Inkling", "Custom", supportsReasoning = true)
        assertEquals(true, ModelsDevApi.applyDevData(reported, dev(false)).supportsReasoning)
        assertEquals(false, ModelsDevApi.applyDevData(reported, dev(false), authoritative = true).supportsReasoning)
        assertEquals(false, ModelsDevApi.applyDevData(reported.copy(supportsReasoning = null), dev(false)).supportsReasoning)

        val own = ModelsDevApi.ProviderEntry(id = "openai", name = "OpenAI", api = null, models = mapOf("inkling" to dev(false)))
        val other = ModelsDevApi.ProviderEntry(id = "nano-gpt", name = "nano-gpt", api = null, models = mapOf("inkling" to dev(false)))
        assertEquals(true, ModelsDevApi.resolveDevMatch(mapOf("openai" to own), "OpenAI", "inkling")?.second)
        assertEquals(false, ModelsDevApi.resolveDevMatch(mapOf("nano-gpt" to other), "Custom", "inkling")?.second)
        assertNull(ModelsDevApi.resolveDevMatch(mapOf("nano-gpt" to other), "Custom", "nothing-like-it"))
    }

    @Test fun `both enrich paths pass the match's authority`() {
        val src = ProductionSources.read("provider/ModelsDevApi.kt")
        assertTrue(src.contains("return applyDevData(model, devModel, authoritative)"))
        assertTrue(src.contains("?.let { (devModel, authoritative) -> applyDevData(model, devModel, authoritative) } ?: model"))
        assertTrue(src.contains("supportsReasoning = mergedReasoning(model.supportsReasoning, devModel.reasoning, authoritative),"))
    }
}
