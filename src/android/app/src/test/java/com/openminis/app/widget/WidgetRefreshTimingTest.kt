package com.openminis.app.widget

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * [FEAT-WIDGET-V1-ANDROID] When a widget refresh runs: 2 s after the last
 * change, at most every 15 s while a reply streams, and never starved by
 * changes that keep arriving.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class WidgetRefreshTimingTest {

    private val timing = WidgetRefreshTiming()

    // ---- the arithmetic ----

    @Test
    fun `a change is drawn two seconds later`() {
        assertEquals(12_000L, timing.dueAt(now = 10_000, firstPendingAt = 10_000, lastRefreshAt = null, streaming = false))
    }

    @Test
    fun `while streaming the next draw waits for 15 seconds since the last`() {
        assertEquals(25_000L, timing.dueAt(now = 11_000, firstPendingAt = 11_000, lastRefreshAt = 10_000, streaming = true))
    }

    @Test
    fun `streaming long after the last draw is only debounced`() {
        assertEquals(102_000L, timing.dueAt(now = 100_000, firstPendingAt = 100_000, lastRefreshAt = 10_000, streaming = true))
    }

    @Test
    fun `streaming with no draw yet is only debounced`() {
        assertEquals(2_500L, timing.dueAt(now = 500, firstPendingAt = 500, lastRefreshAt = null, streaming = true))
    }

    @Test
    fun `changes that keep arriving cannot push the draw past 15 seconds`() {
        // First change at 0, another at 14.5 s: debounce alone would say 16.5 s.
        assertEquals(15_000L, timing.dueAt(now = 14_500, firstPendingAt = 0, lastRefreshAt = null, streaming = false))
        // And one arriving after the cap is drawn at once, never in the past.
        assertEquals(20_000L, timing.dueAt(now = 20_000, firstPendingAt = 0, lastRefreshAt = null, streaming = false))
    }

    // ---- the scheduler, on virtual time ----

    private class Harness(streaming: Boolean = false) {
        val dispatcher = StandardTestDispatcher()
        val scope = TestScope(dispatcher)
        var streaming = streaming
        val draws = mutableListOf<Long>()
        val scheduler = WidgetRefreshScheduler(
            scope = scope,
            now = { dispatcher.scheduler.currentTime },
            isStreaming = { this.streaming },
            redraw = { draws += dispatcher.scheduler.currentTime },
        )

        fun advance(ms: Long) {
            scope.advanceTimeBy(ms)
            scope.runCurrent()
        }
    }

    @Test
    fun `a burst of changes is one draw, two seconds after the last`() {
        val h = Harness()
        h.scheduler.requestRefresh()
        h.advance(500)
        h.scheduler.requestRefresh()
        h.advance(500)
        h.scheduler.requestRefresh()
        h.advance(1_999)
        assertEquals(emptyList<Long>(), h.draws)
        h.advance(1)
        assertEquals(listOf(3_000L), h.draws)
        h.advance(60_000)
        assertEquals("nothing more without a new change", listOf(3_000L), h.draws)
    }

    @Test
    fun `a change every second while streaming draws every 15 seconds`() {
        val h = Harness(streaming = true)
        repeat(46) {
            h.scheduler.requestRefresh()
            h.advance(1_000)
        }
        h.advance(20_000)
        // First draw is the plain debounce cap (15 s of unbroken changes),
        // then one per 15 s; the last change is drawn after the stream ends.
        assertEquals(listOf(15_000L, 30_000L, 45_000L, 60_000L), h.draws)
    }

    @Test
    fun `the end of a reply is drawn after the debounce, not after 15 seconds`() {
        val h = Harness(streaming = true)
        h.scheduler.refreshNow()
        h.advance(0)
        assertEquals(listOf(0L), h.draws)
        h.advance(3_000)
        h.streaming = false
        h.scheduler.requestRefresh()
        h.advance(2_000)
        assertEquals(listOf(0L, 5_000L), h.draws)
    }

    @Test
    fun `refreshNow draws at once and replaces a waiting draw`() {
        val h = Harness()
        h.scheduler.requestRefresh()
        h.advance(1_000)
        h.scheduler.refreshNow()
        h.advance(0)
        assertEquals(listOf(1_000L), h.draws)
        h.advance(10_000)
        assertEquals("the waiting draw did not also run", listOf(1_000L), h.draws)
    }

    @Test
    fun `a draw that throws does not stop later draws`() {
        val dispatcher = StandardTestDispatcher()
        val scope = TestScope(dispatcher)
        var calls = 0
        val scheduler = WidgetRefreshScheduler(
            scope = scope,
            now = { dispatcher.scheduler.currentTime },
            redraw = { calls += 1; if (calls == 1) error("launcher went away") },
        )
        scheduler.refreshNow()
        scope.runCurrent()
        scheduler.refreshNow()
        scope.runCurrent()
        assertEquals(2, calls)
    }
}
