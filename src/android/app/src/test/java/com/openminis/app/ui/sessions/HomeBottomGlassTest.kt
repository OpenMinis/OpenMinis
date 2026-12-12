package com.openminis.app.ui.sessions

import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class HomeBottomGlassTest {

    // Color stores alpha in 8 bits.
    private val ALPHA_STEP = 1f / 255f + 1e-4f

    private val fade = HOME_BOTTOM_FADE.value
    private val gestureBar = 24f

    private fun stops(nav: Float = gestureBar, bar: Float = 0.55f, edge: Float = 0.72f) =
        homeBottomGlassStops(fade, nav, Color.White, bar, edge)

    @Test
    fun `the last row keeps its old clearance above the navigation bar`() {
        assertEquals(120.dp, homeListBottomPadding(96.dp, 24.dp))
        assertEquals(144.dp, homeListBottomPadding(96.dp, 48.dp))
        // Landscape / side navigation: no bottom inset, padding as before.
        assertEquals(96.dp, homeListBottomPadding(96.dp, 0.dp))
        assertEquals(96.dp, homeListBottomPadding(96.dp, (-3).dp))
    }

    @Test
    fun `the fade starts clear and ends at the edge tint`() {
        val all = stops()
        assertEquals(0f, all.first().first, 0f)
        assertEquals(0f, all.first().second.alpha, 0f)
        assertEquals(1f, all.last().first, 0f)
        assertEquals(0.72f, all.last().second.alpha, ALPHA_STEP)
    }

    @Test
    fun `the navigation bar starts at the bar tint`() {
        val all = stops()
        val barStart = fade / (fade + gestureBar)
        val atBar = all.first { it.first >= barStart - 1e-5f }
        assertEquals(barStart, atBar.first, 1e-5f)
        assertEquals(0.55f, atBar.second.alpha, ALPHA_STEP)
    }

    @Test
    fun `positions and alpha only rise, so no band shows`() {
        for (nav in listOf(0f, 24f, 48f)) {
            for ((bar, edge) in listOf(0.55f to 0.72f, 0.86f to 0.94f)) {
                stops(nav, bar, edge).toList().zipWithNext().forEach { (a, b) ->
                    assertTrue("positions at nav=$nav", a.first < b.first)
                    assertTrue("alpha at nav=$nav", a.second.alpha <= b.second.alpha + 1e-6f)
                }
            }
        }
    }

    @Test
    fun `without a navigation bar the curve alone reaches the bottom`() {
        val all = stops(nav = 0f)
        assertEquals(1f, all.last().first, 1e-6f)
        assertEquals(0.55f, all.last().second.alpha, ALPHA_STEP)
    }

    @Test
    fun `the fallback is denser than the glass, which has blur doing part of the work`() {
        assertTrue(HOME_BOTTOM_TINT_PLAIN > HOME_BOTTOM_TINT_OVER_BLUR)
        assertTrue(HOME_BOTTOM_EDGE_TINT_PLAIN > HOME_BOTTOM_EDGE_TINT_OVER_BLUR)
    }

    @Test
    fun `blur bands grow heavier toward the edge and stay inside the fade`() {
        HOME_BOTTOM_BLUR_BANDS.forEach {
            assertTrue(it.startAt in 0f..1f && it.solidAt in it.startAt..1f)
        }
        HOME_BOTTOM_BLUR_BANDS.zipWithNext().forEach { (a, b) ->
            assertTrue(a.radius < b.radius)
            assertTrue(a.startAt <= b.startAt)
        }
    }
}
