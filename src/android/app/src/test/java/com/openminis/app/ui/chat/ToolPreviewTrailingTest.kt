package com.openminis.app.ui.chat

import androidx.compose.ui.unit.dp
import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261101-09] The tool status bar's thumbnail can move to the trailing
 * side, swapping places with the pager, by a drag or its long-press menu
 * (iOS 2942cec42). Directions are physical, and flip in right-to-left.
 */
class ToolPreviewTrailingTest {

    @Test
    fun `the other side is on the screen's right or left`() {
        assertEquals(1, ToolPreviewDrag.towardsOtherSide(trailing = false, rtl = false))
        assertEquals(-1, ToolPreviewDrag.towardsOtherSide(trailing = true, rtl = false))
        assertEquals(-1, ToolPreviewDrag.towardsOtherSide(trailing = false, rtl = true))
        assertEquals(1, ToolPreviewDrag.towardsOtherSide(trailing = true, rtl = true))
    }

    @Test
    fun `it moves past 80 dp and not before`() {
        assertFalse(ToolPreviewDrag.moves(80.dp))
        assertTrue(ToolPreviewDrag.moves(81.dp))
        assertFalse(ToolPreviewDrag.moves((-200).dp))
    }

    @Test
    fun `16 dp of give the wrong way, free the right way`() {
        assertEquals(-16f, ToolPreviewDrag.clamp(-50f, 1, 16f))
        assertEquals(300f, ToolPreviewDrag.clamp(300f, 1, 16f))
        assertEquals(16f, ToolPreviewDrag.clamp(50f, -1, 16f))
        assertEquals(-300f, ToolPreviewDrag.clamp(-300f, -1, 16f))
    }

    @Test
    fun `it is off by default, registered, and the pager swaps sides`() {
        val config = ProductionSources.read("config/ConfigBuiltins.kt")
        val entry = config.substringAfter("path = \"chat.toolPreviewTrailing\"").substringBefore("r.register")
        assertTrue(entry.contains("KEY_TOOL_PREVIEW_TRAILING") && entry.contains("defaultValue = false"))
        val bar = ProductionSources.read("ui/chat/ChatComposerWidgets.kt")
        assertTrue(bar.contains("if (!previewTrailing) Pager()"))
        assertTrue(bar.contains("val previewTrailing = LocalToolPreviewTrailing.current && previewEnabled"))
        assertTrue(ProductionSources.read("ui/chat/ChatScreen.kt").contains("LocalToolPreviewTrailing provides toolPreviewTrailing"))
    }
}
