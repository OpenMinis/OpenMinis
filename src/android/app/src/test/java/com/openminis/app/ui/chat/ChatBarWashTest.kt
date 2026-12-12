package com.openminis.app.ui.chat

import androidx.compose.ui.graphics.Color
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [UI-261103-07] Through the top bar's glass, text came out blurred but still
 * full black. It is washed toward the bar's colour first, as through iOS's.
 */
class ChatBarWashTest {
    /** A grey (no saturation change) through the matrix. */
    private fun through(m: FloatArray, v: Float): Float = m[0] * v + m[1] * v + m[2] * v + m[4]

    @Test
    fun `black text under a white bar comes out light grey`() {
        val m = glassWashMatrix(saturation = 1f, keep = 0.55f, toward = Color.White)
        assertEquals(0.45f * 255f, through(m, 0f), 0.01f)
        assertEquals(255f, through(m, 255f), 0.01f)
    }

    @Test
    fun `white text under a black bar comes out dimmer`() {
        val m = glassWashMatrix(saturation = 1f, keep = 0.55f, toward = Color.Black)
        assertEquals(0.55f * 255f, through(m, 255f), 0.01f)
        assertEquals(0f, through(m, 0f), 0.01f)
    }

    @Test
    fun `alpha is left alone`() {
        val m = glassWashMatrix(saturation = 1.4f, keep = 0.55f, toward = Color.White)
        assertEquals(1f, m[18], 0f)
        assertEquals(0f, m[19], 0f)
    }

    @Test
    fun `subtle is the frostiest and strong the clearest, every glass level washes`() {
        val keeps = listOf(GlassLevel.SUBTLE, GlassLevel.STANDARD, GlassLevel.STRONG).map { glassParams(it, false).barBackdropKeep }
        assertTrue(keeps.all { it < 1f })
        assertEquals(keeps.sorted(), keeps)
    }
}
