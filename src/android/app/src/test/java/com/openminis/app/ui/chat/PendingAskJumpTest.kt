package com.openminis.app.ui.chat

import com.openminis.app.ui.chat.PendingAskJump.Card
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** [PAR-261101-16] The number and the jump always agree. */
class PendingAskJumpTest {

    private val a = Card("a", 10)
    private val b = Card("b", 20)
    private val c = Card("c", 30)
    private val cards = listOf(a, b, c)

    @Test fun nearestAtOrAboveTheViewportFirst() {
        assertEquals(b, PendingAskJump.next(cards, null, viewportTop = 25))
        assertEquals(b, PendingAskJump.next(cards, null, viewportTop = 20))
    }

    @Test fun nothingAboveGoesToTheNearestBelow() {
        assertEquals(a, PendingAskJump.next(cards, null, viewportTop = 5))
    }

    @Test fun furtherTapsGoEarlierAndWrapToTheNewest() {
        assertEquals(a, PendingAskJump.next(cards, b, 0))
        assertEquals(c, PendingAskJump.next(cards, a, 0))
    }

    @Test fun anAnsweredCardKeepsItsPlaceInTheWalk() {
        val left = listOf(a, c)
        assertEquals(a, PendingAskJump.next(left, b, 0))
        assertEquals(c, PendingAskJump.next(listOf(b, c), a, 0))
    }

    @Test fun aSingleCardStaysOnItself() {
        assertEquals(a, PendingAskJump.next(listOf(a), a, 0))
    }

    @Test fun noCardsNoJump() {
        assertNull(PendingAskJump.next(emptyList(), a, 0))
    }

    @Test fun anAskWithNoCardInTheListIsNotCounted() {
        val rows = mapOf("tool:m1:t1" to 7, "user:u" to 3, "tool:m2:t2" to 2)
        val found = PendingAskJump.reachable(listOf("r1" to "t1", "r2" to "t2", "r3" to "gone"), rows)
        assertEquals(listOf(Card("r2", 2), Card("r1", 7)), found)
    }

    @Test fun labelCountsThenShowsThePositionByAge() {
        assertEquals("3", PendingAskJump.label(cards, null))
        assertEquals("2/3", PendingAskJump.label(cards, b))
        assertEquals("2", PendingAskJump.label(listOf(a, c), b))
    }
}
