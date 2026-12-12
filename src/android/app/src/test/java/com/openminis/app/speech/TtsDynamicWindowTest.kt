package com.openminis.app.speech

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261104-09] Cloud read-aloud batches and pipelines like iOS
 * VoiceOutputPlayer / feedDynamicTTS: these pin the numbers and the cuts.
 */
class TtsDynamicWindowTest {

    @Test
    fun `constants match iOS`() {
        assertEquals(2, TtsDynamicWindow.MAX_PREFETCH)
        assertEquals(8, TtsDynamicWindow.MIN_BATCH_CHARS)
        assertEquals(220, TtsDynamicWindow.MAX_BATCH_CHARS)
        assertEquals(2, TtsDynamicWindow.RETRIES_SAME_TEXT)
        assertEquals(400L, TtsDynamicWindow.RETRY_BACKOFF_MS)
        assertEquals(60, TtsDynamicWindow.SPLIT_CHUNK_CHARS)
        assertEquals(0.8, TtsDynamicWindow.WINDOW_SAFETY, 0.0)
    }

    @Test
    fun `recommended size - base from latency, headroom from buffered audio, clamped`() {
        val e = TtsDynamicWindow.Estimator()
        // Start values 0.18 / 0.05 / 0.6: base = 0.6 / 0.13 * 0.8 = 3.7 -> floor 8.
        assertEquals(8, e.recommendedMinChars(0.0))
        // 10 s buffered: + 10 / 0.18 * 0.8 = 44.4 -> 48.
        assertEquals(48, e.recommendedMinChars(10.0))
        // A minute buffered hits the ceiling.
        assertEquals(220, e.recommendedMinChars(60.0))
    }

    @Test
    fun `one cycle moves the estimates by the 0_3 smoothing, as iOS`() {
        val e = TtsDynamicWindow.Estimator()
        // 20 chars, 2.0 s to synthesize, 3.6 s of audio.
        e.record(chars = 20, synthSec = 2.0, audioSec = 3.6)
        assertEquals(0.18, e.secPerChar, 1e-9)
        assertEquals(0.065, e.synthSecPerChar, 1e-9) // 0.05 + (0.10 - 0.05) * 0.3
        assertEquals(0.63, e.synthLatency, 1e-9) // 0.6 + ((2.0 - 1.3) - 0.6) * 0.3
        // 0.63 / 0.115 * 0.8 = 4.4 -> floor 8; with 5 s buffered + 22.2 -> 27.
        assertEquals(8, e.recommendedMinChars(0.0))
        assertEquals(27, e.recommendedMinChars(5.0))
        // Too-short samples are ignored.
        e.record(chars = 20, synthSec = 0.001, audioSec = 3.0)
        e.record(chars = 0, synthSec = 1.0, audioSec = 3.0)
        e.record(chars = 20, synthSec = 1.0, audioSec = 0.01)
        assertEquals(0.065, e.synthSecPerChar, 1e-9)
    }

    @Test
    fun `cut - everything when it fits, else paragraph, then sentence, then hard`() {
        assertEquals(10, TtsDynamicWindow.coherentCutIndex("x".repeat(10), 1))
        val para = "a".repeat(100) + "\n" + "b".repeat(50) + "。" + "c".repeat(200)
        assertEquals(101, TtsDynamicWindow.coherentCutIndex(para, 1))
        val sentence = "a".repeat(100) + "。" + "b".repeat(50) + "。" + "c".repeat(200)
        assertEquals(152, TtsDynamicWindow.coherentCutIndex(sentence, 1))
        assertEquals(220, TtsDynamicWindow.coherentCutIndex("z".repeat(300), 1))
        // A boundary below minChars does not count.
        assertEquals(220, TtsDynamicWindow.coherentCutIndex("a。" + "z".repeat(300), 50))
    }

    @Test
    fun `take - idle sends at once, busy waits for the minimum, force sends all in 220s`() {
        assertEquals("你好。" to "", TtsDynamicWindow.take("你好。", minChars = 40, idle = true, force = false))
        assertNull(TtsDynamicWindow.take("你好。", minChars = 40, idle = false, force = false))
        val long = "句子".repeat(30) + "。" // 61 chars
        assertEquals(long to "", TtsDynamicWindow.take(long, minChars = 40, idle = false, force = false))
        val huge = "x".repeat(500)
        val first = TtsDynamicWindow.take(huge, minChars = 40, idle = false, force = true)!!
        assertEquals(220, first.first.length)
        assertEquals(280, first.second.length)
        assertNull(TtsDynamicWindow.take("   ", minChars = 1, idle = true, force = true))
    }

    @Test
    fun `split retry - pieces of at least 60 on a pause`() {
        val text = ("这是一个比较长的分句，".repeat(8)) + "结尾"
        val pieces = TtsDynamicWindow.splitForRetry(text)
        assertTrue(pieces.size > 1)
        assertEquals(text, pieces.joinToString(""))
        pieces.dropLast(1).forEach { assertTrue(it.length >= 60 && it.last() == '，') }
        assertEquals(listOf("short"), TtsDynamicWindow.splitForRetry("short"))
    }

    @Test
    fun `sentences join with a space, paragraphs keep their newline`() {
        val pool = StringBuilder()
        TtsDynamicWindow.appendSentence(pool, "One.", endsParagraph = false)
        TtsDynamicWindow.appendSentence(pool, "Two.", endsParagraph = true)
        TtsDynamicWindow.appendSentence(pool, "Three.", endsParagraph = false)
        TtsDynamicWindow.appendSentence(pool, "  ", endsParagraph = true)
        assertEquals("One. Two.\nThree.", pool.toString())
    }

    @Test
    fun `player - in-order pipeline, window only on the streaming provider path, retry then system`() {
        val src = ProductionSources.read("speech/ReadAloudPlayer.kt")
        // The front unit gates playback: nothing behind it may jump ahead.
        assertTrue(src.contains("if (front == null || (front.provider != null && front.audio == null && !front.failed)) {"))
        assertTrue(src.contains("var slots = TtsDynamicWindow.MAX_PREFETCH - units.count { it.synthesizing }"))
        // Streaming text goes through the window only for a provider voice.
        val append = src.substringAfter("fun appendText(chunk: String) {").substringBefore("\n    }\n")
        assertTrue(append.indexOf("if (resolveProvider() == null) {") < append.indexOf("feedWindow(force = false)"))
        // Read from Start stays one unit per sentence.
        assertTrue(src.substringAfter("fun speak(text: String) {").substringBefore("\n    }\n").contains("flushSentences()"))
        // Stop and mic capture cancel synthesis in flight.
        assertTrue(src.substringAfter("fun stop() {").substringBefore("\n    }\n").contains("clearUnits()"))
        assertTrue(src.substringAfter("fun suspendForCapture() {").substringBefore("\n    }\n").contains("clearUnits()"))
        assertTrue(src.substringAfter("private fun clearUnits() {").substringBefore("\n    }\n").contains("u.job?.cancel()"))
        // A failed unit falls back to the system engine.
        val play = src.substringAfter("private suspend fun playUnit(unit: SpeechUnit) {").substringBefore("\n    }\n")
        assertTrue(play.contains("speakViaSystem(unit.text)"))
    }
}
