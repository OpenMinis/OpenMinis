package com.openminis.app.speech

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.pow
import kotlin.math.sqrt

/**
 * [UI-261106-04] The voice waveform follows how loud the user actually is:
 * a soft voice no longer fills the bars.
 */
class WaveformLevelTest {

    private fun rmsAt(dbfs: Float) = 10f.pow(dbfs / 20f)

    @Test
    fun `silence is empty and loud speech is full`() {
        assertEquals(0f, WaveformLevel.fromRms(0f), 0f)
        assertEquals(0f, WaveformLevel.fromRms(Float.NaN), 0f)
        assertEquals(0f, WaveformLevel.fromRms(rmsAt(-70f)), 0f)
        assertEquals(0f, WaveformLevel.fromRms(rmsAt(-60f)), 1e-4f)
        assertEquals(1f, WaveformLevel.fromRms(rmsAt(-20f)), 1e-4f)
        assertEquals(1f, WaveformLevel.fromRms(1f), 0f)
    }

    @Test
    fun `quiet speech fills about a third, normal speech about three quarters`() {
        assertEquals(0.375f, WaveformLevel.fromRms(rmsAt(-45f)), 1e-3f)
        assertEquals(0.75f, WaveformLevel.fromRms(rmsAt(-30f)), 1e-3f)
    }

    @Test
    fun `louder is always higher until full`() {
        var last = -1f
        for (db in -60..-20) {
            val v = WaveformLevel.fromRms(rmsAt(db.toFloat()))
            assertTrue("$db dBFS -> $v not above $last", v > last)
            last = v
        }
    }

    @Test
    fun `a soft voice is no longer pinned to the top`() {
        // The old path: AGC lifts a soft -40 dBFS voice by up to 6x, then
        // sqrt(min(1, rms * 14)) * 0.95 reads it near the 0.95 ceiling (and
        // anything above -36 dBFS reaches the AGC target, 0.12, and sits on it).
        val raw = rmsAt(-40f)
        val boosted = raw * 6f
        val oldLevel = sqrt(minOf(1f, boosted * 14f)) * 0.95f
        assertTrue("old curve read $oldLevel", oldLevel > 0.8f)
        assertEquals(0.5f, WaveformLevel.fromRms(raw), 1e-3f)
    }
}
