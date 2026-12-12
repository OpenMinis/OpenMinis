package com.openminis.app.ui.components

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp

/**
 * [T-android-menu-screen-margin] MinisMenu placement keeps an 8dp screen margin
 * (it used to sit flush against the edge), still honours alignEnd / offset /
 * flip-above, and never inverts the clamp range. [T-android-menu-shadow-clip]
 * its shadow stays inside the Popup window's 8dp reserve.
 */
class MinisMenuPositionTest {

    // Pixel 4a-like window in px; margin = 8dp at 2.75 px/dp ≈ 22px.
    private val window = IntSize(1080, 2000)
    private val m = 22
    private val popup = IntSize(600, 800)

    private fun pos(
        anchor: IntRect, popupSize: IntSize = popup, alignEnd: Boolean = false,
        offX: Int = 0, offY: Int = 0, win: IntSize = window,
    ): IntOffset = MinisMenuPosition.compute(anchor, win, popupSize, alignEnd, offX, offY, m, m)

    @Test
    fun `default anchors the popup's left edge on the anchor's left edge`() {
        assertEquals(IntOffset(100, 300), pos(IntRect(100, 200, 200, 300)))
    }

    @Test
    fun `alignEnd anchors the popup's right edge on the anchor's right edge`() {
        assertEquals(IntOffset(800 - 600, 300), pos(IntRect(700, 200, 800, 300), alignEnd = true))
    }

    @Test
    fun `an overflow on the right stops at the margin, not flush with the edge`() {
        // The reported case: the top-bar menu ran to 2px from the right edge.
        val p = pos(IntRect(1000, 100, 1070, 180))
        assertEquals(window.width - m - popup.width, p.x)
    }

    @Test
    fun `an overflow on the left stops at the margin`() {
        assertEquals(m, pos(IntRect(0, 100, 50, 180)).x)
        assertEquals(m, pos(IntRect(300, 100, 400, 180), alignEnd = true).x) // 400 - 600 < margin
    }

    @Test
    fun `no room below flips above, and the flipped menu still respects the margin`() {
        val anchor = IntRect(100, 1700, 200, 1780)
        val p = pos(anchor)
        assertEquals(1700 - popup.height, p.y) // above the anchor
        assertTrue(p.y >= m)
        // Fits neither below (400 + 1700 > 2000 - 22) nor above (300 - 1700 < 22):
        // stays below and slides up to the bottom margin.
        val tall = IntSize(600, 1700)
        val q = pos(IntRect(100, 300, 200, 400), popupSize = tall)
        assertEquals(window.height - m - tall.height, q.y)
        assertTrue(q.y >= m)
    }

    @Test
    fun `fitting below needs the bottom margin too`() {
        // belowY + h = 1190 + 800 = 1990: inside the window, but inside the 22px margin.
        val p = pos(IntRect(100, 1100, 200, 1190))
        assertEquals("flipped above rather than touching the bottom edge", 1100 - 800, p.y)
    }

    @Test
    fun `a popup larger than the space between the margins is centred without throwing`() {
        val huge = IntSize(1070, 1990)
        val p = pos(IntRect(500, 500, 600, 600), popupSize = huge)
        assertEquals((1080 - 1070) / 2, p.x)
        assertEquals((2000 - 1990) / 2, p.y)
        // Larger than the whole window: still no exception, still centred.
        val bigger = pos(IntRect(0, 0, 10, 10), popupSize = IntSize(1200, 2400))
        assertEquals(IntOffset(-60, -200), bigger)
    }

    @Test
    fun `offset keeps its meaning - finger anchor and the 6dp bubble gap`() {
        // Session long-press: zero-size anchor at the row origin, menu at the finger.
        val finger = pos(IntRect(0, 400, 0, 400), offX = 300, offY = 120)
        assertEquals(IntOffset(300, 520), finger)
        // Message bubble menu: 6dp (≈16px) below the bubble, right-aligned.
        val bubble = pos(IntRect(400, 600, 1000, 900), alignEnd = true, offY = 16)
        assertEquals(IntOffset(1000 - 600, 916), bubble)
        // Flipped above, the offset is the gap above the anchor.
        val flipped = pos(IntRect(100, 1500, 200, 1600), offY = 16)
        assertEquals(1500 - 800 - 16, flipped.y)
    }

    @Test
    fun `clampOrCenter never inverts its range`() {
        assertEquals(22, MinisMenuPosition.clampOrCenter(-50, 100, 1080, 22))
        assertEquals(1080 - 22 - 100, MinisMenuPosition.clampOrCenter(5000, 100, 1080, 22))
        assertEquals((300 - 290) / 2, MinisMenuPosition.clampOrCenter(0, 290, 300, 22)) // max(-12) < margin
    }

    @Test
    fun `shadow stays inside the Popup window's 8dp reserve`() {
        val src = ProductionSources.read("ui/components/MinisMenu.kt")
        assertFalse("no Modifier.shadow halo", src.contains(".shadow("))
        assertFalse("no 24dp elevation left", Regex("""shadowElevation: Dp = 24\.dp""").containsMatchIn(src))
        val default = Regex("""shadowElevation: Dp = (\d+)\.dp""").find(src)!!.groupValues[1].toInt()
        assertTrue("default shadow $default dp <= 8dp", default <= 8)
        assertTrue(src.contains("val MAX_POPUP_SHADOW_ELEVATION: Dp = 8.dp"))
        assertTrue("any caller value is capped", src.contains("shadowElevation.coerceAtMost(MinisMenuPosition.MAX_POPUP_SHADOW_ELEVATION)"))
        assertTrue("margins are 8dp", src.contains("val HORIZONTAL_MARGIN: Dp = 8.dp") && src.contains("val VERTICAL_MARGIN: Dp = 8.dp"))
        assertTrue("provider delegates to the tested function", src.contains("MinisMenuPosition.compute("))
    }

    // [UI-261103-04] The chat's top-bar menu grew past most of the screen.
    @Test
    fun `a capped menu stops at its share of the window and never below the floor`() {
        assertEquals(500.dp, MinisMenuPosition.maxHeight(1000.dp, 0.5f))
        assertEquals(MinisMenuPosition.MIN_CAPPED_HEIGHT, MinisMenuPosition.maxHeight(560.dp, 0.5f))
        // A window shorter than the floor still keeps the menu inside the margins.
        assertEquals(284.dp, MinisMenuPosition.maxHeight(300.dp, 0.5f))
    }

    @Test
    fun `an uncapped menu is as tall as the margins allow`() {
        assertEquals(984.dp, MinisMenuPosition.maxHeight(1000.dp, null))
        assertEquals(0.dp, MinisMenuPosition.maxHeight(10.dp, null))
    }

    // ── [UI-261108-05] right-click menu at a point ───────────────────────

    private fun at(x: Int, y: Int, popupSize: IntSize = popup, rtl: Boolean = false): IntOffset =
        MinisMenuPosition.computeAtPoint(IntOffset(x, y), window, popupSize, m, m, rtl)

    @Test
    fun `a point with room opens the menu right and down from it`() {
        assertEquals(IntOffset(100, 300), at(100, 300))
    }

    @Test
    fun `no room on the right flips the menu to the left of the point`() {
        assertEquals(IntOffset(900 - 600, 300), at(900, 300))
    }

    @Test
    fun `no room below flips the menu above the point`() {
        assertEquals(IntOffset(100, 1500 - 800), at(100, 1500))
    }

    @Test
    fun `the bottom-right corner flips both ways`() {
        assertEquals(IntOffset(300, 700), at(900, 1500))
    }

    @Test
    fun `right-to-left grows left first and right only when the left is short`() {
        assertEquals(IntOffset(700 - 600, 300), at(700, 300, rtl = true))
        assertEquals(IntOffset(100, 300), at(100, 300, rtl = true))
    }

    @Test
    fun `a menu taller than either side takes the bigger side and stays inside the margins`() {
        val tall = IntSize(600, 1500)
        // Point in the lower half: above wins, clamped to the top margin.
        assertEquals(m, at(100, 1000, tall).y)
        // Point in the upper half: below wins, slid up to end at the bottom margin.
        assertEquals(2000 - m - 1500, at(100, 900, tall).y)
    }

    @Test
    fun `a menu wider than the window is centred`() {
        assertEquals((1080 - 1200) / 2, at(500, 300, IntSize(1200, 400)).x)
    }

    // ── [UI-261108-05] a menu beside a selection span ────────────────────

    private val list = IntRect(0, 300, 1080, 1800)   // the chat content area

    private fun beside(x: Int, top: Int, bottom: Int, h: Int = 600): IntOffset =
        MinisMenuPosition.computeBeside(x, top, bottom, list, IntSize(500, h), m, m)

    @Test
    fun `a selection with room below gets the menu under its last line`() {
        assertEquals(IntOffset(100, 700), beside(100, 500, 700))
    }

    @Test
    fun `a selection near the bottom gets the menu over its first line`() {
        assertEquals(IntOffset(100, 1300 - 600), beside(100, 1300, 1500))
    }

    @Test
    fun `the menu never leaves the content area`() {
        // Neither side fits a 1400px menu: the bigger side, clamped to the area.
        assertEquals(300 + m, beside(100, 1000, 1100, h = 1400).y)
        // Right edge: flipped to end at the anchor.
        assertEquals(900 - 500, beside(900, 500, 700).x)
    }
}

