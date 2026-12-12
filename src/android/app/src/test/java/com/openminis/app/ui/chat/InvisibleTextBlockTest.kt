package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261111-03] A reply text that is only "[]()" takes no row, so no blank
 * gap opens between two tool capsules (iOS 369ab25d9, InvisibleTextBlockTests).
 */
class InvisibleTextBlockTest {

    @Test
    fun `nothing to draw`() {
        for (s in listOf("", " ", "\n\t", "[]()", " []() ", "[ ]( )", "[]()[]()", "[]()\n[]()")) {
            assertTrue("'$s'", AssistantTextVisibility.rendersNothing(s))
        }
    }

    @Test
    fun `something to draw`() {
        for (s in listOf("hi", "Pika~ ⚡[]()", "⚡[]()", "[x]()", "[](u)", "[]", "()", "a".repeat(300))) {
            assertFalse("'$s'", AssistantTextVisibility.rendersNothing(s))
        }
        // Past the length cap the text always counts as visible.
        assertFalse(AssistantTextVisibility.rendersNothing("[]()".repeat(70)))
    }

    private fun reply(text: String, streaming: Boolean = false) = ChatMessage(
        id = "a", role = "assistant", content = text, isStreaming = streaming,
        toolBlocks = listOf(
            AssistantBlock(id = "t1", kind = "tool_use", toolName = "shell", toolStatus = ToolBlockStatus.SUCCESS),
            AssistantBlock(id = "x", kind = "text", content = text),
            AssistantBlock(id = "t2", kind = "tool_use", toolName = "shell", toolStatus = ToolBlockStatus.SUCCESS),
        ),
    )

    private fun textRows(items: List<FlatChatItem>) = items.filterIsInstance<FlatChatItem.AssistantMarkdownBlock>()

    @Test
    fun `an empty link between two tools makes no text row`() {
        assertEquals(0, textRows(buildFlatChatItems(listOf(reply("[]()")))).size)
        assertEquals(0, textRows(buildFlatChatItems(listOf(reply(" []() \n")))).size)
    }

    @Test
    fun `a signature after real text still shows`() {
        assertEquals(1, textRows(buildFlatChatItems(listOf(reply("Pika~ ⚡[]()")))).size)
    }

    @Test
    fun `while streaming an invisible text keeps the typing indicator`() {
        val items = buildFlatChatItems(listOf(reply("[]()", streaming = true).copy(
            toolBlocks = listOf(AssistantBlock(id = "x", kind = "text", content = "[]()")),
        )))
        assertTrue(items.any { it is FlatChatItem.AssistantTyping })
    }
}
