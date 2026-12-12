package com.openminis.app.ui.chat

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.currentTime
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** [PERF-261210-03] The chat screen's rate cap that rests when nothing arrives. */
@OptIn(ExperimentalCoroutinesApi::class)
class ThrottleLatestTest {

    @Test
    fun `a burst is capped to one value per period and ends on the latest`() = runTest {
        val clock = { currentTime * 1_000_000 }
        val seen = mutableListOf<Pair<Long, Int>>()
        // 21 values, one every 10 ms: t = 0..200.
        flow { repeat(21) { emit(it); delay(10) } }
            .throttleLatest(80, clock)
            .collect { seen += currentTime to it }
        // First value at once, then one per 80 ms (the newest that had
        // arrived when the rest ended; the value produced at that same
        // instant comes in the next slot), then the last one.
        assertEquals(listOf(0L to 0, 80L to 7, 160L to 15, 240L to 20), seen)
    }

    @Test
    fun `a lone value is passed on at once, not held for a period`() = runTest {
        val clock = { currentTime * 1_000_000 }
        val source = MutableSharedFlow<Int>(extraBufferCapacity = 8)
        val seen = mutableListOf<Pair<Long, Int>>()
        val job = launch { source.throttleLatest(80, clock).collect { seen += currentTime to it } }
        runCurrent()
        advanceTimeBy(1_000)
        source.emit(7)
        runCurrent()
        assertEquals(listOf(1_000L to 7), seen)
        job.cancel()
    }

    @Test
    fun `nothing is scheduled while the upstream is quiet`() = runTest {
        val clock = { currentTime * 1_000_000 }
        val source = MutableSharedFlow<Int>(extraBufferCapacity = 8)
        val job = launch { source.throttleLatest(80, clock).collect { } }
        runCurrent()
        source.emit(1)
        advanceUntilIdle()
        // The rest after the one value is over; a ticker would keep virtual
        // time running forever (sample() never lets advanceUntilIdle return
        // at 80 ms - it has no idle).
        assertEquals(80L, currentTime)
        advanceTimeBy(60_000)
        runCurrent()
        assertEquals(60_080L, currentTime)
        assertTrue(job.isActive)
        job.cancel()
    }

    @Test
    fun `the collector's own time counts towards the period`() = runTest {
        val clock = { currentTime * 1_000_000 }
        val seen = mutableListOf<Long>()
        flow { emit(1); emit(2) }
            .throttleLatest(80, clock)
            .collect { seen += currentTime; delay(50) }
        // 50 ms of work + 30 ms of rest, not 50 + 80.
        assertEquals(listOf(0L, 80L), seen)
    }

    @Test
    fun `the chat screen has no fixed-period sampler left`() {
        val src = File("src/main/java/com/openminis/app/ui/chat/ChatScreen.kt").readText()
        assertTrue(Regex("""\.sample\(\d""").find(src) == null)
        assertEquals(2, Regex("""\.throttleLatest\(""").findAll(src).count())
    }
}
