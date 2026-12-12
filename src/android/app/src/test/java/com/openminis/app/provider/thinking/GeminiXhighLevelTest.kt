package com.openminis.app.provider.thinking

import com.openminis.app.data.model.ThinkingLevel
import com.openminis.app.provider.thinking.ThinkingRuleResolver.GeminiThinkingFormat
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261123-GEMINI] Gemini's native thinkingLevel sends "xhigh" to the models
 * that have it (gemini-4-neon, gemini-4-hydrogen: models.dev declares
 * low/medium/high/xhigh for both); every other model still tops out at "high".
 * Same table as iOS GeminiXhighLevelTests.
 */
class GeminiXhighLevelTest {

    private val top = listOf(ThinkingLevel.HIGH, ThinkingLevel.XHIGH, ThinkingLevel.MAX, ThinkingLevel.ULTRA)
    private fun row(id: String) = top.joinToString(",") { ThinkingRuleResolver.geminiWireLevel(id, it) }
    /** The config as `k=v` pairs in key order (JSONObject's own order is not stable). */
    private fun cfg(id: String, level: ThinkingLevel, format: GeminiThinkingFormat? = null): String? {
        val c = ThinkingRuleResolver.geminiThinkingConfig(id, level, format) ?: return null
        return c.keys().asSequence().sorted().joinToString(",") { "$it=${c.get(it)}" }
    }

    private val xhighRow = "high,xhigh,xhigh,xhigh"
    private val highRow = "high,high,high,high"

    @Test
    fun `neon and hydrogen send xhigh for Extra High, Max and Ultra land on the same value`() {
        for (id in listOf(
            "gemini-4-neon", "gemini-4-hydrogen", "models/gemini-4-neon", "google/gemini-4-neon",
            "Gemini-4-NEON", "gemini-4-neon-preview-11-2026", "models/gemini-4-hydrogen",
        )) {
            assertEquals(id, xhighRow, row(id))
            assertFalse("never max on the wire: $id", row(id).contains("max"))
        }
        assertEquals("low", ThinkingRuleResolver.geminiWireLevel("gemini-4-neon", ThinkingLevel.LOW))
        assertEquals("medium", ThinkingRuleResolver.geminiWireLevel("gemini-4-neon", ThinkingLevel.MEDIUM))
        assertEquals("thinkingLevel=low", cfg("gemini-4-neon", ThinkingLevel.OFF))
        assertEquals("includeThoughts=true,thinkingLevel=xhigh", cfg("gemini-4-neon", ThinkingLevel.XHIGH))
        assertNull(cfg("gemini-4-neon-tts", ThinkingLevel.XHIGH))
    }

    @Test
    fun `every other model still tops out at high`() {
        for (id in listOf(
            "gemini-4-carbon", "models/gemini-4-argon", "gemini-4-flash", "gemini-3.5-flash", "gemini-3-pro-preview",
        )) {
            assertEquals(id, highRow, row(id))
        }
        assertEquals("includeThoughts=true,thinkingBudget=16384", cfg("gemini-2.5-flash", ThinkingLevel.XHIGH))
        assertEquals("includeThoughts=true,thinkingBudget=32768", cfg("gemini-2.5-pro", ThinkingLevel.XHIGH))
    }

    @Test
    fun `LEVEL_NO_XHIGH caps at high and keeps the level shape`() {
        assertEquals(
            "includeThoughts=true,thinkingLevel=high",
            cfg("gemini-4-neon", ThinkingLevel.XHIGH, GeminiThinkingFormat.LEVEL_NO_XHIGH),
        )
        assertEquals(
            "includeThoughts=true,thinkingLevel=high",
            cfg("gemini-4-neon", ThinkingLevel.MAX, GeminiThinkingFormat.LEVEL_NO_XHIGH),
        )
        assertEquals("thinkingLevel=low", cfg("gemini-4-neon", ThinkingLevel.OFF, GeminiThinkingFormat.LEVEL_NO_XHIGH))
        assertTrue(cfg("gemini-4-neon", ThinkingLevel.XHIGH, GeminiThinkingFormat.LEVEL_NO_MINIMAL)!!.contains("thinkingLevel=xhigh"))
    }
}
