package com.openminis.app.agent.userask

import com.openminis.app.agent.userask.UserAskBannerQueue.Item
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** [PAR-261101-17] One banner at a time, first come, first served. */
class UserAskBannerQueueTest {

    private val queue = UserAskBannerQueue()
    private val a = Item("a", "s1")
    private val b = Item("b", "s2")

    private fun tick(
        vararg pending: Item,
        now: Long,
        viewing: Set<String> = emptySet(),
        keyboard: Boolean = false,
        foreground: Boolean = true,
    ) = queue.update(pending.toList(), { it in viewing }, keyboard, foreground, now)

    @Test fun firstComeFirstServedAndANewerAskOnlyCounts() {
        tick(a, now = 0)
        tick(a, b, now = 100)
        assertEquals("a", queue.shown.current)
        assertEquals(1, queue.shown.queued)
    }

    @Test fun itEndsAfterFiveSecondsAndTheNextComesAfterTheGap() {
        tick(a, b, now = 0)
        tick(a, b, now = 5_000)
        assertNull(queue.shown.current)
        tick(a, b, now = 5_100)
        assertNull(queue.shown.current)
        tick(a, b, now = 5_300)
        assertEquals("b", queue.shown.current)
    }

    @Test fun anAskIsBanneredOnce() {
        tick(a, now = 0)
        tick(a, now = 5_000)
        tick(a, now = 6_000)
        assertNull(queue.shown.current)
    }

    @Test fun anAnsweredAskLeavesTheBanner() {
        tick(a, b, now = 0)
        tick(b, now = 100)
        assertNull(queue.shown.current)
        tick(b, now = 400)
        assertEquals("b", queue.shown.current)
    }

    @Test fun theChatOnScreenNeverGetsABanner() {
        tick(a, now = 0, viewing = setOf("s1"))
        assertNull(queue.shown.current)
        tick(a, now = 1_000)
        assertNull(queue.shown.current)
    }

    @Test fun openingItsChatEndsTheBanner() {
        tick(a, now = 0)
        tick(a, now = 100, viewing = setOf("s1"))
        assertNull(queue.shown.current)
    }

    @Test fun nothingNewComesUpOverTheKeyboardAndItWaits() {
        tick(a, now = 0, keyboard = true)
        assertNull(queue.shown.current)
        tick(a, now = 100)
        assertEquals("a", queue.shown.current)
    }

    @Test fun aBannerAlreadyUpStaysWhenTheKeyboardRises() {
        tick(a, now = 0)
        tick(a, now = 100, keyboard = true)
        assertEquals("a", queue.shown.current)
    }

    @Test fun expandingPausesTheTimeAndCollapsingResumesIt() {
        tick(a, now = 0)
        queue.expand(1_000)
        assertTrue(queue.shown.expanded)
        tick(a, now = 60_000)
        assertEquals("a", queue.shown.current)
        queue.collapse(60_000)
        tick(a, now = 63_999)
        assertEquals("a", queue.shown.current)
        tick(a, now = 64_000)
        assertNull(queue.shown.current)
    }

    @Test fun collapsingLeavesAtLeastASecond() {
        tick(a, now = 0)
        queue.expand(4_900)
        queue.collapse(10_000)
        tick(a, now = 10_999)
        assertEquals("a", queue.shown.current)
    }

    @Test fun aSwipeEndsItAndTheAskIsNotBanneredAgain() {
        tick(a, now = 0)
        queue.dismiss(100)
        tick(a, now = 1_000)
        assertNull(queue.shown.current)
    }

    @Test fun backgroundClearsEverythingAndNothingReturns() {
        tick(a, b, now = 0)
        tick(a, b, now = 100, foreground = false)
        assertNull(queue.shown.current)
        assertEquals(0, queue.shown.queued)
        tick(a, b, now = 1_000)
        assertNull(queue.shown.current)
    }
}
