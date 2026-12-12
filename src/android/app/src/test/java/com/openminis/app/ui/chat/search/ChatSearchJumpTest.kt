package com.openminis.app.ui.chat.search

import com.openminis.app.ProductionSources
import com.openminis.app.ui.chat.AssistantBlock
import com.openminis.app.ui.chat.ChatMessage
import com.openminis.app.ui.chat.ChatSearchPiece
import com.openminis.app.ui.chat.FlatChatItem
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261112-04] A chat opened from a session-list search result lands on the
 * message the result quoted, with the keyword highlighted (iOS 61e429a3e,
 * FEAT-261112-02).
 */
@OptIn(ExperimentalCoroutinesApi::class)
class ChatSearchJumpTest {

    private fun user(id: String, text: String) = FlatChatItem.UserBubble(ChatMessage(id = id, role = "user", content = text))
    private fun text(mid: String, bid: String, s: String) =
        FlatChatItem.AssistantText(mid, AssistantBlock(id = bid, kind = "text", content = s), false, s)
    private fun tool(mid: String, bid: String, name: String, args: String, title: String = ""): FlatChatItem.AssistantToolUse {
        val b = AssistantBlock(id = bid, kind = "tool_use", toolName = name, toolArgs = args, toolTitle = title)
        return FlatChatItem.AssistantToolUse(mid, b, listOf(b))
    }
    private fun target(rows: List<FlatChatItem>, vararg terms: String) = ChatSearchJump.target(rows, terms.toList())

    // ── Which row ─────────────────────────────────────────────────────────

    @Test fun `the newest message that shows a keyword, not the first`() {
        val rows = listOf(user("u1", "apple first"), text("a1", "b1", "an apple reply"), user("u2", "unrelated"), text("a2", "b1", "ok"))
        assertEquals(ChatSearchJump.Target("text:a1:b1", "apple"), target(rows, "apple"))
        assertEquals(ChatSearchJump.Target("user:u2", "unrelated"), target(rows, "unrelated"))
    }

    @Test fun `in one step, text wins over a tool's input, and input over its name`() {
        val step = listOf(text("a1", "b1", "running grep"), tool("a1", "t1", "shell_execute", """{"command":"grep -r apple src"}"""))
        assertEquals("text:a1:b1", target(step, "grep")?.rowKey)
        assertEquals("tool:a1:t1", target(step, "apple")?.rowKey)
        assertEquals("tool:a1:t1", target(step, "shell_execute")?.rowKey)
        val two = listOf(tool("a1", "t1", "apple_lookup", """{"q":"x"}"""), tool("a1", "t2", "shell_execute", """{"command":"echo apple"}"""))
        assertEquals("an input hit beats a name hit", "tool:a1:t2", target(two, "apple")?.rowKey)
    }

    @Test fun `a later step of the same agent run is newer than an earlier one`() {
        val run = listOf(
            text("a1", "b1", "apple in step one"), tool("a1", "t1", "shell_execute", """{"command":"ls"}"""),
            text("a1", "b2", "step two"), tool("a1", "t2", "file_read", """{"path":"apple.txt"}"""),
        )
        assertEquals("tool:a1:t2", target(run, "apple")?.rowKey)
    }

    @Test fun `several keywords - the first typed that the message holds, as the result line`() {
        val rows = listOf(user("u1", "banana then apple"), user("u2", "only cherry here"))
        assertEquals(ChatSearchJump.Target("user:u2", "cherry"), target(rows, "apple", "cherry"))
        assertEquals(ChatSearchJump.Target("user:u1", "apple"), target(rows, "apple", "banana"))
    }

    @Test fun `what the list does not search is never a target`() {
        val thinking = FlatChatItem.AssistantThinking("a1", AssistantBlock(id = "th", kind = "thinking", content = "apple"), true, false)
        val result = AssistantBlock(id = "t1", kind = "tool_use", toolName = "memory_get", toolArgs = """{"path":"n.md"}""", content = "apple in the output")
        assertNull(target(listOf(thinking, FlatChatItem.AssistantToolUse("a1", result, listOf(result))), "apple"))
        assertNull(target(listOf(user("u1", "hi <system-reminder>apple</system-reminder>")), "apple"))
        assertNull(target(listOf(user("u1", "nothing")), "apple"))
        assertNull(target(emptyList(), "apple"))
        assertNull(target(listOf(user("u1", "apple")), ""))
    }

    // ── The request ───────────────────────────────────────────────────────

    @Test fun `a request is for one chat, taken once, and lapses after 20 s`() {
        ChatSearchJumpRequests.request("s1", listOf("apple"), nowMs = 1_000)
        assertNull(ChatSearchJumpRequests.take("s2", nowMs = 1_100))
        assertEquals(listOf("apple"), ChatSearchJumpRequests.take("s1", nowMs = 1_100))
        assertNull("taken once", ChatSearchJumpRequests.take("s1", nowMs = 1_200))
        ChatSearchJumpRequests.request("s1", listOf("apple"), nowMs = 1_000)
        assertNull(ChatSearchJumpRequests.take("s1", nowMs = 1_000 + ChatSearchJumpRequests.TTL_MS + 1))
        ChatSearchJumpRequests.request("s1", listOf("apple"), nowMs = 1_000)
        ChatSearchJumpRequests.clear()
        assertNull(ChatSearchJumpRequests.take("s1", nowMs = 1_001))
        ChatSearchJumpRequests.request("s1", emptyList(), nowMs = 1_000)
        assertNull("no keywords, no request", ChatSearchJumpRequests.take("s1", nowMs = 1_001))
    }

    // ── The controller ────────────────────────────────────────────────────

    private val source = object : ChatSearchUnits.TextSource {
        override fun markdownPieces(raw: String) = listOf(ChatSearchPiece("b0", raw))
        override fun toolCapsule(block: AssistantBlock): String? = block.toolTitle.ifEmpty { null }
    }

    private fun TestScope.controller() = ChatSearchController(this, source, background = StandardTestDispatcher(testScheduler))

    @Test fun `rows arrive after the request - lands on the hit, highlights it, bar stays closed`() = runTest {
        val c = controller()
        val navs = mutableListOf<ChatSearchMatch>()
        val collector = launch { c.navigations.toList(navs) }
        c.requestJump(listOf("apple"), canLoadOlder = { false }, loadOlder = {})
        runCurrent() // not advanceUntilIdle: that would run out the request's 20 s
        assertTrue("nothing to land on yet", navs.isEmpty())
        c.onRows(listOf(user("u1", "an apple a day, apple"), user("u2", "tail")))
        advanceUntilIdle()
        val key = ChatSearchUnitKey("user:u1", ChatSearchUnits.BODY)
        assertEquals(listOf(ChatSearchMatch(key, 0)), navs)
        assertFalse(c.isActive)
        assertEquals("apple", c.highlight.query)
        assertEquals(2, c.highlight.count(key))
        assertEquals(0, c.highlight.currentOrdinal(key))
        // One landing only: later rows do not scroll again.
        c.onRows(listOf(user("u1", "an apple a day, apple"), user("u2", "tail"), user("u3", "apple again")))
        advanceUntilIdle()
        assertEquals(1, navs.size)
        collector.cancel()
    }

    @Test fun `a hit above the loaded window loads older messages until it is there`() = runTest {
        val c = controller()
        val navs = mutableListOf<ChatSearchMatch>()
        val collector = launch { c.navigations.toList(navs) }
        val all = listOf(user("u1", "the apple one"), user("u2", "b"), user("u3", "c"))
        var shown = 1
        var loads = 0
        c.onRows(all.takeLast(shown))
        c.requestJump(listOf("apple"), canLoadOlder = { shown < all.size }, loadOlder = { loads++; shown++; c.onRows(all.takeLast(shown)) })
        advanceUntilIdle()
        assertEquals(2, loads)
        assertEquals("user:u1", navs.single().key.rowKey)
        collector.cancel()
    }

    @Test fun `no hit and nothing older - the chat stays where it opened`() = runTest {
        val c = controller()
        val navs = mutableListOf<ChatSearchMatch>()
        val collector = launch { c.navigations.toList(navs) }
        c.onRows(listOf(user("u1", "nothing")))
        c.requestJump(listOf("apple"), canLoadOlder = { false }, loadOlder = { error("not called") })
        advanceUntilIdle()
        assertTrue(navs.isEmpty())
        assertEquals(ChatSearchHighlight.NONE, c.highlight)
        // The request is spent: a hit arriving later (a new message) does not pull the reader.
        c.onRows(listOf(user("u1", "nothing"), user("u2", "apple")))
        advanceUntilIdle()
        assertTrue(navs.isEmpty())
        collector.cancel()
    }

    @Test fun `a tool card whose line does not show the keyword is landed on without a mark`() = runTest {
        val c = controller()
        val navs = mutableListOf<ChatSearchMatch>()
        val collector = launch { c.navigations.toList(navs) }
        c.onRows(listOf(tool("a1", "t1", "shell_execute", """{"command":"grep apple"}""", title = "Search the sources")))
        c.requestJump(listOf("apple"), canLoadOlder = { false }, loadOlder = {})
        advanceUntilIdle()
        assertEquals("tool:a1:t1", navs.single().key.rowKey)
        assertEquals(ChatSearchHighlight.NONE, c.highlight)
        collector.cancel()
    }

    @Test fun `a request never answered lapses, and opening Search in Chat drops the jump's highlight`() = runTest {
        val c = controller()
        val navs = mutableListOf<ChatSearchMatch>()
        val collector = launch { c.navigations.toList(navs) }
        c.requestJump(listOf("apple"), canLoadOlder = { false }, loadOlder = {})
        advanceTimeBy(ChatSearchJumpRequests.TTL_MS + 1)
        c.onRows(listOf(user("u1", "apple")))
        advanceUntilIdle()
        assertTrue("lapsed", navs.isEmpty())

        c.requestJump(listOf("apple"), canLoadOlder = { false }, loadOlder = {})
        advanceUntilIdle()
        assertEquals(1, navs.size)
        assertEquals("apple", c.highlight.query)
        c.activate()
        assertEquals(ChatSearchHighlight.NONE, c.highlight)
        collector.cancel()
    }

    // ── Wiring ────────────────────────────────────────────────────────────

    @Test fun `the list asks only for a result that quotes a message, and the chat takes the request`() {
        val list = ProductionSources.read("ui/sessions/SessionListScreen.kt")
        assertTrue(list.contains("if (viewModel.isSearchActive.value && viewModel.searchSnippets.value[id] != null) {"))
        assertTrue(list.contains("ChatSearchJumpRequests.request(id, SessionSearch.searchTerms(viewModel.searchQuery.value))"))
        assertTrue(list.contains("ChatSearchJumpRequests.clear()"))
        val chat = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertTrue(chat.contains("ChatSearchJumpRequests.take(sessionId)?.let { terms ->"))
        assertTrue(chat.contains("chatSearch.requestJump(terms, canLoadOlder = { viewModel.hasOlderMessages.value }, loadOlder = { viewModel.loadOlderMessages() })"))
    }
}
