package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261027-02] A Stop commits only the interrupted turn's text, so the
 * bubble's earlier, already-committed text is not saved a second time.
 */
class InterruptedTurnTextTest {

    private val reply = "Got it wrong, my fault. Rolling those two back now."

    private fun text(id: String, s: String) = AssistantBlock(id = id, kind = "text", content = s)
    private fun tool(id: String) = AssistantBlock(id = id, kind = "tool_use", toolStatus = ToolBlockStatus.SUCCESS)
    private fun thinking(id: String) = AssistantBlock(id = id, kind = "thinking", content = "...")

    /** The field report's bubble: text + 3 tools, a tools-only turn, then Stop while thinking. */
    private val fieldBubble = listOf(
        thinking("thinking_0"), text("text_0_1", reply), tool("a"), tool("b"), tool("c"),
        thinking("thinking_1"), tool("d"), tool("e"),
        thinking("thinking_2"),
    )

    @Test
    fun `a stop while a later turn thinks commits nothing`() {
        // The loop committed turns 0 and 1; turn 2 started at index 8.
        assertEquals("", InterruptedTurnText.uncommitted(reply, fieldBubble, from = 8))
        // The old code committed content + every text block: the reply twice.
        val old = (listOf(reply) + fieldBubble.filter { it.kind == "text" }.map { it.content }).joinToString("\n")
        assertEquals("$reply\n$reply", old)
    }

    @Test
    fun `a stop mid-text commits only that turn's text`() {
        val blocks = fieldBubble + text("text_2_9", "Half a sent")
        assertEquals("Half a sent", InterruptedTurnText.uncommitted(reply + "Half a sent", blocks, from = 8))
    }

    @Test
    fun `a stop in the first turn commits its text once, not twice`() {
        val blocks = listOf(thinking("thinking_0"), text("text_0_1", reply))
        assertEquals(reply, InterruptedTurnText.uncommitted(reply, blocks, from = 0))
    }

    @Test
    fun `without the loop's index, text after the last tool call is taken`() {
        assertEquals("", InterruptedTurnText.uncommitted(reply, fieldBubble, from = null))
        val blocks = fieldBubble + text("t", "tail")
        assertEquals("tail", InterruptedTurnText.uncommitted(reply + "tail", blocks, from = null))
    }

    @Test
    fun `a bubble with no text blocks falls back to its content`() {
        assertEquals("plain", InterruptedTurnText.uncommitted("plain", emptyList(), from = null))
        assertEquals("plain", InterruptedTurnText.uncommitted("plain", listOf(thinking("t")), from = 0))
    }

    @Test
    fun `an index past the blocks the UI has seen commits nothing`() {
        assertEquals("", InterruptedTurnText.uncommitted(reply, fieldBubble, from = 99))
    }

    /** Drift guard: the loop keeps the index current and the Stop cleanup reads it. */
    @Test
    fun `ChatViewModel tracks the uncommitted turn and the stop cleanup uses it`() {
        val src = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(src.contains("uncommittedBlocksFrom = assistantId to turnStartBlockIndex"))
        assertTrue(src.contains("uncommittedBlocksFrom = assistantId to allToolBlocks.size"))
        assertTrue(src.contains("val partialText = InterruptedTurnText.uncommitted("))
        assertTrue(src.contains("} else if (historyEndsWithAssistant || hasAnyToolUse) {"))
        val cleanup = src.substringAfter("private fun handleUserCancelledCleanup()").substringBefore("private fun buildAssistantPartsJson")
        assertFalse("content is never joined with the text blocks again", cleanup.contains("append(last.content)"))
    }
}
