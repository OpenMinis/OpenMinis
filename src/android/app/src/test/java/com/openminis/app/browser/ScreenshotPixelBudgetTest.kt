package com.openminis.app.browser

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261114-22] A full-page screenshot's bitmap stays within 16 MP (64 MB):
 * first by drawing at a lower scale, down to one image pixel per CSS pixel,
 * then by cutting the height - and the result says which.
 */
class ScreenshotPixelBudgetTest {

    private val b = ScreenshotPixelBudget

    @Test
    fun `within the budget nothing changes`() {
        // 794 x 1123 CSS at 2.75: 2183 x 3088 = 6.7 MP.
        val p = b.plan(2183, 3088, 2.75f)
        assertEquals(1f, p.scale)
        assertEquals(2183 to 3088, p.bitmapWidth to p.bitmapHeight)
        assertEquals(3088, p.captureHeightPx)
        assertFalse(p.downsampled); assertFalse(p.truncated)
        assertTrue(b.notes(p, 2183, 3088, 2.75f).isEmpty())
    }

    @Test
    fun `the mail's page - 1440 wide, about 2600 tall, on a 2_75x phone - is drawn at a lower scale, whole`() {
        val w = 3960; val h = 7150 // 28.3 MP, 108 MB
        val p = b.plan(w, h, 2.75f)
        assertTrue(p.downsampled); assertFalse(p.truncated)
        assertEquals("the whole page", h, p.captureHeightPx)
        assertTrue(p.bitmapWidth.toLong() * p.bitmapHeight <= b.MAX_PIXELS)
        assertTrue("uses most of the budget", p.bitmapWidth.toLong() * p.bitmapHeight > b.MAX_PIXELS * 0.99)
        assertTrue("above one image pixel per CSS pixel", p.imageDensity(2.75f) > 1f)
        val notes = b.notes(p, w, h, 2.75f)
        assertEquals(1, notes.size)
        assertEquals(
            "Downsampled: true (rendered at 2.07x instead of the screen's 2.75x: " +
                "the full-size image would be 108MB, over the 16MP / 64MB pixel budget)",
            notes[0],
        )
    }

    @Test
    fun `a page too tall even at 1x is cut, and says where`() {
        // 1440 CSS wide, the old 32768 px height cap at 2.75x: 519 MB.
        val w = 3960; val h = 32768
        val p = b.plan(w, h, 2.75f)
        assertTrue(p.downsampled); assertTrue(p.truncated)
        assertEquals("one image pixel per CSS pixel", 1f, p.imageDensity(2.75f), 0.001f)
        assertEquals(1440, p.bitmapWidth)
        assertEquals(11111, p.bitmapHeight)
        assertTrue(p.bitmapWidth.toLong() * p.bitmapHeight <= b.MAX_PIXELS)
        assertEquals("11111 CSS px of the page", 30555, p.captureHeightPx)
        val notes = b.notes(p, w, h, 2.75f)
        assertTrue(notes[0].startsWith("Downsampled: true (rendered at 1x instead of the screen's 2.75x"))
        assertEquals(
            "Truncated: true (original height 32768px capped at 30555px by the 16MP / 64MB pixel budget; " +
                "scroll and capture again for the rest)",
            notes[1],
        )
    }

    @Test
    fun `a 1x screen cannot go lower - it is cut`() {
        val p = b.plan(4000, 8000, 1f)
        assertEquals(1f, p.scale)
        assertFalse(p.downsampled); assertTrue(p.truncated)
        assertEquals(4000 to 4000, p.bitmapWidth to p.bitmapHeight)
        assertEquals(4000, p.captureHeightPx)
    }

    @Test
    fun `only the full-page capture goes through the budget`() {
        val src = ProductionSources.read("browser/BrowserUseManager.kt")
        val shot = src.substringAfter("private suspend fun screenshot(fullPage: Boolean = false): BrowserActionResult {")
            .substringBefore("/** Collect viewport + page metadata for screenshot results.")
        assertEquals(1, Regex("""ScreenshotPixelBudget\.plan\(""").findAll(shot).count())
        val fullPageBlock = shot.substringAfter("if (fullPage) {").substringBefore("val bitmap = try {")
        assertTrue(fullPageBlock.contains("ScreenshotPixelBudget.plan("))
        // The viewport capture keeps the GPU path and the screen's scale.
        assertTrue(shot.contains("captureWebViewBitmap(gpu = !didStretch, scale = budget?.scale ?: 1f)"))
        // The bitmap is created at the planned scale, and the draw is scaled to match.
        val capture = src.substringAfter("private suspend fun captureWebViewBitmap(").substringBefore("private fun saveBitmapToFile(")
        assertTrue(capture.contains("canvas.scale(scale, scale)"))
        // The old cap's own line is still reported.
        assertTrue(src.contains("Truncated: true (capped at \${MAX_FULL_PAGE_HEIGHT_PX}px)"))
    }
}
