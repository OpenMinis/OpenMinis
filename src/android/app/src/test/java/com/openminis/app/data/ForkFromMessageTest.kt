package com.openminis.app.data

import com.openminis.app.ProductionSources
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [T-android-fork-from-message] Source-level guards for the "Branch From
 * Here" long-press action: the fork truncates at the chosen message (not a
 * full duplicate), dangling markers are skipped, both message menus carry the
 * entry, and the ViewModel gates it while streaming.
 */
class ForkFromMessageTest {

    @Test
    fun `fork copies only the prefix up to and including the branch point`() {
        val src = ProductionSources.read("data/SessionForkManager.kt")
        assertTrue(
            "forkFromMessage must slice messages at the branch index",
            src.contains("fun forkFromMessage") &&
                src.contains("indexOfFirst { it.id == messageId }") &&
                src.contains("subList(0, idx + 1)"),
        )
        // A fork is not a duplicate: "(Branch)" titles, not "(Copy)".
        assertTrue(src.contains("(Branch)"))
    }

    @Test
    fun `fork skips compact markers that reference truncated messages`() {
        val src = ProductionSources.read("data/SessionForkManager.kt")
        assertTrue(
            "forkFromMessage must skip markers whose referenced message was cut",
            src.contains("referenced.any { it !in keptIds }"),
        )
    }

    @Test
    fun `both message menus expose the branch action with the streaming gate`() {
        val user = ProductionSources.read("ui/chat/ChatUserMessageUI.kt")
        assertTrue(
            "user bubble menu must carry onForkFromHere",
            user.contains("onForkFromHere") &&
                user.contains("chat_longpress_fork_from_here"),
        )
        val tool = ProductionSources.read("ui/chat/ChatAssistantMessageUI.kt")
        assertTrue(
            "tool pill menu must carry onForkFromHere",
            tool.contains("onForkFromHere") &&
                tool.contains("chat_longpress_fork_from_here"),
        )
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(
            "forkFromMessage must refuse while a turn streams",
            vm.contains("suspend fun forkFromMessage") &&
                vm.contains("if (_isStreaming.value) return null"),
        )
    }
}
