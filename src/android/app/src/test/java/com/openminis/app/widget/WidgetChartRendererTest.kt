package com.openminis.app.widget

import android.graphics.Color
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/** [FEAT-WIDGET-V1.5-ANDROID] The usage widget's bars and progress bar, pixel by pixel. */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
@Config(sdk = [34])
class WidgetChartRendererTest {

    private val accent = Color.rgb(0x52, 0x8A, 0xD2)

    @Test
    fun `today's bar is opaque and the other days are at 40 percent`() {
        val bmp = WidgetChartRenderer.bars(listOf(10, 10, 10, 10, 10, 10, 10), 700, 100, accent)
        val y = 50
        val past = bmp.getPixel(40, y)
        val todayPx = bmp.getPixel(660, y)
        assertEquals(255, Color.alpha(todayPx))
        assertTrue("past day alpha ${Color.alpha(past)}", Color.alpha(past) in 95..110)
    }

    @Test
    fun `the tallest day fills the height and an empty day keeps a stub`() {
        val bmp = WidgetChartRenderer.bars(listOf(0, 0, 0, 0, 0, 0, 100), 700, 100, accent)
        assertTrue("today reaches the top", Color.alpha(bmp.getPixel(660, 3)) > 0)
        assertEquals("an empty day is empty near the top", 0, Color.alpha(bmp.getPixel(40, 20)))
        assertTrue("but has a stub at the bottom", Color.alpha(bmp.getPixel(40, 98)) > 0)
    }

    @Test
    fun `all zero days draw seven stubs and do not divide by zero`() {
        val bmp = WidgetChartRenderer.bars(List(7) { 0L }, 700, 100, accent)
        assertTrue(Color.alpha(bmp.getPixel(660, 98)) > 0)
        assertEquals(0, Color.alpha(bmp.getPixel(660, 50)))
    }

    @Test
    fun `the progress fill covers its share of the track`() {
        val track = Color.rgb(200, 200, 200)
        val fill = Color.rgb(0xF9, 0xAB, 0x00)
        val bmp = WidgetChartRenderer.progress(0.5, 400, 20, track, fill)
        assertEquals(fill, bmp.getPixel(100, 10))
        assertEquals(track, bmp.getPixel(300, 10))
    }

    @Test
    fun `nothing used is the bare track and more than everything is a full bar`() {
        val track = Color.rgb(200, 200, 200)
        val fill = Color.RED
        assertEquals(track, WidgetChartRenderer.progress(0.0, 400, 20, track, fill).getPixel(20, 10))
        assertEquals(fill, WidgetChartRenderer.progress(1.7, 400, 20, track, fill).getPixel(380, 10))
    }
}
