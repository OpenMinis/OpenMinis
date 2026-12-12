package com.openminis.app.ui.chat

import androidx.compose.ui.unit.Density
import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * [UI-261103-06] On a HyperOS phone with a larger system font the title's rows
 * crowded and the third sat on the bar's edge: the font needed more than the
 * fixed line heights gave it.
 */
class ChatTitleRowsTest {
    @Test
    fun `a row keeps its designed height when the font fits in it`() {
        assertEquals(19f, chatTitleLinePx(designedPx = 19f, neededPx = 18.75f), 0f)
    }

    @Test
    fun `a row grows to what a taller font needs`() {
        assertEquals(21.2f, chatTitleLinePx(designedPx = 19f, neededPx = 21.2f), 0f)
    }

    @Test
    fun `the bar is the rows plus its fixed room, 60dp for the designed rows`() {
        val d = Density(1f)
        assertEquals(60.dp, chatTitleBarHeight(listOf(19f, 14f, 13f), d))
        assertEquals(60.dp + 6.dp, chatTitleBarHeight(listOf(21f, 16f, 15f), d))
    }
}
