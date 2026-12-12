package com.openminis.app.ui.chat

import androidx.compose.ui.unit.dp
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** [PAR-261101-20] When the last line runs down beside a trailing thumbnail. */
class PreviewTuckRuleTest {

    private fun next(tucked: Boolean, room: Float?, streaming: Boolean = false, since: Long = 60_000, unmeasured: Long = 0) =
        PreviewTuckRule.next(tucked, room, streaming, since, unmeasured)

    @Test fun aFinishedLineTucksFrom12AndLeavesBelow8() {
        assertTrue(next(false, 12f))
        assertFalse(next(false, 11.9f))
        assertTrue(next(true, 8f))
        assertFalse(next(true, 7.9f))
    }

    @Test fun aStreamingLineNeedsMoreRoomAndLeavesBeforeItArrives() {
        assertTrue(next(false, 48f, streaming = true))
        assertFalse(next(false, 47f, streaming = true))
        assertTrue(next(true, 36f, streaming = true))
        assertFalse(next(true, 35f, streaming = true))
    }

    @Test fun whileStreamingItWaitsAfterLeaving() {
        assertFalse(next(false, 100f, streaming = true, since = 1_499))
        assertTrue(next(false, 100f, streaming = true, since = 1_500))
    }

    @Test fun aFinishedLineDoesNotWait() {
        assertTrue(next(false, 100f, since = 0))
    }

    @Test fun anUnmeasuredTailKeepsTheTuckBrieflyThenLetsGo() {
        assertTrue(next(true, null, unmeasured = 299))
        assertFalse(next(true, null, unmeasured = 300))
        assertFalse(next(false, null))
    }

    @Test fun capsulesEndShortOfTheThumbnailWithAFloor() {
        assertEquals(260.dp, PreviewTuckRule.capsuleCap(300.dp))
        assertEquals(96.dp, PreviewTuckRule.capsuleCap(100.dp))
    }

    @Test fun everyToolRowCanEndTheListBesideTheThumbnail() {
        val root = "src/main/java/com/openminis/app/ui/chat"
        for (file in listOf("ToolGroupRow.kt", "ChatAssistantMessageUI.kt")) {
            val source = java.io.File("$root/$file").readText()
            assertTrue(file, source.contains(".toolCapsuleCap()"))
            assertTrue(file, source.contains(".previewTuckTail()"))
        }
    }

    // [UI-261101-10] A wide line above the last one does not stop the tuck:
    // the text moves down by the rise less the gap above the bar, 19dp of it
    // sits beside the thumbnail, and a 20dp line is past that.
    @Test fun `only the lines that end up beside the thumbnail count`() {
        val d = 2.625f
        val line = 20f * d
        val beside = 19f * d
        val lines = listOf(1000f to 980f, 1000f + line to 960f, 1000f + 2 * line to 700f)
        assertEquals(700f, PreviewTuckRule.tailRight(lines, beside))
        // Smaller text: the line above reaches the thumbnail, so it counts.
        assertEquals(900f, PreviewTuckRule.tailRight(listOf(100f to 900f, 100f + 15f * d to 300f), beside))
        assertEquals(300f, PreviewTuckRule.tailRight(listOf(100f to 300f), beside))
        assertEquals(null, PreviewTuckRule.tailRight(emptyList(), beside))
    }

    @Test fun `the tail is the last row with height, not a hidden usage row`() {
        val text = FlatChatItem.AssistantHeader("a")
        val usage = FlatChatItem.AssistantUsage("a", com.openminis.app.ui.chat.ChatTokenUsage(1, 1, 0, 0, 1), null)
        assertEquals(text, PreviewTuckRule.tailItem(listOf(text, usage)) { false })
        assertEquals(usage, PreviewTuckRule.tailItem(listOf(text, usage)) { true })
        assertEquals(null, PreviewTuckRule.tailItem(emptyList()) { false })
    }

    @Test fun `a full-width stop counts by its ink, and a latin end by its box`() {
        assertEquals(21f, PreviewTuckRule.blankAfter('\u3002', 42f))
        assertEquals(21f, PreviewTuckRule.blankAfter('\u300D', 42f))
        assertEquals(0f, PreviewTuckRule.blankAfter('K', 42f))
        assertEquals(0f, PreviewTuckRule.blankAfter('\u4E2D', 42f))
    }

    @Test fun `a line 13dp clear of the thumbnail tucks and stays until 8dp`() {
        assertTrue(next(tucked = false, room = 13f))
        assertFalse(next(tucked = false, room = 11f))
        assertTrue(next(tucked = true, room = 9f))
        assertFalse(next(tucked = true, room = 7f))
    }

    @Test fun `scrolling the tail away keeps the tuck, a tail that cannot be measured does not`() {
        val away = { PreviewTuckRule.next(true, null, true, 60_000, 60_000, tailOffScreen = true) }
        assertTrue(away())
        assertFalse(PreviewTuckRule.next(false, null, true, 60_000, 60_000, tailOffScreen = true))
        assertFalse(PreviewTuckRule.next(true, null, true, 60_000, 60_000, tailOffScreen = false))
    }

    @Test fun `a capsule at its cap has room to tuck by the static rule`() {
        assertEquals(41f, 300f - (PreviewTuckRule.capsuleCap(300.dp).value + 0f) + 1f)
        assertTrue(next(tucked = false, room = 41f, streaming = false))
        assertFalse(next(tucked = false, room = 41f, streaming = true))
    }

    // Resume sat under the thumbnail on a Pixel 6: these rows are not flat items.
    @Test fun `rows below the reply take the tuck back`() {
        val screen = com.openminis.app.ProductionSources.read("ui/chat/ChatScreen.kt")
        assertTrue(screen.contains("val rowBelowReply = canResume || compactProgress != null"))
        assertTrue(screen.contains("toolPreviewTrailing && !rowBelowReply"))
    }
}
