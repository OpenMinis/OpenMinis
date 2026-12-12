package com.openminis.app.ui.chat

import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261111-01] The selection menu's placement, on the geometry measured on
 * the vphone (430x932pt, top bar to 110pt, composer from 790pt, status bar 59pt,
 * home indicator 34pt). One unit = one point here.
 */
class SelectionMenuPlacementTest {

    private val content = IntRect(0, 110, 430, 790)
    private val safe = IntRect(0, 59, 430, 898)
    private val gapA = 15
    private val gapB = 16
    private val margin = 24
    private val minH = 112

    /** iOS's own bar: one row, 314pt wide. */
    private val bar = IntSize(314, 44)

    private fun plan(sel: IntRect) = SelectionMenuPlacement.plan(sel, content, safe, gapA, gapB, margin, minH)

    private fun place(sel: IntRect, menu: IntSize): Pair<SelectionMenuPlacement.Plan, IntRect> {
        val p = plan(sel)
        val capped = IntSize(menu.width, minOf(menu.height, p.maxHeightPx))
        val o = SelectionMenuPlacement.position(p, sel, safe, capped, gapA, gapB, margin)
        return p to IntRect(o.x, o.y, o.x + capped.width, o.y + capped.height)
    }

    private fun overlaps(a: IntRect, b: IntRect) = a.left < b.right && b.left < a.right && a.top < b.bottom && b.top < a.bottom

    @Test
    fun `a word in the upper half gets the menu under it, as iOS did at 352pt`() {
        val sel = IntRect(11, 352, 73, 379)
        val (p, menu) = place(sel, bar)
        assertFalse(p.above)
        assertEquals(379 + gapB, menu.top)
    }

    @Test
    fun `a word in the lower half gets the menu over it, as iOS did at 494pt`() {
        val sel = IntRect(11, 494, 67, 520)
        val (p, menu) = place(sel, bar)
        assertTrue(p.above)
        assertEquals(494 - gapA, menu.bottom)
    }

    @Test
    fun `the switch falls between the line centres iOS measured, 445 and 482`() {
        assertFalse(plan(IntRect(13, 431, 78, 458)).above)
        assertTrue(plan(IntRect(11, 469, 81, 495)).above)
    }

    @Test
    fun `a tie goes above`() {
        // 436 - 15 - (110 + 24) = 287 = (790 - 24) - (463 + 16).
        assertTrue(plan(IntRect(20, 436, 80, 463)).above)
    }

    @Test
    fun `the menu is centred on the selection and kept 24 from the screen edges`() {
        val centre = place(IntRect(133, 352, 243, 379), bar).second
        assertEquals((133 + 243) / 2, (centre.left + centre.right) / 2)
        val left = place(IntRect(11, 352, 73, 379), bar).second
        assertEquals(24, left.left)
        val right = place(IntRect(281, 352, 353, 379), bar).second
        assertEquals(430 - 24, right.right)
    }

    @Test
    fun `a tall Android menu is capped to the room and never covers the selection`() {
        val list = IntSize(260, 420)
        for (sel in listOf(
            IntRect(11, 352, 73, 379),
            IntRect(11, 494, 67, 520),
            IntRect(11, 179, 413, 621),
            IntRect(11, 140, 413, 697),
        )) {
            val (p, menu) = place(sel, list)
            assertTrue("clear at $sel", p.clearOfSelection)
            assertFalse("overlap at $sel: $menu", overlaps(menu, sel))
            assertTrue("inside the safe area at $sel", menu.top >= safe.top + margin && menu.bottom <= safe.bottom - margin)
        }
    }

    @Test
    fun `a selection down to 722pt keeps the bar under it, as iOS did`() {
        val sel = IntRect(11, 140, 413, 722)
        val (p, menu) = place(sel, bar)
        assertFalse(p.above)
        assertEquals(722 + gapB, menu.top)
        assertFalse(overlaps(menu, sel))
    }

    @Test
    fun `with no room in the content area the menu crosses the composer, not the text`() {
        // 140 - 15 - 134 < 112 above; 766 - (740 + 16) < 112 below, inside the content area.
        val sel = IntRect(11, 140, 413, 740)
        val (p, menu) = place(sel, IntSize(260, 420))
        assertFalse(p.above)
        assertTrue(p.clearOfSelection)
        assertTrue(menu.bottom > content.bottom)
        assertFalse(overlaps(menu, sel))
    }

    @Test
    fun `when the preferred side is too tight against the screen the other side is used`() {
        // More content room under it, but the safe area ends right after.
        val tightSafe = IntRect(0, 59, 430, 700)
        val sel = IntRect(11, 300, 80, 560)
        val p = SelectionMenuPlacement.plan(sel, IntRect(0, 110, 430, 900), tightSafe, gapA, gapB, margin, minH)
        assertTrue(p.above)
        assertTrue(p.clearOfSelection)
    }

    @Test
    fun `a selection filling the screen is the one case allowed to overlap`() {
        val p = plan(IntRect(11, 90, 413, 870))
        assertFalse(p.clearOfSelection)
        assertTrue(p.maxHeightPx >= minH)
    }
}
