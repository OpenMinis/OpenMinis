package com.openminis.app.provider

import com.openminis.app.ProductionSources
import com.openminis.app.provider.thinking.ThinkingRuleResolver
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261112-01] Port of iOS 3d1095b95 (FIX-261112-05). A relay that puts
 * its own name in FRONT of the model's - a CLIProxyAPI plugin publishing Kimi
 * K3.1 as `<plugin>-kimi-k3.1` - matched nothing, because every resolver
 * stage anchors on the start of the id. The model then had no effort tiers:
 * the picker offered the generic ladder (XHigh, no Max) and the XHigh it sent
 * was refused, since Kimi has no "xhigh". 71f3d9ab2 re-sends a refused tier
 * one lower; this is the id half, so the right tiers are known up front.
 */
class RelayEmbeddedModelIdTest {

    private fun entry(id: String, efforts: List<String>? = null, context: Int? = null) =
        ModelsDevApi.ModelDevEntry(
            id = id, name = null, family = null, contextWindow = context, maxOutputTokens = null,
            reasoning = null, interleavedField = null, inputModalities = null, outputModalities = null,
            reasoningEffortValues = efforts, releaseDate = null, outputCost = null,
        )

    private fun registryOf(vararg models: ModelsDevApi.ModelDevEntry) = mapOf(
        "moonshotai" to ModelsDevApi.ProviderEntry(
            id = "moonshotai", name = "Moonshot", api = null, models = models.associateBy { it.id },
        ),
    )

    private val kimi = listOf("low", "high", "max")
    private val registry = registryOf(
        entry("kimi-k3", efforts = kimi, context = 262_144),
        entry("kimi-k3-turbo", efforts = listOf("low", "high")),
        entry("gpt-9", efforts = listOf("low", "medium")),
    )
    private val index = ModelsDevApi.buildStage2Index(registry)

    // -- the id half ------------------------------------------------------

    @Test fun `a relay prefix in front of the model id resolves to the model`() {
        for (id in listOf(
            "plugin-kimi-k3.1", "my_plugin-kimi-k3", "cpa/plugin-Kimi-K3.1",
            "plugin:kimi-k3.1", "plugin@kimi-k3", "relay kimi-k3.1",
        )) {
            assertEquals(id, kimi, ModelsDevApi.resolveDevEntry(registry, "Custom", id)?.reasoningEffortValues)
        }
    }

    @Test fun `the longest run from the earliest start wins`() {
        assertEquals("kimi-k3-turbo", ModelsDevApi.embeddedMatch("plugin-kimi-k3-turbo", index)?.id)
        assertEquals("kimi-k3", ModelsDevApi.embeddedMatch("plugin-kimi-k3-preview", index)?.id)
        assertEquals("kimi-k3", ModelsDevApi.embeddedMatch("a-b-kimi-k3-gpt-9", index)?.id)
    }

    @Test fun `a lone family word or glued text does not match`() {
        assertNull(ModelsDevApi.embeddedMatch("plugin-kimi", index))
        assertNull(ModelsDevApi.embeddedMatch("plugin-kimi-latest", index))
        assertNull(ModelsDevApi.embeddedMatch("pluginkimi-k3", index))
        assertNull(ModelsDevApi.embeddedMatch("plugin-kimi-k31", index))
        // An id that STARTS with a catalog id is the prefix stage's, not this one's.
        assertNull(ModelsDevApi.embeddedMatch("kimi-k3", index))
    }

    @Test fun `a provider with its own catalog never gets an embedded guess`() {
        assertNull(ModelsDevApi.resolveDevEntry(registry, "OpenAI", "plugin-kimi-k3.1"))
    }

    @Test fun `ids that resolved before still resolve the same way`() {
        assertEquals("kimi-k3", ModelsDevApi.resolveDevEntry(registry, "Custom", "kimi-k3")?.id)
        assertEquals("kimi-k3", ModelsDevApi.resolveDevEntry(registry, "Custom", "kimi-k3-cpa")?.id)
        assertEquals("kimi-k3-turbo", ModelsDevApi.resolveDevEntry(registry, "Custom", "relay/Kimi_K3-Turbo")?.id)
    }

    // -- the last guard, when nothing is declared at all ---------------------

    @Test fun `an unrecognised Kimi id never sends xhigh`() {
        assertEquals("high", ThinkingRuleResolver.familyEffortFloor("xhigh", "some-relay-kimi-next", null))
        assertEquals("high", ThinkingRuleResolver.familyEffortFloor("xhigh", "kimi-whatever", emptyList()))
        assertEquals("max", ThinkingRuleResolver.familyEffortFloor("max", "kimi-whatever", null))
        assertEquals("high", ThinkingRuleResolver.familyEffortFloor("high", "kimi-whatever", null))
    }

    @Test fun `the floor leaves declared tiers and other families alone`() {
        assertEquals("xhigh", ThinkingRuleResolver.familyEffortFloor("xhigh", "kimi-k9", listOf("low", "xhigh")))
        assertEquals("xhigh", ThinkingRuleResolver.familyEffortFloor("xhigh", "gpt-9", null))
    }

    @Test fun `every path that sends an effort string applies the floor`() {
        val resolver = ProductionSources.read("provider/thinking/ThinkingRuleResolver.kt")
        assertEquals(
            "generic reasoning_effort + thinking with reasoning_effort",
            2, resolver.split("familyEffortFloor(clampEffort(").size - 1,
        )
        val provider = ProductionSources.read("provider/openai/OpenAIProvider.kt")
        assertTrue(
            "the Responses path's reasoning.effort",
            provider.contains("ThinkingRuleResolver.familyEffortFloor("),
        )
    }
}
