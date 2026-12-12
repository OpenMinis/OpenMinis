package com.openminis.app.ui.chat.voice

import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/** [PAR-261101-08] Final form of iOS FIX-261025-25 and FIX-261027-04. */
class VoiceTranscriptSizingTest {

    @Test
    fun `the panel is capped to what is visible above the keyboard`() {
        assertEquals("no keyboard: 60% of the screen", 480f, VoiceTranscriptSizing.maxPanel(800.dp, 0.dp).value, 0.01f)
        assertEquals("keyboard up: 85% of the rest, less the composer row", 199f, VoiceTranscriptSizing.maxPanel(800.dp, 500.dp).value, 0.01f)
        assertEquals(0f, VoiceTranscriptSizing.maxPanel(800.dp, 900.dp).value, 0.01f)
    }

    @Test
    fun `editing shows at least three lines, displaying shares the panel`() {
        assertEquals(152.dp, VoiceTranscriptSizing.bandMax(200.dp, 168.dp, editing = true))
        assertEquals("a very short page still gets three lines", 72.dp, VoiceTranscriptSizing.bandMax(60.dp, 168.dp, editing = true))
        assertEquals(312.dp, VoiceTranscriptSizing.bandMax(480.dp, 168.dp, editing = false))
        assertEquals(44.dp, VoiceTranscriptSizing.bandMax(100.dp, 168.dp, editing = false))
    }

    private val heights = listOf(300, 240, 180)

    @Test
    fun `a step is taken only on overflow`() {
        assertEquals(0, VoiceTranscriptSizing.nextStep(0, false, heights, 400, false))
        assertEquals(1, VoiceTranscriptSizing.nextStep(0, false, heights, 250, false))
        assertEquals(2, VoiceTranscriptSizing.nextStep(0, false, heights, 200, false))
    }

    @Test
    fun `at the floor it stays there and the band scrolls`() {
        assertEquals(2, VoiceTranscriptSizing.nextStep(0, false, heights, 100, false))
    }

    @Test
    fun `steps only go down while one transcript lasts`() {
        assertEquals(2, VoiceTranscriptSizing.nextStep(2, false, listOf(100, 90, 80), 400, false))
    }

    @Test
    fun `clearing starts over, and a grown band takes the largest that fits`() {
        assertEquals(0, VoiceTranscriptSizing.nextStep(2, true, heights, 100, false))
        assertEquals(1, VoiceTranscriptSizing.nextStep(2, false, heights, 250, true))
    }

    @Test
    fun `an editing panel drops the mic and the model chip`() {
        val src = com.openminis.app.ProductionSources.read("ui/chat/voice/InlineVoiceInputPanel.kt")
        val expanded = src.substringAfter("private fun ExpandedContent(").substringBefore("// ── Compact layout")
        assertTrue(expanded.indexOf("if (!isEditing) {") in 0 until expanded.indexOf("MicCircleButton("))
    }
}

/** [PAR-261114-01] The panel's own drag: down collapses, up expands, on release. */
class VoicePanelDragTest {
    @org.junit.Test
    fun `the expanded panel takes a drag down and leaves one up to swipe-to-send`() {
        org.junit.Assert.assertTrue(VoicePanelDrag.claims(expanded = true, dy = 30f))
        org.junit.Assert.assertFalse(VoicePanelDrag.claims(expanded = true, dy = -30f))
    }

    @org.junit.Test
    fun `the compact panel takes a drag up and ignores one down`() {
        org.junit.Assert.assertTrue(VoicePanelDrag.claims(expanded = false, dy = -30f))
        org.junit.Assert.assertFalse(VoicePanelDrag.claims(expanded = false, dy = 30f))
    }

    @org.junit.Test
    fun `a release past the threshold collapses or expands`() {
        org.junit.Assert.assertEquals(false, VoicePanelDrag.release(expanded = true, totalDy = 60f, thresholdPx = 50f))
        org.junit.Assert.assertEquals(true, VoicePanelDrag.release(expanded = false, totalDy = -60f, thresholdPx = 50f))
    }

    @org.junit.Test
    fun `a short drag or one that came back changes nothing`() {
        org.junit.Assert.assertNull(VoicePanelDrag.release(expanded = true, totalDy = 50f, thresholdPx = 50f))
        org.junit.Assert.assertNull(VoicePanelDrag.release(expanded = true, totalDy = -80f, thresholdPx = 50f))
        org.junit.Assert.assertNull(VoicePanelDrag.release(expanded = false, totalDy = -20f, thresholdPx = 50f))
        org.junit.Assert.assertNull(VoicePanelDrag.release(expanded = false, totalDy = 80f, thresholdPx = 50f))
    }
}
