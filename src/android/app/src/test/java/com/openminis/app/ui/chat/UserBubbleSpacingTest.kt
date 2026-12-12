package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** [UI-261101-06] The gaps around a user bubble: what pulls it up, and the padding that sets them. */
class UserBubbleSpacingTest {

    private fun user(id: String) = ChatMessage(id = id, role = "user", content = "hi")

    private fun bubble(items: List<FlatChatItem>, id: String) =
        items.filterIsInstance<FlatChatItem.UserBubble>().first { it.message.id == id }

    @Test fun `a bubble under a reply's text knows the blank, the first one does not`() {
        val reply = ChatMessage(
            id = "a", role = "assistant", content = "hello",
            toolBlocks = listOf(AssistantBlock(id = "t", kind = "text", content = "hello")),
            tokenUsage = ChatTokenUsage(1, 1, 0, 0, 1),
        )
        val items = buildFlatChatItems(listOf(user("u1"), reply, user("u2")))
        assertTrue("the usage row sits between them", items.any { it is FlatChatItem.AssistantUsage })
        assertEquals(0f, bubble(items, "u1").replyBlankDp)
        assertEquals(12.5f, bubble(items, "u2").replyBlankDp)
    }

    @Test fun `the blank follows how the reply ended`() {
        assertEquals(12.5f, replyBlankAboveBubbleDp("a paragraph."))
        assertEquals(12.5f, replyBlankAboveBubbleDp("# heading"))
        assertEquals(12.5f, replyBlankAboveBubbleDp("- a list\n\nthen a paragraph\n"))
        for (list in listOf("- a", "* a", "+ a", "1. a", "12) a", "text\n  - nested")) {
            assertEquals(list, 20.5f, replyBlankAboveBubbleDp(list))
        }
        assertEquals(16.5f, replyBlankAboveBubbleDp("```kotlin\nval a = 1\n```\n"))
        assertEquals(16.5f, replyBlankAboveBubbleDp("| a |\n|---|\n| 1 |"))
        assertEquals(16.5f, replyBlankAboveBubbleDp("> quote"))
    }

    @Test fun `a bubble under another bubble keeps its own gap`() {
        val b = bubble(buildFlatChatItems(listOf(user("u1"), user("u2"))), "u2")
        assertTrue(b.precededByUser)
        assertEquals(0f, b.replyBlankDp)
    }

    @Test fun `the blank is part of the row's equality, so a change redraws it`() {
        val m = user("u")
        assertFalse(FlatChatItem.UserBubble(m, replyBlankDp = 12.5f) == FlatChatItem.UserBubble(m))
        assertEquals(FlatChatItem.UserBubble(m, replyBlankDp = 12.5f), FlatChatItem.UserBubble(m, replyBlankDp = 12.5f))
    }

    @Test fun `the padding that sets the gaps`() {
        val userUi = ProductionSources.read("ui/chat/ChatUserMessageUI.kt")
        assertTrue(userUi.contains(".padding(top = if (precededByUser) 9.dp else 2.dp),"))
        assertTrue(userUi.contains("REPLY_GAP_ABOVE_BUBBLE_DP = 16f"))
        val assistantUi = ProductionSources.read("ui/chat/ChatAssistantMessageUI.kt")
        assertTrue(assistantUi.contains(".padding(top = 5.2.dp, bottom = 2.dp),"))
    }
}
