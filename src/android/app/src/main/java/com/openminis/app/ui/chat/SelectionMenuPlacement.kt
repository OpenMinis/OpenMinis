package com.openminis.app.ui.chat

import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntRect
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp

/**
 * [PAR-261111-01] Where a touch selection's menu goes, measured from iOS
 * Minis on the vphone (iOS 26, the system edit menu over a UITextView; Minis
 * sets no placement of its own):
 *
 * - Side: the one with more room. A selection in the upper half of the chat
 *   gets the menu under it, one in the lower half over it - not "always above"
 *   (a word at y 365pt got it below, one at y 507pt above; the switch fell
 *   between line centres 445pt and 482pt, the middle of the content area).
 *   A tall selection compares the room over its top with the room under its
 *   bottom.
 * - Gap: 15pt between the text line and the menu on both sides, which is just
 *   clear of the handle dot (2pt under the end dot / over the start dot).
 *   Android draws both dots under their lines, so the gap under the selection
 *   is the dot plus 2dp and the gap over it 15dp.
 * - Never over the selection. iOS kept the bar beside a selection that ran
 *   down to 722pt (bar 738-782pt, the composer from about 790pt), so it was
 *   not seen choosing between the composer and the text; the order here is:
 *   inside the chat content area (off the top bar and the composer) first, then
 *   across the bar or the composer, never across the selected text.
 * - Horizontal: centred on the selection, kept 24pt from the screen edges
 *   (measured 23-30pt).
 *
 * The Android menu is a vertical list and can be taller than the room left
 * (iOS's is one 44pt row), so the room on the chosen side also caps its
 * height; the list scrolls. Only when even [MIN_MENU_HEIGHT] does not fit
 * on either side - the selection fills the screen - may it overlap the text.
 */
internal object SelectionMenuPlacement {
    val GAP_ABOVE = 15.dp
    /** Under the last line: past the end handle dot (14dp), then 2dp, as iOS. */
    val GAP_BELOW = 16.dp
    val EDGE_MARGIN = 24.dp
    /** Two rows and the list padding: less than this is no usable menu. */
    val MIN_MENU_HEIGHT = 112.dp

    data class Plan(
        /** True: the menu's bottom is [GAP_ABOVE] over the selection; false: its top is [GAP_BELOW] under it. */
        val above: Boolean,
        /** The tallest the menu may be so it stays off the selection and inside [safe]. */
        val maxHeightPx: Int,
        /** False when the selection fills the screen and the menu has to overlap it. */
        val clearOfSelection: Boolean,
    )

    /**
     * [selection], [content] and [safe] are window pixels: the visible part of
     * the selection, the chat content area (under the top bar, over the
     * composer) and the window less system bars and keyboard.
     */
    fun plan(
        selection: IntRect,
        content: IntRect,
        safe: IntRect,
        gapAbovePx: Int,
        gapBelowPx: Int,
        marginPx: Int,
        minHeightPx: Int,
    ): Plan {
        // The content area never reaches past the safe area (a keyboard may
        // have come up without the chat list shrinking yet).
        val inner = IntRect(
            maxOf(content.left, safe.left), maxOf(content.top, safe.top),
            minOf(content.right, safe.right), minOf(content.bottom, safe.bottom),
        )
        val roomAboveContent = selection.top - gapAbovePx - (inner.top + marginPx)
        val roomBelowContent = inner.bottom - marginPx - (selection.bottom + gapBelowPx)
        // A tie goes over the selection: iOS was never measured at one, and
        // above is what the owner asked for.
        val above = roomAboveContent >= roomBelowContent
        // 1. Inside the content area, on the roomier side, then the other.
        val first = if (above) roomAboveContent else roomBelowContent
        if (first >= minHeightPx) return Plan(above, first, clearOfSelection = true)
        val second = if (above) roomBelowContent else roomAboveContent
        if (second >= minHeightPx) return Plan(!above, second, clearOfSelection = true)
        // 2. Across the top bar or the composer, still off the text.
        val roomAbove = selection.top - gapAbovePx - (safe.top + marginPx)
        val roomBelow = safe.bottom - marginPx - (selection.bottom + gapBelowPx)
        val wide = if (above) roomAbove else roomBelow
        if (wide >= minHeightPx) return Plan(above, wide, clearOfSelection = true)
        val wideOther = if (above) roomBelow else roomAbove
        if (wideOther >= minHeightPx) return Plan(!above, wideOther, clearOfSelection = true)
        // 3. The selection fills the screen: nothing can stay off it.
        val whole = (safe.height - 2 * marginPx).coerceAtLeast(minHeightPx)
        return Plan(above = roomAbove >= roomBelow, maxHeightPx = whole, clearOfSelection = false)
    }

    /** The menu's top-left once its (capped) size is known. */
    fun position(
        plan: Plan,
        selection: IntRect,
        safe: IntRect,
        menu: IntSize,
        gapAbovePx: Int,
        gapBelowPx: Int,
        marginPx: Int,
    ): IntOffset {
        val centre = (selection.left + selection.right) / 2
        val x = clamp(centre - menu.width / 2, safe.left + marginPx, safe.right - marginPx - menu.width, safe, menu.width)
        val wanted = if (plan.above) selection.top - gapAbovePx - menu.height else selection.bottom + gapBelowPx
        val y = clamp(wanted, safe.top + marginPx, safe.bottom - marginPx - menu.height, safe, menu.height, vertical = true)
        return IntOffset(x, y)
    }

    private fun clamp(value: Int, min: Int, max: Int, safe: IntRect, size: Int, vertical: Boolean = false): Int {
        if (max < min) {
            // Wider / taller than the room: centre it on the safe area.
            return if (vertical) safe.top + (safe.height - size) / 2 else safe.left + (safe.width - size) / 2
        }
        return value.coerceIn(min, max)
    }
}
