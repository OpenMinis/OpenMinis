package com.openminis.app.ui.chat.voice

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [UI-261114-06] In the light theme the read-aloud speaker has a faint dark
 * edge line: the glass rim is white and vanished on a white page.
 */
class SpeakerLightEdgeTest {
    private val source = ProductionSources.read("ui/chat/voice/SpeechPlayerCapsule.kt")

    @Test fun `the edge is faint`() {
        assertTrue(SPEAKER_LIGHT_EDGE_ALPHA > 0.05f)
        assertTrue(SPEAKER_LIGHT_EDGE_ALPHA <= 0.15f)
    }

    @Test fun `every glass surface of the speaker carries the edge, right after its glass`() {
        val glass = Regex("\\.chatGlass\\(backdrop, [^\\n]+\\)\\n\\s+\\.speakerLightEdge\\(backdrop, ").findAll(source).count()
        assertEquals(3, glass)
        assertEquals("no glass surface without it", 3, Regex("\\.chatGlass\\(").findAll(source).count())
    }

    @Test fun `light theme with glass only - dark keeps the rim, glass off keeps chatGlass's own border`() {
        val body = source.substringAfter("private fun Modifier.speakerLightEdge(").substringBefore("\n}\n")
        assertTrue(body.contains("if (!glassy || com.openminis.app.ui.theme.ChatColors.isDark) return this"))
        assertTrue(body.contains("border(0.5.dp, Color.Black.copy(alpha = SPEAKER_LIGHT_EDGE_ALPHA), shape)"))
    }
}
