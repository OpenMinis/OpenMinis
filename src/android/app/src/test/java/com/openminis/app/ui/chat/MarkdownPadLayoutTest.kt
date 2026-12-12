package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** [UI-261103-03] Reply text on a large tablet: a little smaller, lines and blocks further apart. */
class MarkdownPadLayoutTest {
    @Test
    fun `phones keep the phone setting, upright or on their side`() {
        assertEquals(MarkdownPadLayout.PHONE, markdownPadLayout(411, 891))
        assertEquals(MarkdownPadLayout.PHONE, markdownPadLayout(891, 411))
        assertEquals(MarkdownPadLayout.PHONE, markdownPadLayout(600, 960))
    }

    @Test
    fun `a matepad is a pad either way round`() {
        assertEquals(MarkdownPadLayout.PAD, markdownPadLayout(1297, 865))
        assertEquals(MarkdownPadLayout.PAD, markdownPadLayout(865, 1297))
    }

    @Test
    fun `on a pad the text is smaller and its lines further apart`() {
        val pad = MarkdownPadLayout.PAD
        assertTrue(pad.fontFactor < 1f)
        val font = 16f * pad.fontFactor
        val line = 24f * pad.fontFactor * pad.lineFactor
        assertTrue("line ${line / font} vs phone 1.5", line / font >= 1.75f)
        assertTrue("never a tighter line than the phone's 24sp", line >= 24f)
        assertTrue(pad.gapFactor > 1f)
        assertTrue(pad.listItemGap > MarkdownPadLayout.PHONE.listItemGap)
    }
}
