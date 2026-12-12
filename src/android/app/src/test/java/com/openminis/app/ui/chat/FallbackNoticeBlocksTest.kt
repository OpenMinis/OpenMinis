package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261114-47] Android's check of iOS 8c7042928 (FIX-261114-01).
 *
 * iOS wrote a tool's result to a block index recorded while the reply
 * streamed; the "Switched to ..." notice inserted at index 0 after a fallback
 * moved the card, so the result landed on the notice. Android finds the card
 * by the call's id at every write, so that defect is not here. The other index
 * the notice moves - where the running turn's blocks start - was stale on
 * Android too; these tests replay it on the bubble's block list.
 */
class FallbackNoticeBlocksTest {

    private fun tool(id: String, status: ToolBlockStatus = ToolBlockStatus.SUCCESS) =
        AssistantBlock(id = id, kind = "tool_use", toolName = "file_read", toolStatus = status)
    private fun text(id: String) = AssistantBlock(id = id, kind = "text", content = id)
    private fun notice(turn: Int) = AssistantBlock(id = "fallback_info_$turn", kind = "info", content = "Switched")

    /** The ids the agent loop would store with the running turn (its slice of the bubble). */
    private fun turnSlice(blocks: List<AssistantBlock>, start: Int) =
        blocks.drop(start).filter { it.kind != "info" }.map { it.id }

    @Test
    fun `the old insert left the turn start on the last committed block`() {
        // Turn 1 ran call_1. Turn 2: the model fails, the next one calls call_2.
        val blocks = mutableListOf(tool("call_1"))
        val staleStart = blocks.size
        blocks.removeAll { it.kind == "info" }
        blocks.add(0, notice(2))
        blocks.add(tool("call_2", ToolBlockStatus.RUNNING))
        // call_1 is stored a second time, with turn 2: one call id in two turns.
        assertEquals(listOf("call_1", "call_2"), turnSlice(blocks, staleStart))
    }

    @Test
    fun `a first notice in a later turn moves the turn start up by one`() {
        val blocks = mutableListOf(tool("call_1"))
        val start = FallbackNoticeBlocks.put(blocks, blocks.size, notice(2))
        assertEquals(2, start)
        blocks.add(tool("call_2", ToolBlockStatus.RUNNING))
        assertEquals(listOf("call_2"), turnSlice(blocks, start))
        assertEquals(listOf("fallback_info_2", "call_1", "call_2"), blocks.map { it.id })
    }

    @Test
    fun `the first tool result after a fallback is written to its own card`() {
        // The write the tool batch does: the block found by the call's id.
        val blocks = mutableListOf(tool("call_1"))
        val start = FallbackNoticeBlocks.put(blocks, blocks.size, notice(2))
        blocks.add(tool("call_2", ToolBlockStatus.RUNNING))
        val at = blocks.indexOfFirst { it.id == "call_2" }
        blocks[at] = blocks[at].copy(toolStatus = ToolBlockStatus.SUCCESS, content = "result")
        assertEquals("Switched", blocks[0].content)
        assertEquals("", blocks[1].content)
        assertEquals("result", blocks[2].content)
        assertEquals(2, start)
    }

    @Test
    fun `a retry's rollback after the notice keeps the committed card`() {
        val blocks = mutableListOf(tool("call_1"))
        val start = FallbackNoticeBlocks.put(blocks, blocks.size, notice(2))
        blocks.add(text("partial"))
        while (blocks.size > start) blocks.removeAt(blocks.size - 1)
        assertEquals(listOf("fallback_info_2", "call_1"), blocks.map { it.id })
    }

    @Test
    fun `a notice that replaces an earlier one leaves the turn start where it was`() {
        val blocks = mutableListOf(notice(1), tool("call_1"))
        val start = FallbackNoticeBlocks.put(blocks, 2, notice(2))
        assertEquals(2, start)
        assertEquals(listOf("fallback_info_2", "call_1"), blocks.map { it.id })
    }

    @Test
    fun `a first turn notice is before the turn too`() {
        val blocks = mutableListOf(text("partial"))
        assertEquals(1, FallbackNoticeBlocks.put(blocks, 0, notice(1)))
        assertEquals(listOf("fallback_info_1", "partial"), blocks.map { it.id })
    }

    /** [FIX-261115-10] The rollback the loop does before it retries the new model. */
    @Test
    fun `a retry after a first turn fallback keeps the notice`() {
        val blocks = mutableListOf(text("partial"))
        var start = FallbackNoticeBlocks.put(blocks, 0, notice(1))
        blocks.add(tool("call_1", ToolBlockStatus.RUNNING))
        while (blocks.size > start) blocks.removeAt(blocks.size - 1)
        assertEquals(listOf("fallback_info_1"), blocks.map { it.id })
        // A second fallback in the same turn replaces the notice; the start stays past it.
        blocks.add(text("again"))
        start = FallbackNoticeBlocks.put(blocks, start, notice(1))
        assertEquals(1, start)
        assertEquals(listOf("again"), turnSlice(blocks, start))
        while (blocks.size > start) blocks.removeAt(blocks.size - 1)
        assertEquals(listOf("fallback_info_1"), blocks.map { it.id })
    }

    @Test
    fun `text the failed stream left in the running turn stays in the turn`() {
        val blocks = mutableListOf(tool("call_1"), text("partial"))
        val start = FallbackNoticeBlocks.put(blocks, 1, notice(2))
        assertEquals(listOf("partial"), turnSlice(blocks, start))
    }

    @Test
    fun `the agent loop moves its turn start with the notice and writes results by id`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("turnStartBlockIndex = FallbackNoticeBlocks.put(allToolBlocks, turnStartBlockIndex,"))
        assertTrue(vm.contains("var turnStartBlockIndex = allToolBlocks.size"))
        // The tool batch's final write.
        assertTrue(vm.contains("val blockIdx = allToolBlocks.indexOfFirst { it.id == id }"))
        // No block index is recorded with a pending call.
        assertFalse(Regex("""blockIdx\s*=\s*allToolBlocks\.(size|lastIndex)""").containsMatchIn(vm))
    }
}
