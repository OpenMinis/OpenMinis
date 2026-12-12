package com.openminis.app.ui.chat.voice

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import kotlin.math.abs
import kotlin.math.sin

/** [UI-261119-02] The recording bars' targets and spring. */
class VoiceBarsMotionTest {

    private val frameNs = 16_666_667L

    @Test
    fun `each bar is the mean of its own slice, newest on the right`() {
        val levels = List(40) { 0f }.toMutableList()
        // Newest three frames loud, the three before them half.
        for (i in 37..39) levels[i] = 0.9f
        for (i in 34..36) levels[i] = 0.3f
        val out = FloatArray(7)
        VoiceBarsRules.targets(levels, out)
        assertEquals(0.9f, out[6], 1e-4f)
        assertEquals(0.3f, out[5], 1e-4f)
        assertEquals(0f, out[4], 1e-4f)
    }

    @Test
    fun `a short or odd level list never throws and missing frames are silence`() {
        val out = FloatArray(7)
        VoiceBarsRules.targets(emptyList(), out)
        assertTrue(out.all { it == 0f })
        VoiceBarsRules.targets(listOf(0.6f, Float.NaN, 3f), out)
        // (0.6 + 0 + 1) / 3: NaN counts as silence, 3 is clamped to 1.
        assertEquals(1.6f / 3f, out[6], 1e-4f)
        assertEquals(0f, out[5], 1e-4f)
    }

    @Test
    fun `the first frame starts on the targets`() {
        val motion = VoiceBarsMotion()
        motion.onFrame(1_000L, List(40) { 0.5f })
        assertTrue(motion.heights.all { abs(it - 0.5f) < 1e-4f })
    }

    @Test
    fun `a step is mostly reached in 0_2 s and settles without a visible overshoot`() {
        val motion = VoiceBarsMotion()
        motion.setTargets(FloatArray(7) { 1f })
        var peak = 0f
        var at200 = 0f
        for (frame in 1..60) {
            motion.advance(1f / 60f)
            peak = maxOf(peak, motion.heights[0])
            if (frame == 12) at200 = motion.heights[0]
        }
        assertTrue("at 0.2 s: $at200", at200 > 0.85f)
        assertTrue("peak: $peak", peak < 1.03f)
        assertEquals(1f, motion.heights[0], 0.005f)
    }

    @Test
    fun `targets change at most 30 times a second`() {
        val motion = VoiceBarsMotion()
        motion.onFrame(0L, List(40) { 0f })
        // 5 ms later the level jumps: too soon for new targets, the bars stay.
        motion.onFrame(5_000_000L, List(40) { 1f })
        assertTrue(motion.heights.all { it == 0f })
        motion.onFrame(40_000_000L, List(40) { 1f })
        motion.onFrame(56_000_000L, List(40) { 1f })
        assertTrue(motion.heights.all { it > 0f })
    }

    @Test
    fun `a long frame gap and a zero gap are both harmless`() {
        val motion = VoiceBarsMotion()
        motion.setTargets(FloatArray(7) { 1f })
        motion.advance(0f)
        motion.advance(-1f)
        motion.advance(Float.NaN)
        assertTrue(motion.heights.all { it == 0f })
        motion.advance(30f)
        assertTrue(motion.heights.all { it.isFinite() && it in 0f..1.1f })
    }

    /** Distance each bar travels per second: the old per-frame targets against the new ones. */
    @Test
    fun `the bars move less than with a new target on every level frame`() {
        val framesPerSecond = 48_000f / 512f
        // Syllables at about 5 a second with frame-to-frame noise, 10 seconds.
        var seed = 12345L
        fun noise(): Float {
            seed = (seed * 6364136223846793005L + 1442695040888963407L)
            return ((seed ushr 40).toInt() % 1000) / 1000f - 0.5f
        }
        val series = List((10 * framesPerSecond).toInt()) { i ->
            val t = i / framesPerSecond
            (0.5f + 0.35f * sin(2f * Math.PI.toFloat() * 4.7f * t) + 0.15f * noise()).coerceIn(0.04f, 1f)
        }
        fun window(seconds: Float): List<Float> {
            val end = (seconds * framesPerSecond).toInt().coerceIn(1, series.size)
            return series.subList(maxOf(0, end - 40), end)
        }

        val smooth = VoiceBarsMotion()
        var smoothTravel = 0f
        // The previous behaviour: last seven entries as targets on every
        // frame, spring of stiffness 900 and damping ratio 0.6.
        val oldH = FloatArray(7); val oldV = FloatArray(7)
        var oldTravel = 0f
        for (frame in 0 until 600) {
            val levels = window(frame / 60f)
            val before = smooth.heights.copyOf()
            smooth.onFrame(frame * frameNs, levels)
            if (frame > 0) for (b in 0 until 7) smoothTravel += abs(smooth.heights[b] - before[b])
            for (b in 0 until 7) {
                val target = levels.getOrElse(levels.size - 7 + b) { 0f }
                val was = oldH[b]
                repeat(4) {
                    val dt = 1f / 240f
                    oldV[b] += (900f * (target - oldH[b]) - 2f * 0.6f * 30f * oldV[b]) * dt
                    oldH[b] += oldV[b] * dt
                }
                oldTravel += abs(oldH[b] - was)
            }
        }
        assertTrue("old=$oldTravel new=$smoothTravel", smoothTravel < oldTravel * 0.75f)
        assertTrue("the bars still move: $smoothTravel", smoothTravel > oldTravel * 0.25f)
    }

    @Test
    fun `the panel no longer recomposes on every level and the ring is not on the 30 fps tick`() {
        val panel = ProductionSources.read("ui/chat/voice/InlineVoiceInputPanel.kt")
        assertFalse(panel.contains("audioLevels.collectAsState()"))
        assertFalse(panel.contains("rememberDecorativeTick"))
        assertTrue(panel.contains("motion.onFrame(now, SpeechRecognitionManager.audioLevels.value)"))
    }
}
