package com.openminis.app.ui.chat.voice

import androidx.compose.ui.unit.dp
import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** [UI-261114-07] The voice input mic button's halo is tight and light. */
class MicShadowTest {
    @Test fun `the halo reaches 6dp past the circle at 8 percent, down from 10dp at 10 percent`() {
        assertEquals(6.dp, MIC_SHADOW_SPREAD)
        assertEquals(0.08f, MIC_SHADOW_ALPHA, 0.0001f)
    }

    @Test fun `the mic button uses the shared values`() {
        val source = ProductionSources.read("ui/chat/voice/InlineVoiceInputPanel.kt")
        assertTrue(source.contains(".micShadowNoOffset(MIC_SHADOW_SPREAD)"))
        assertTrue(source.contains("maxAlpha: Float = MIC_SHADOW_ALPHA,"))
    }
}
