package com.openminis.app.speech

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-tts-paragraph-pipeline] The read-aloud pipeline: units are
 * prepared one at a time, one ahead of playback, and played strictly in
 * order. What these pin is why read-aloud no longer pauses between
 * paragraphs — and that nothing is lost, repeated or left hanging while it
 * does so.
 *
 * Runs on the test scheduler's virtual clock; times below are milliseconds
 * of it, with prepare = 100 and play = 1000 unless a test says otherwise.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class ReadAloudPipelineTest {

    private class Piece(override val text: String, val cloud: Boolean = false) : ReadAloudPipeline.Entry

    /** A pipeline wired to record what happened, and when on the virtual clock. */
    private class Rig(
        val scope: TestScope,
        val prepareMs: (String) -> Long = { 100L },
        val playMs: (String) -> Long = { 1_000L },
        /** Every play takes the next acceptable unit prepared behind it and hands it back unspoken. */
        val handBack: Boolean = false,
        /** Units that stand for cloud audio. */
        val cloud: (String) -> Boolean = { false },
    ) {
        val log = mutableListOf<Pair<String, Long>>()
        val ends = mutableListOf<Boolean>()
        var idle = 0
        val errors = mutableListOf<String>()

        /** A unit's prepare / play waits on its gate, if it has one. */
        val prepareGate = HashMap<String, CompletableDeferred<Unit>>()
        val playGate = HashMap<String, CompletableDeferred<Unit>>()

        val pipeline = ReadAloudPipeline<Piece>(
            // A child of the test scope, so the virtual clock drives it.
            parent = scope,
            prepare = { text ->
                mark("prepare $text +")
                delay(prepareMs(text))
                prepareGate[text]?.await()
                mark("prepare $text -")
                Piece(text, cloud(text))
            },
            play = { unit, run ->
                mark("play ${unit.text} +")
                delay(playMs(unit.text))
                playGate[unit.text]?.await()
                mark("play ${unit.text} -")
                if (handBack) {
                    // ReadAloudPlayer leaves cloud audio in line: it must not
                    // be played under an on-device utterance.
                    run.takeNext { !it.cloud }?.let { next ->
                        mark("took ${next.text}")
                        run.requeue(next)
                    }
                }
            },
            onUnitEnd = { moreQueued -> ends += moreQueued },
            onIdle = { idle++ },
            onError = { what, e -> errors += "$what: $e" },
        )

        fun mark(what: String) {
            log += what to scope.testScheduler.currentTime
        }

        fun timeOf(what: String): Long = log.first { it.first == what }.second

        fun plays(): List<String> = log.map { it.first }.filter { it.startsWith("play") && it.endsWith(" +") }

        fun names(): List<String> = log.map { it.first }
    }

    private fun Rig.gate(unit: String, play: Boolean = true): CompletableDeferred<Unit> =
        (if (play) playGate else prepareGate).getOrPut(unit) { CompletableDeferred() }

    /** A pipeline on this test's clock, disposed with the test. */
    private fun pipelineTest(
        prepareMs: (String) -> Long = { 100L },
        playMs: (String) -> Long = { 1_000L },
        handBack: Boolean = false,
        cloud: (String) -> Boolean = { false },
        body: suspend TestScope.(Rig) -> Unit,
    ) = runTest {
        val rig = Rig(this, prepareMs, playMs, handBack, cloud)
        try {
            body(rig)
        } finally {
            rig.pipeline.dispose()
        }
    }

    @Test
    fun `units play in the order they were submitted`() = pipelineTest(prepareMs = { if (it == "a") 500L else 10L }) { rig ->
        rig.pipeline.submit("a")
        rig.pipeline.submit("b")
        rig.pipeline.submit("c")
        advanceUntilIdle()
        assertEquals(listOf("play a +", "play b +", "play c +"), rig.plays())
        assertEquals(
            listOf("play a -", "play b -", "play c -"),
            rig.names().filter { it.startsWith("play") && it.endsWith(" -") },
        )
    }

    @Test
    fun `the next unit is prepared while the previous one is still playing`() = pipelineTest { rig ->
        rig.pipeline.submit("a")
        rig.pipeline.submit("b")
        rig.pipeline.submit("c")
        advanceUntilIdle()
        // a is prepared 0→100 and played 100→1100. b is ready at 200, long
        // before a ends…
        assertTrue(rig.timeOf("prepare b -") < rig.timeOf("play a -"))
        // …so playback goes straight on instead of waiting out a synthesis.
        assertEquals(rig.timeOf("play a -"), rig.timeOf("play b +"))
        assertEquals(rig.timeOf("play b -"), rig.timeOf("play c +"))
        assertEquals(3_100L, rig.timeOf("play c -"))
    }

    @Test
    fun `the look-ahead is bounded`() = pipelineTest { rig ->
        for (unit in listOf("a", "b", "c", "d", "e")) rig.pipeline.submit(unit)
        advanceUntilIdle()
        // At most two units are ahead of playback: one ready, one being prepared.
        assertTrue("c is prepared behind a and b", rig.timeOf("prepare c +") < rig.timeOf("play a -"))
        assertTrue("d only once a has been played", rig.timeOf("prepare d +") >= rig.timeOf("play a -"))
        assertTrue("e only once b has been played", rig.timeOf("prepare e +") >= rig.timeOf("play b -"))
    }

    @Test
    fun `each unit is accounted for once and the idle queue reports idle`() = pipelineTest { rig ->
        rig.pipeline.submit("a")
        rig.pipeline.submit("b")
        advanceUntilIdle()
        // a ends with b still owed; b ends with nothing behind it.
        assertEquals(listOf(true, false), rig.ends)
        assertEquals(1, rig.idle)
        assertEquals(0, rig.pipeline.pending.value)
        assertFalse(rig.pipeline.playing.value)
        assertFalse(rig.pipeline.preparing.value)
    }

    @Test
    fun `stop drops the queue and cancels what is in flight, and the pipeline recovers`() = pipelineTest { rig ->
        rig.pipeline.submit("a")
        rig.pipeline.submit("b")
        val gate = rig.gate("a")
        advanceUntilIdle()
        assertTrue(rig.pipeline.playing.value)

        rig.pipeline.stop()
        assertEquals(0, rig.pipeline.pending.value)
        assertFalse(rig.pipeline.playing.value)
        assertFalse(rig.pipeline.preparing.value)
        assertTrue("a dropped run is not accounted for", rig.ends.isEmpty())

        gate.complete(Unit)
        advanceUntilIdle()
        assertFalse("the cancelled unit does not run on", rig.names().contains("play a -"))

        rig.pipeline.submit("c")
        advanceUntilIdle()
        assertEquals(listOf("play a +", "play c +"), rig.plays())
        assertTrue(rig.names().contains("play c -"))
        assertFalse("b was dropped with the run", rig.names().contains("play b +"))
        assertEquals(0, rig.pipeline.pending.value)
    }

    @Test
    fun `a paused pipeline starts nothing but keeps what it has`() = pipelineTest { rig ->
        rig.pipeline.submit("c")
        rig.pipeline.setPaused(true)
        advanceUntilIdle()
        assertTrue("nothing starts while paused", rig.plays().isEmpty())
        assertEquals("but the unit is still owed", 1, rig.pipeline.pending.value)

        rig.pipeline.setPaused(false)
        advanceUntilIdle()
        assertEquals(listOf("play c +"), rig.plays())
        assertEquals(0, rig.pipeline.pending.value)
    }

    @Test
    fun `a pause during playback holds the next unit until resume`() = pipelineTest { rig ->
        rig.pipeline.submit("a")
        rig.pipeline.submit("b")
        val gate = rig.gate("a")
        advanceUntilIdle()
        assertEquals(listOf("play a +"), rig.plays())

        rig.pipeline.setPaused(true)
        gate.complete(Unit)
        advanceUntilIdle()
        assertEquals("b waits", listOf("play a +"), rig.plays())
        assertEquals(1, rig.pipeline.pending.value)

        rig.pipeline.setPaused(false)
        advanceUntilIdle()
        assertEquals("b plays, once", listOf("play a +", "play b +"), rig.plays())
        assertEquals(0, rig.pipeline.pending.value)
    }

    @Test
    fun `a unit the engine never began is played first afterwards, once`() =
        pipelineTest(prepareMs = { 0L }, handBack = true) { rig ->
            for (unit in listOf("a", "b", "c")) rig.pipeline.submit(unit)
            advanceUntilIdle()
            assertEquals(listOf("took b", "took c"), rig.names().filter { it.startsWith("took") })
            assertEquals("each is still played, in order, exactly once", listOf("play a +", "play b +", "play c +"), rig.plays())
            assertEquals(0, rig.pipeline.pending.value)
            assertEquals(1, rig.idle)
        }

    @Test
    fun `takeNext leaves a unit that is not wanted first in line`() =
        pipelineTest(prepareMs = { 0L }, handBack = true, cloud = { it == "b" }) { rig ->
            rig.pipeline.submit("a")
            rig.pipeline.submit("b")   // cloud audio: never taken behind an on-device unit
            rig.pipeline.submit("c")
            advanceUntilIdle()
            assertEquals(listOf("took c"), rig.names().filter { it.startsWith("took") })
            assertEquals(listOf("play a +", "play b +", "play c +"), rig.plays())
        }

    @Test
    fun `a unit that cannot be prepared is skipped and the rest still play`() =
        pipelineTest(prepareMs = { if (it == "b") throw IllegalStateException("no adapter") else 10L }) { rig ->
            for (unit in listOf("a", "b", "c")) rig.pipeline.submit(unit)
            advanceUntilIdle()
            assertEquals(listOf("play a +", "play c +"), rig.plays())
            assertEquals(listOf("unit could not be prepared: java.lang.IllegalStateException: no adapter"), rig.errors)
            // Each is accounted for once, at the moment it is done for: the
            // failed one while a and c are still owed, a while c is.
            assertEquals(listOf(true, true, false), rig.ends)
            assertEquals(0, rig.pipeline.pending.value)
            assertEquals(1, rig.idle)
        }

    @Test
    fun `a unit that fails to play does not stop the ones behind it`() =
        pipelineTest(playMs = { if (it == "b") throw IllegalStateException("engine") else 10L }) { rig ->
            for (unit in listOf("a", "b", "c")) rig.pipeline.submit(unit)
            advanceUntilIdle()
            assertEquals(listOf("play a +", "play b +", "play c +"), rig.plays())
            assertEquals(listOf("unit could not be played: java.lang.IllegalStateException: engine"), rig.errors)
            assertEquals("the failed unit is accounted for like any other", 3, rig.ends.size)
            assertEquals(0, rig.pipeline.pending.value)
        }

    @Test
    fun `a disposed pipeline accepts nothing`() = pipelineTest { rig ->
        rig.pipeline.dispose()
        rig.pipeline.submit("a")
        advanceUntilIdle()
        assertTrue(rig.plays().isEmpty())
        assertEquals(0, rig.pipeline.pending.value)
    }
}
