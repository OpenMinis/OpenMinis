package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [FIX-261118-04] The tool bar's "current/total" counter stays on one line:
 * full size up to three digits a side, a smaller font past that, never a
 * second line, and a slot that depends on the total only.
 */
class ToolPagerCounterTest {
    private val rules = ToolPagerCounterRules

    /** Monospace: every character as wide as the next. */
    private fun width(text: String, charWidth: Float = 6.6f) = text.length * charWidth

    @Test
    fun `up to three digits a side keeps the font size`() {
        val cap = width(rules.CAP_SAMPLE)
        assertEquals("000/000", rules.CAP_SAMPLE)
        for (total in listOf(2, 12, 100, 319, 999)) {
            assertEquals("total=$total", 1f, rules.scale(width(rules.widest(total)), cap), 0f)
        }
    }

    @Test
    fun `a longer counter shrinks to the cap instead of wrapping`() {
        val cap = width(rules.CAP_SAMPLE)
        // "1070/1070" is 9 characters, "10000/10000" 11.
        for ((total, chars) in listOf(1070 to 9, 9999 to 9, 10_000 to 11)) {
            val natural = width(rules.widest(total))
            assertEquals("total=$total", 7f / chars, rules.scale(natural, cap), 0.0001f)
            assertEquals("total=$total", cap, rules.slotWidth(natural, cap), 0.01f)
        }
    }

    @Test
    fun `the font never goes under the minimum, the slot grows instead`() {
        val cap = width(rules.CAP_SAMPLE)
        val natural = width(rules.widest(1_234_567))    // 15 characters: 7/15 < 0.6
        assertEquals(rules.MIN_SCALE, rules.scale(natural, cap), 0f)
        assertTrue(rules.slotWidth(natural, cap) > cap)
        assertEquals(natural * rules.MIN_SCALE, rules.slotWidth(natural, cap), 0.01f)
    }

    @Test
    fun `the slot depends on the total, not on the page shown`() {
        assertEquals("1070/1070", rules.widest(1070))
        // Nothing of the current index goes into the measured text.
        val src = source("ToolPagerCounter.kt")
        assertTrue(src.contains("val widest = ToolPagerCounterRules.widest(total)"))
        assertTrue(src.contains("remember(widest, density.density, density.fontScale)"))
    }

    @Test
    fun `degenerate widths leave the size alone`() {
        assertEquals(1f, rules.scale(0f, 60f), 0f)
        assertEquals(1f, rules.scale(80f, 0f), 0f)
    }

    @Test
    fun `the counter is one unwrapped line of monospace digits`() {
        val src = source("ToolPagerCounter.kt")
        assertTrue(src.contains("maxLines = 1"))
        assertTrue(src.contains("softWrap = false"))
        assertTrue(src.contains("fontFamily = FontFamily.Monospace"))
        assertEquals(0.6f, rules.MIN_SCALE, 0f)
        assertEquals(11f, rules.BASE_SP, 0f)
    }

    @Test
    fun `the bar uses the counter and keeps the title on the remaining width`() {
        val bar = source("ChatComposerWidgets.kt").substringAfter("internal fun FloatingToolStatusBar(")
        val pager = bar.substringAfter("fun Pager()").substringBefore("\n    Box(")
        assertTrue(pager.contains("ToolPagerCounter("))
        assertFalse("the counter is not a bare Text any more", pager.contains("\"\${currentIndex + 1}/\${toolBlocks.size}\""))
        assertTrue("screen readers still hear what it counts", pager.contains("contentDescription = positionLabel"))
        assertTrue(bar.contains("Box(modifier = Modifier.weight(1f))"))
        assertTrue(bar.contains("overflow = TextOverflow.Ellipsis"))
    }

    @Test
    fun `the chevrons have a touch target wider than the glyph, the glyph where it was`() {
        val bar = source("ChatComposerWidgets.kt")
        val pager = bar.substringAfter("fun Pager()").substringBefore("\n    Box(")
        assertEquals(2, pager.split(".size(width = FloatingToolBarMetrics.PAGER_TOUCH_WIDTH, height = barHeight)").size - 1)
        assertEquals(2, pager.split("modifier = Modifier.size(18.dp),").size - 1)
        assertTrue(bar.contains("val PAGER_TOUCH_WIDTH = 28.dp") && bar.contains("val PAGER_TOUCH_AIR = 5.dp"))
        // (28 - 18) / 2 of air each side; the bar's padding gives it back on the pager's side.
        assertTrue(bar.contains("previewTrailing -> 12.dp - pagerAir"))
        assertTrue(bar.contains("val barEndPadding = if (previewTrailing) thumbnailRoom else 12.dp - pagerAir"))
    }

    private fun source(name: String): String {
        val rel = "src/main/java/com/openminis/app/ui/chat/$name"
        val file = File(System.getProperty("user.dir"), rel).takeIf { it.isFile }
            ?: File(System.getProperty("user.dir"), "app/$rel")
        return file.readText()
    }
}
