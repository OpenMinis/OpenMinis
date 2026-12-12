package com.openminis.app.ui.chat

import androidx.compose.ui.graphics.Color
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ChatTopBarScrimTest {

    private val bar = 104f
    private val fade = 0f
    private val stops = chatTopBarScrimStops(bar, fade, Color.White)

    @Test
    fun `the fade starts nearly solid and ends at 42 percent`() {
        assertEquals(0f, stops.first().first, 0f)
        assertTrue(stops.first().second.alpha >= 0.95f)
        assertEquals(1f, stops.last().first, 1e-4f)
        assertEquals(0.42f, stops.last().second.alpha, 0.005f)
    }

    @Test
    fun `positions rise and alpha only falls, so no band appears`() {
        stops.toList().zipWithNext().forEach { (a, b) ->
            assertTrue(a.first < b.first)
            assertTrue(a.second.alpha >= b.second.alpha)
        }
    }

    @Test
    fun `the bar's edge is already close to the end alpha at any bar height`() {
        for (height in listOf(104f, 108f, 120f, 140f)) {
            val all = chatTopBarScrimStops(height, fade, Color.White)
            val edge = height / (height + fade)
            val after = all.first { it.first >= edge }
            val before = all.last { it.first < edge }
            val mix = (edge - before.first) / (after.first - before.first)
            val alpha = before.second.alpha + (after.second.alpha - before.second.alpha) * mix
            assertEquals(0.42f, alpha, 0.03f)
        }
    }

    /** The scrim's alpha at [y] dp down a bar [height] dp tall, as the gradient draws it. */
    private fun alphaAt(all: Array<Pair<Float, Color>>, height: Float, y: Float): Float {
        val pos = y / height
        val after = all.firstOrNull { it.first >= pos } ?: return all.last().second.alpha
        val before = all.lastOrNull { it.first < pos } ?: return after.second.alpha
        val mix = (pos - before.first) / (after.first - before.first)
        return before.second.alpha + (after.second.alpha - before.second.alpha) * mix
    }

    // [UI-261108-11] The bar's lowest strip ended at 0.2 tint: black text
    // passing under it read as a dark smudge. Every glass level, light and
    // dark, keeps at least its end alpha, and never less than 0.28, over the
    // bottom 8dp, and stays at or under 0.4 there: thicker, not solid.
    @Test
    fun `the bar's bottom 8dp keep an alpha floor at every glass level`() {
        for (level in listOf(GlassLevel.SUBTLE, GlassLevel.STANDARD, GlassLevel.STRONG)) {
            for (dark in listOf(false, true)) {
                val p = glassParams(level, dark)
                assertTrue("$level end ${p.scrimEndAlpha}", p.scrimEndAlpha in 0.38f..0.46f)
                for (height in listOf(104f, 108f, 120f, 140f)) {
                    val all = chatTopBarScrimStops(height, fade, Color.White, p.scrimMaxAlpha, p.scrimEndAlpha)
                    // Color keeps alpha in 8 bits: allow one step below the end value.
                    var y = height - 8f
                    while (y <= height) {
                        val a = alphaAt(all, height, y)
                        assertTrue("$level dark=$dark h=$height y=$y alpha=$a", a >= p.scrimEndAlpha - 1f / 255f)
                        assertTrue("$level dark=$dark h=$height y=$y alpha=$a", a <= 0.54f)
                        y += 0.5f
                    }
                }
            }
        }
    }

    @Test
    fun `strong shows the most through its tint, so its edge is the thickest`() {
        val strong = glassParams(GlassLevel.STRONG, false).scrimEndAlpha
        val standard = glassParams(GlassLevel.STANDARD, false).scrimEndAlpha
        val subtle = glassParams(GlassLevel.SUBTLE, false).scrimEndAlpha
        assertTrue(strong > standard && standard > subtle)
    }

    @Test
    fun `text behind the title's upper rows stays faint`() {
        val curveStart = bar * 0.7f / (bar + fade)
        stops.filter { it.first <= curveStart }.forEach { assertTrue(it.second.alpha >= 0.95f) }
    }

    @Test
    fun `blur layers run heavy to light down the bar and all end by the fade's end`() {
        val bands = CHAT_BACKDROP_BANDS.sortedByDescending { it.radius.value }
        bands.zipWithNext().forEach { (heavy, light) ->
            assertTrue(heavy.solidTo < light.solidTo)
            assertTrue(heavy.clearAt < light.clearAt)
        }
        bands.forEach { assertTrue(it.solidTo <= it.clearAt) }
    }

    @Test
    fun `over the blur the tint is lighter but its curve is the same`() {
        val light = chatTopBarScrimStops(bar, fade, Color.White, maxAlpha = 0.72f)
        assertEquals(0.72f, light.first().second.alpha, 0.005f)
        assertEquals(stops.size, light.size)
        assertEquals(0.42f, light.last().second.alpha, 0.005f)
    }

    @Test
    fun `an empty bar gives a clear scrim instead of dividing by zero`() {
        val empty = chatTopBarScrimStops(0f, 0f, Color.White)
        assertEquals(1, empty.size)
        assertEquals(0f, empty[0].second.alpha, 0f)
    }

    // [FIX-261103-03] Opening a chat starts the fade at 0: a solid bar fading in
    // showed the reply under it first.
    @Test
    fun `with the glass off the bar is opaque from the first frame and only the hairline fades`() {
        for (shown in listOf(0f, 0.3f, 1f)) {
            val (body, edge) = chatTopBarScrimAlphas(glassy = false, shown = shown)
            assertEquals(1f, body, 0f)
            assertEquals(shown, edge, 0f)
        }
    }

    @Test
    fun `with glass the whole bar still fades together`() {
        for (shown in listOf(0f, 0.3f, 1f)) {
            assertEquals(shown to shown, chatTopBarScrimAlphas(glassy = true, shown = shown))
        }
    }

    // [FIX-261103-04] An empty list (a chat still loading) said "nothing
    // behind": the bar went clear and faded back in over the reply.
    @Test
    fun `an empty list says nothing about what is behind the bar`() {
        assertEquals(null, chatTopBarContentBehind(itemCount = 0, canScroll = false))
        assertEquals(null, chatTopBarContentBehind(itemCount = 0, canScroll = true))
        assertEquals(false, chatTopBarContentBehind(itemCount = 3, canScroll = false))
        assertEquals(true, chatTopBarContentBehind(itemCount = 3, canScroll = true))
    }
}
