package com.openminis.app.ui.navigation

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** [PAR-261101-13] The empty detail column says why it is empty. */
class SplitDetailPlaceholderKindTest {

    @Test fun beforeTheLoadEndsItIsLoadingWhateverTheListHolds() {
        assertEquals(SplitDetailPlaceholderKind.Loading, splitDetailPlaceholderKind(false, false))
        assertEquals(SplitDetailPlaceholderKind.Loading, splitDetailPlaceholderKind(false, true))
    }

    @Test fun loadedWithNothingOffersANewChat() {
        assertEquals(SplitDetailPlaceholderKind.NothingToSelect, splitDetailPlaceholderKind(true, false))
    }

    @Test fun loadedWithHistoryAsksForASelection() {
        assertEquals(SplitDetailPlaceholderKind.NotSelected, splitDetailPlaceholderKind(true, true))
    }

    @Test fun aSidewaysDragPastTheDistanceRevealsTheList() {
        assertTrue(ListRevealDrag.reveals(dx = 40f, dy = 10f, distancePx = 40f))
        assertFalse(ListRevealDrag.reveals(dx = 39f, dy = 0f, distancePx = 40f))
    }

    @Test fun aDragTowardsTheChatOrAtASteepAngleDoesNot() {
        assertFalse(ListRevealDrag.reveals(dx = -60f, dy = 0f, distancePx = 40f))
        assertFalse(ListRevealDrag.reveals(dx = 60f, dy = 40f, distancePx = 40f))
        assertTrue(ListRevealDrag.isOffAxis(dx = 60f, dy = 40f))
    }

    @Test fun aFlickNeedsSpeedAndTheRightDirection() {
        assertTrue(ListRevealDrag.flicks(dx = 10f, dy = 2f, velocityX = 400f, flickPx = 400f))
        assertFalse(ListRevealDrag.flicks(dx = 10f, dy = 2f, velocityX = 399f, flickPx = 400f))
        assertFalse(ListRevealDrag.flicks(dx = -10f, dy = 2f, velocityX = 500f, flickPx = 400f))
    }
}
