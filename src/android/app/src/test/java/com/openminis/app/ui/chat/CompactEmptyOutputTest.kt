package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261208-02, OpenMinis/OpenMinis#644] A compaction whose model returned
 * no text used to end on a bare "Compaction produced no output — try again
 * later": no reason, no split retry, no Retry offer. It now fails the way iOS
 * does ("LLM returned empty summary"): the segment throws, the splitter tries
 * smaller halves, and the final error says why it was empty.
 */
class CompactEmptyOutputTest {

    @Test fun `an empty summary is split and retried like any unclassified failure`() {
        assertTrue(ChatViewModel.shouldSplitOnError(ChatViewModel.Companion.CompactEmptyOutputException("x")))
    }

    @Test fun `the reason names the stop reason and reasoning-only output`() {
        assertEquals(
            "the model returned no summary text (stop reason: length, only 31000 characters of reasoning)",
            ChatViewModel.compactEmptyOutputReason("length", 31_000, 420),
        )
        assertEquals(
            "the model returned no summary text (stop reason: none, empty stream)",
            ChatViewModel.compactEmptyOutputReason(null, 0, 0),
        )
    }

    @Test fun `the summary call throws on blank text instead of returning it`() {
        val src = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val fn = src.substringAfter("private suspend fun generateCompactSummary(conversationText: String): String {")
            .substringBefore("\n    private fun ")
        assertTrue(fn.contains("if (textBuf.isBlank())"))
        assertTrue(fn.contains("throw CompactEmptyOutputException("))
    }
}
