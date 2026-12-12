package com.openminis.app.provider

import com.openminis.app.data.model.LLMModel
import com.openminis.app.data.model.ThinkingLevel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261114-12] Gemini 4 Carbon and Argon think at low / medium / high and
 * nothing above (Google's thinking guide; models.dev google-vertex entry). An
 * id the on-device catalog has no tiers for used to get the generic XHIGH
 * ceiling, so the picker offered an "xhigh" these models do not have (user
 * report, 2026-11-14: "carbon has no max and xhigh").
 */
class Gemini4CarbonThinkingTest {

    private fun model(id: String, tiers: List<String>? = null, reasoning: Boolean? = true) =
        LLMModel(id = id, displayName = id, provider = "test", supportsReasoning = reasoning, reasoningEffortValues = tiers)

    @Test fun `carbon and argon top out at high, whatever the relay prefix`() {
        for (id in listOf(
            "gemini-4-carbon", "google/gemini-4-carbon", "models/gemini-4-carbon", "gemini-4-carbon@eu",
            "Gemini-4-Carbon", "gemini-4-argon", "gemini/gemini-4-argon", "gemini-4-argon-contributor",
        )) {
            assertEquals(id, ThinkingLevel.HIGH, ThinkingLevelCatalog.declaredMaxLevel(id))
        }
    }

    @Test fun `with no declared tiers the ceiling is high, not the generic xhigh`() {
        val carbon = model("gemini-4-carbon")
        assertTrue(carbon.selectableThinkingLevels.isEmpty())
        assertEquals(ThinkingLevel.HIGH, carbon.catalogMaxThinkingLevel)
        assertEquals(ThinkingLevel.HIGH, model("google/gemini-4-argon").catalogMaxThinkingLevel)
    }

    @Test fun `declared tiers still decide when they are there`() {
        assertEquals(ThinkingLevel.HIGH, model("gemini-4-carbon", listOf("low", "medium", "high")).catalogMaxThinkingLevel)
        assertEquals(ThinkingLevel.HIGH, model("gemini-4-carbon", listOf("medium", "high")).catalogMaxThinkingLevel)
        // A relay that speaks its own ladder keeps it: the rule never cuts a declared tier.
        assertEquals(
            ThinkingLevel.MAX,
            model("gemini-4-argon", listOf("none", "low", "medium", "high", "max")).catalogMaxThinkingLevel,
        )
    }

    @Test fun `a member that cannot reason stays off`() {
        assertEquals(ThinkingLevel.OFF, model("gemini-4-carbon-tts", reasoning = false).catalogMaxThinkingLevel)
    }

    @Test fun `other Gemini ids are left as they were`() {
        // Hydrogen declares xhigh upstream; older generations are not touched here.
        for (id in listOf("gemini-4-hydrogen", "gemini-3-pro-preview", "gemini-2.5-pro", "gemini-flash-latest")) {
            assertNull(id, ThinkingLevelCatalog.declaredMaxLevel(id))
        }
        assertEquals(ThinkingLevel.XHIGH, model("gemini-4-hydrogen").catalogMaxThinkingLevel)
    }
}
