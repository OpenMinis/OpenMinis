package com.openminis.app.provider

import com.openminis.app.ProductionSources
import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ModelEntry
import com.openminis.app.data.model.ModelOverrides
import com.openminis.app.data.model.ThinkingLevel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FIX-261127-01] Port of iOS 0c0ef1798 (FIX-261122-04, OpenMinis#604): a
 * stored entry's effort tiers follow what the in-memory models.dev registry
 * declares now, at read time, without loading the registry and without
 * rewriting the stored model.
 */
class ModelsDevCurrentEffortOverlayTest {

    private fun dev(id: String, values: List<String>?, noTiers: Boolean = false) = ModelsDevApi.ModelDevEntry(
        id = id, name = id, family = null, contextWindow = 1_000_000, maxOutputTokens = 384_000,
        reasoning = true, interleavedField = null, inputModalities = null, outputModalities = null,
        reasoningEffortValues = values, declaresNoEffortTiers = noTiers, releaseDate = null, outputCost = null,
    )

    private fun provider(id: String, vararg models: ModelsDevApi.ModelDevEntry) =
        ModelsDevApi.ProviderEntry(id = id, name = id, api = null, models = models.associateBy { it.id })

    private val liveDeepSeek = mapOf(
        "deepseek" to provider("deepseek", dev("deepseek-v4-flash", listOf("low", "high", "max"))),
        "openai" to provider("openai", dev("gpt-x-think", listOf("low", "medium", "high"))),
        "acme" to provider("acme", dev("silent-tiers", null, noTiers = true)),
        "github-copilot" to provider("github-copilot", dev("copilot-model", listOf("low", "medium", "high", "xhigh", "max"))),
    )

    private val staleDeepSeek = LLMModel(
        "deepseek-v4-flash", "DeepSeek V4 Flash", "DeepSeek",
        supportsReasoning = true, reasoningEffortValues = listOf("high", "max"),
    )

    private fun entry(model: LLMModel, overrides: ModelOverrides = ModelOverrides()) =
        ModelEntry(providerInstanceId = "p", baseModel = model, overrides = overrides)

    @Before fun clean() = ModelsDevApi.setRegistryForTest(null, 0L)
    @After fun reset() = ModelsDevApi.setRegistryForTest(null, 0L)

    // ── The reported case ───────────────────────────────────────────────

    @Test fun `a stale DeepSeek entry offers Low, High and Max from the live registry`() {
        val e = entry(staleDeepSeek)
        assertEquals("before the registry is in memory", listOf(ThinkingLevel.HIGH, ThinkingLevel.MAX),
            e.model.selectableThinkingLevels)

        ModelsDevApi.setRegistryForTest(liveDeepSeek, 1_000L)
        assertEquals(listOf(ThinkingLevel.LOW, ThinkingLevel.HIGH, ThinkingLevel.MAX), e.model.selectableThinkingLevels)
        assertEquals(listOf("low", "high", "max"), e.model.reasoningEffortValues)
        assertEquals("baseModel is never rewritten", listOf("high", "max"), e.baseModel.reasoningEffortValues)
        assertSame(staleDeepSeek, e.baseModel)

        val decl = ModelsDevApi.currentEffortDeclaration(staleDeepSeek)!!
        assertEquals(listOf("low", "high", "max"), decl.values)
        assertFalse("a relay-style name hits stage 2, not its own provider", decl.authoritative)
        assertFalse(decl.declaresNoTiers)
    }

    @Test fun `the bundled catalog lifts a stale DeepSeek entry too`() {
        val assets = java.io.File(ProductionSources.mainRoot()!!.parentFile.parentFile.parentFile.parentFile, "assets")
        val bundled = ModelsDevApi.parseRegistry(java.io.File(assets, "models-dev-api.json").readText())!!
        ModelsDevApi.setRegistryForTest(bundled, 2_000L)
        val t0 = System.nanoTime()
        val levels = entry(staleDeepSeek).model.selectableThinkingLevels
        val firstMs = (System.nanoTime() - t0) / 1_000_000
        assertEquals(listOf(ThinkingLevel.LOW, ThinkingLevel.HIGH, ThinkingLevel.MAX), levels)
        println("[FIX-261127-01] first overlay read against the bundled catalog: ${firstMs} ms")
        val t1 = System.nanoTime()
        repeat(1_000) { entry(staleDeepSeek).model }
        println("[FIX-261127-01] 1000 memoized reads: ${(System.nanoTime() - t1) / 1_000_000} ms")
    }

    // ── Overrides (and 91dc615c3) ───────────────────────────────────────

    @Test fun `an entry with overrides keeps its tiers and gets the overlay, ceiling and promotion intact`() {
        val base = LLMModel("gpt-x-think", "GPT X", "OpenAI", contextWindow = 200_000,
            supportsReasoning = false, reasoningEffortValues = listOf("high"))
        val e = entry(base, ModelOverrides(displayName = "Mine", contextWindow = 64_000,
            maxThinkingLevel = ThinkingLevel.HIGH))

        val before = e.model
        assertEquals("the copy() rebuild keeps the stored tiers", listOf("high"), before.reasoningEffortValues)

        ModelsDevApi.setRegistryForTest(liveDeepSeek, 1_000L)
        val m = e.model
        assertEquals(listOf("low", "medium", "high"), m.reasoningEffortValues)
        assertEquals("Mine", m.displayName)
        assertEquals(64_000, m.contextWindow)
        assertEquals(ThinkingLevel.HIGH, m.thinkingCeilingOverride)
        assertEquals("an enabled ceiling still promotes reasoning", true, m.supportsReasoning)
        assertEquals(ThinkingLevel.HIGH, m.requestMaxThinkingLevel)
        assertEquals(ThinkingLevel.HIGH, e.effectiveMaxThinkingLevel)
        assertTrue("own provider (stage 1) is authoritative",
            ModelsDevApi.currentEffortDeclaration(base)!!.authoritative)
        assertEquals(listOf("high"), e.baseModel.reasoningEffortValues)
    }

    // ── Never loads the registry ────────────────────────────────────────

    @Test fun `before the registry is in memory nothing is loaded and stored tiers stand`() {
        assertFalse(ModelsDevApi.isRegistryInMemoryForTest())
        assertNull(ModelsDevApi.currentEffortDeclaration(staleDeepSeek))
        assertFalse("the lookup did not load or parse anything", ModelsDevApi.isRegistryInMemoryForTest())
        val e = entry(staleDeepSeek)
        assertSame("no overlay, no copy", staleDeepSeek, e.model)
    }

    @Test fun `currentEffortDeclaration never reaches a registry loader or the object lock`() {
        val src = ProductionSources.read("provider/ModelsDevApi.kt")
        val body = src.substringAfter("fun currentEffortDeclaration(model: LLMModel): EffortDeclaration? {")
            .substringBefore("\n    }\n")
        assertTrue(body.contains("val registry = cachedRegistry ?: return null"))
        for (forbidden in listOf("loadRegistry", "registrySnapshot", "loadDiskCache", "loadBundledRegistry",
            "refreshFromNetwork", "synchronized(this)")) {
            assertFalse(forbidden, body.contains(forbidden))
        }
    }

    // ── Copilot ─────────────────────────────────────────────────────────

    @Test fun `GitHub Copilot keeps its own tiers`() {
        ModelsDevApi.setRegistryForTest(liveDeepSeek, 1_000L)
        val copilot = LLMModel("deepseek-v4-flash", "DeepSeek V4 Flash", "GitHub Copilot",
            supportsReasoning = true, reasoningEffortValues = listOf("high"))
        assertTrue("the catalog does have an entry for the id",
            ModelsDevApi.currentEffortDeclaration(copilot) != null)
        assertSame(copilot, ModelEntry.withCurrentEffortTiers(copilot))
        // entry.model is a copy here (Copilot's provider default fills the
        // modalities), but its tiers are Copilot's own.
        val e = entry(copilot)
        assertEquals(listOf("high"), e.model.reasoningEffortValues)
        assertEquals(listOf(ThinkingLevel.HIGH), e.model.selectableThinkingLevels)
    }

    // ── Silent catalog, negative memo, invalidation ─────────────────────

    @Test fun `a silent catalog keeps stored tiers, the miss is memoized, and a new registry is read`() {
        val registry = liveDeepSeek.toMutableMap()
        ModelsDevApi.setRegistryForTest(registry, 1_000L)
        val unknown = LLMModel("zz-unknown-model-7", "ZZ", "Custom", reasoningEffortValues = listOf("high"))
        assertNull(ModelsDevApi.currentEffortDeclaration(unknown))
        assertSame(unknown, entry(unknown).model)

        // Same registry object, same stamp: the memoized miss answers, even
        // though the map was changed behind its back.
        registry["zz"] = provider("zz", dev("zz-unknown-model-7", listOf("low", "high")))
        assertNull("negative memo hit", ModelsDevApi.currentEffortDeclaration(unknown))

        // A refresh moves the stamp: the memo is dropped.
        ModelsDevApi.setRegistryForTest(registry, 2_000L)
        assertEquals(listOf("low", "high"), ModelsDevApi.currentEffortDeclaration(unknown)?.values)
        assertEquals(listOf(ThinkingLevel.LOW, ThinkingLevel.HIGH), entry(unknown).model.selectableThinkingLevels)
    }

    @Test fun `a different registry object with the same stamp also drops the memo`() {
        ModelsDevApi.setRegistryForTest(liveDeepSeek, 1_000L)
        assertEquals(listOf("low", "high", "max"), ModelsDevApi.currentEffortDeclaration(staleDeepSeek)?.values)
        val updated = liveDeepSeek + ("deepseek" to provider("deepseek",
            dev("deepseek-v4-flash", listOf("low", "medium", "high", "max"))))
        ModelsDevApi.setRegistryForTest(updated, 1_000L)
        assertEquals(listOf("low", "medium", "high", "max"), ModelsDevApi.currentEffortDeclaration(staleDeepSeek)?.values)
        assertEquals(listOf(ThinkingLevel.LOW, ThinkingLevel.MEDIUM, ThinkingLevel.HIGH, ThinkingLevel.MAX),
            entry(staleDeepSeek).model.selectableThinkingLevels)
    }

    // ── declaresNoTiers ─────────────────────────────────────────────────

    @Test fun `an affirmative no-tiers declaration is overlaid`() {
        ModelsDevApi.setRegistryForTest(liveDeepSeek, 1_000L)
        val m = LLMModel("silent-tiers", "Silent", "Custom", supportsReasoning = true)
        assertNull(m.declaresNoEffortTiers)
        val decl = ModelsDevApi.currentEffortDeclaration(m)!!
        assertTrue(decl.declaresNoTiers)
        assertNull(decl.values)
        val e = entry(m)
        assertEquals(true, e.model.declaresNoEffortTiers)
        assertNull(e.model.reasoningEffortValues)
        assertNull("baseModel untouched", e.baseModel.declaresNoEffortTiers)
    }

    @Test fun `an unchanged declaration returns the same instance`() {
        ModelsDevApi.setRegistryForTest(liveDeepSeek, 1_000L)
        val current = staleDeepSeek.copy(reasoningEffortValues = listOf("low", "high", "max"))
        assertSame(current, ModelEntry.withCurrentEffortTiers(current))
    }

    @Test fun `ModelEntry_model routes through the overlay`() {
        val src = ProductionSources.read("data/model/ProviderConfig.kt")
        assertTrue(src.contains("get() = withCurrentEffortTiers(overriddenModel)"))
        assertTrue(src.contains("if (model.provider == \"GitHub Copilot\") return model"))
    }
}
