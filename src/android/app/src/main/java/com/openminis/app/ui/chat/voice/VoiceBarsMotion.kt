package com.openminis.app.ui.chat.voice

import kotlin.math.PI
import kotlin.math.ceil
import kotlin.math.sqrt

/**
 * [UI-261119-02] How the seven bars inside the mic button move while recording.
 *
 * The level source pushes one loudness value per microphone frame (512 samples
 * at 48 kHz, about 94 a second) into a rolling list. The bars used to take the
 * last seven entries as they came: every bar got a new target every 10 ms, a
 * value crossed all seven bars in 75 ms, and since neighbouring frames are
 * nearly equal the seven bars rose and fell together as one twitching block.
 *
 * iOS hands its bars a new set of heights at most 30 times a second, each bar
 * from its own slice of the audio, and lets a spring carry them there. This is
 * the same idea on the data Android has:
 *
 *  - new targets at most every [RETARGET_INTERVAL_NS] (30 a second);
 *  - each bar is the mean of its own [FRAMES_PER_BAR] frames, so a sound takes
 *    about 0.2 s to travel across the bars and one noisy frame moves nothing;
 *  - a spring a little softer and better damped than iOS's (which is 0.18 s /
 *    0.6) eases each bar to its target, advanced once per display frame.
 *
 * Plain Kotlin with no Compose types, so the motion can be unit tested.
 */
internal object VoiceBarsRules {
    const val BAR_COUNT = 7

    /** Level frames averaged into one bar (3 frames is about 32 ms). */
    const val FRAMES_PER_BAR = 3

    /** Targets are refreshed at most this often: 30 a second. */
    const val RETARGET_INTERVAL_NS = 33_333_333L

    /** Spring period in seconds, in SwiftUI's `response` sense. */
    const val RESPONSE_SECONDS = 0.26f

    /** 1 is critically damped; 0.85 settles with a barely visible overshoot. */
    const val DAMPING_RATIO = 0.85f

    /** A frame gap longer than this (app paused, a dropped second) is not integrated. */
    const val MAX_STEP_SECONDS = 0.1f

    /** Largest integration step; longer frames are split so the spring stays stable. */
    const val SUB_STEP_SECONDS = 0.004f

    val STIFFNESS: Float = (2.0 * PI / RESPONSE_SECONDS).let { (it * it).toFloat() }
    val DAMPING: Float = 2f * DAMPING_RATIO * sqrt(STIFFNESS)

    /**
     * Bar targets from the rolling level list (oldest first). The last bar is
     * the mean of the newest [framesPerBar] entries, the one before it of the
     * [framesPerBar] before those, and so on. Entries missing at the old end
     * count as silence.
     */
    fun targets(levels: List<Float>, out: FloatArray, framesPerBar: Int = FRAMES_PER_BAR) {
        val per = framesPerBar.coerceAtLeast(1)
        val bars = out.size
        for (bar in 0 until bars) {
            val end = levels.size - (bars - 1 - bar) * per
            var sum = 0f
            for (i in end - per until end) {
                if (i in levels.indices) {
                    val v = levels[i]
                    if (!v.isNaN()) sum += v.coerceIn(0f, 1f)
                }
            }
            out[bar] = sum / per
        }
    }
}

/** The bars' current heights in [0, 1] and the spring state behind them. */
internal class VoiceBarsMotion(barCount: Int = VoiceBarsRules.BAR_COUNT) {
    /** Read by the draw pass. May overshoot [0, 1] by a hair; the caller clamps. */
    val heights = FloatArray(barCount)
    private val velocity = FloatArray(barCount)
    private val targets = FloatArray(barCount)

    private var started = false
    private var lastFrameNanos = 0L
    private var lastRetargetNanos = 0L

    /**
     * One display frame at [frameNanos], with the level list as it stands now.
     * The first frame places the bars on their targets, so opening the
     * recorder does not animate up from nothing.
     */
    fun onFrame(frameNanos: Long, levels: List<Float>) {
        if (!started) {
            started = true
            lastFrameNanos = frameNanos
            lastRetargetNanos = frameNanos
            VoiceBarsRules.targets(levels, targets)
            targets.copyInto(heights)
            return
        }
        if (frameNanos - lastRetargetNanos >= VoiceBarsRules.RETARGET_INTERVAL_NS) {
            lastRetargetNanos = frameNanos
            VoiceBarsRules.targets(levels, targets)
        }
        val seconds = (frameNanos - lastFrameNanos) / 1_000_000_000f
        lastFrameNanos = frameNanos
        advance(seconds)
    }

    internal fun setTargets(values: FloatArray) {
        values.copyInto(targets, endIndex = minOf(values.size, targets.size))
    }

    /** Move every bar toward its target for [seconds] of spring time. */
    internal fun advance(seconds: Float) {
        if (seconds.isNaN() || seconds <= 0f) return
        val total = seconds.coerceAtMost(VoiceBarsRules.MAX_STEP_SECONDS)
        val steps = ceil(total / VoiceBarsRules.SUB_STEP_SECONDS).toInt().coerceAtLeast(1)
        val dt = total / steps
        for (bar in heights.indices) {
            var h = heights[bar]
            var v = velocity[bar]
            val target = targets[bar]
            repeat(steps) {
                v += (VoiceBarsRules.STIFFNESS * (target - h) - VoiceBarsRules.DAMPING * v) * dt
                h += v * dt
            }
            heights[bar] = h
            velocity[bar] = v
        }
    }
}
