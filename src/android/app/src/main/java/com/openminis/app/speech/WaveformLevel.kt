package com.openminis.app.speech

import kotlin.math.log10

/**
 * [UI-261106-04] Loudness of one microphone frame as a waveform bar height
 * in [0, 1], from the frame's RAW RMS (PCM scaled to [-1, 1], before any AGC).
 *
 * The bars used to be driven from the AGC-boosted samples through iOS's
 * `sqrt(min(1, rms * 14))` curve. The AGC lifts every frame above its noise
 * gate toward an RMS of 0.12, and that curve is already full at 0.071, so a
 * soft voice and a shout both pinned the bars at the top. The AGC is there to
 * help the VAD hear quiet speech; it says nothing about how loud the user is.
 *
 * Here the bar follows the level in dBFS on a linear scale:
 * [SILENCE_DBFS] (a quiet room on the VOICE_RECOGNITION source) and below is
 * empty, [FULL_DBFS] (speaking loudly close to the phone) and above is full.
 * Quiet speech (about -45 dBFS) reaches roughly a third, normal speech at
 * arm's length (about -30 dBFS) roughly three quarters.
 */
internal object WaveformLevel {

    const val SILENCE_DBFS = -60f
    const val FULL_DBFS = -20f

    fun fromRms(rms: Float): Float {
        if (rms.isNaN() || rms <= 0f) return 0f
        val db = 20f * log10(rms)
        return ((db - SILENCE_DBFS) / (FULL_DBFS - SILENCE_DBFS)).coerceIn(0f, 1f)
    }
}
