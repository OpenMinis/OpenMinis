package com.openminis.app.ui.sessions

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [UI-261103-02] In the sidebar the selected row's tint touched the hovered
 * neighbour's, and the fill was taller inside than wide.
 */
class SessionRowFillSpacingTest {
    @Test
    fun `a loose row's fill leaves a gap to the next one`() {
        assertTrue(LOOSE_ROW_FILL_GAP.value > 0f)
    }

    @Test
    fun `a loose row's fill is as far from the avatar at the top as at the side`() {
        assertEquals(AVATAR_INSET_DP, LOOSE_ROW_FILL_INSET)
    }

    @Test
    fun `a loose row keeps its height`() {
        assertEquals(ROW_VERTICAL_INSET_DP, LOOSE_ROW_FILL_GAP + LOOSE_ROW_FILL_INSET)
    }

    @Test
    fun `the title and last message fit beside the avatar at the default font size`() {
        // 44dp avatar, 1dp between the lines; 1sp is 1dp at font scale 1.
        assertTrue(ROW_TITLE_LINE_HEIGHT.value + 1f + ROW_SUBTITLE_LINE_HEIGHT.value <= 44f)
    }
}
