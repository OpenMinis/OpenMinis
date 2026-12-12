package com.openminis.app.ui.chat

import androidx.compose.ui.unit.dp
import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261116-06] "Show full thinking" was an 11 sp link about 23 dp tall
 * right under the header row that folds the block; it is now the whole hint
 * line, at least 48 dp tall (iOS FIX-261116-05).
 */
class ThinkingFullEntryTest {

    @Test
    fun `the target is a full touch target and the label stands clear of the header`() {
        assertEquals(48.dp, ThinkingFullEntry.MIN_HEIGHT)
        // Before: the label itself was the target, with 6 dp between it and the header row.
        val before = ThinkingFullEntry.BODY_TOP_GAP
        val now = ThinkingFullEntry.clearanceAboveLabel
        assertEquals(6.dp, before)
        assertEquals(18.5.dp, now)
        assertTrue("a tap 12 dp too high still lands on the entry", now - before >= 12.dp)
        assertTrue(ThinkingFullEntry.MIN_HEIGHT >= ThinkingFullEntry.LABEL_HEIGHT * 2)
    }

    @Test
    fun `the entry is offered for a finished block that shows only its tail, never while it streams`() {
        assertEquals(8000, ThinkingFullEntry.WINDOW_CHARS)
        assertEquals(100_000, ThinkingFullEntry.HARD_CAP_CHARS)
        // Short: no hint, no entry.
        assertFalse(ThinkingFullEntry.hintShown(8000))
        assertFalse(ThinkingFullEntry.inlineEntryShown(8000, isStreaming = false))
        // A tail is shown: the hint always, the entry once finished.
        assertTrue(ThinkingFullEntry.hintShown(8001))
        assertFalse(ThinkingFullEntry.inlineEntryShown(8001, isStreaming = true))
        assertTrue(ThinkingFullEntry.inlineEntryShown(8001, isStreaming = false))
        assertTrue(ThinkingFullEntry.inlineEntryShown(100_000, isStreaming = false))
        // Over the hard cap nothing is inline: the header opens the viewer, once finished.
        assertFalse(ThinkingFullEntry.hintShown(100_001))
        assertFalse(ThinkingFullEntry.inlineEntryShown(100_001, isStreaming = false))
        assertTrue(ThinkingFullEntry.headerOpensViewer(100_001, isStreaming = false))
        assertFalse(ThinkingFullEntry.headerOpensViewer(100_001, isStreaming = true))
        assertFalse(ThinkingFullEntry.headerOpensViewer(100_000, isStreaming = false))
    }

    @Test
    fun `the block draws the line as one button and keeps its other rules`() {
        val block = ProductionSources.read("ui/chat/ChatAssistantMessageUI.kt")
            .substringAfter("internal fun ThinkingBlock(").substringBefore("internal object ThinkingFullEntry")
        // The limits and the streaming rule are the ones the object names.
        assertTrue(block.contains("val thinkingWindowSize = ThinkingFullEntry.WINDOW_CHARS"))
        assertTrue(block.contains("val thinkingHardCap = ThinkingFullEntry.HARD_CAP_CHARS"))
        assertTrue(block.contains("val canOpenFull = !isStreaming"))
        assertTrue(block.contains("val isTruncated = charCount > thinkingWindowSize"))
        assertTrue(block.contains("AnimatedVisibility(visible = expanded && !overHardCap)"))
        // The line is the target: full width, 48 dp, a button, only when the viewer can open.
        val line = block.substringAfter("if (isTruncated) {").substringBefore("Text(\n                    text = displayContent,")
        assertTrue(line.contains("modifier = if (!canOpenFull) Modifier else Modifier"))
        assertTrue(line.contains(".fillMaxWidth()"))
        assertTrue(line.contains(".heightIn(min = ThinkingFullEntry.MIN_HEIGHT)"))
        assertTrue(line.contains("role = androidx.compose.ui.semantics.Role.Button"))
        assertTrue(line.contains("onClickLabel = showFullLabel"))
        assertTrue(line.contains("showFullContent = true"))
        assertTrue("the tap is logged, with the block and its length only", line.contains("\"[ThinkingFull] entry tapped block=\${block.id} chars=\$charCount\""))
        // One target, not two: the link has no tap of its own any more.
        assertEquals(1, Regex("\\.clickable\\(").findAll(line).count())
        assertFalse(line.contains(".clickable { showFullContent = true }"))
        // The text is as it was.
        assertEquals(2, Regex("fontSize = 11\\.sp").findAll(line).count())
        assertTrue(line.contains("if (canOpenFull) {"))
        // The body still starts 6 dp under the header (BODY_TOP_GAP).
        assertTrue(block.contains(".padding(top = 6.dp)\n                    .heightIn(max = 300.dp)"))
    }
}
