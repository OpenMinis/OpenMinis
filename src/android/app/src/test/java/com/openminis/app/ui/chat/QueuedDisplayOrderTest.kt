package com.openminis.app.ui.chat

import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** [PAR-261117-01] Inserted prompts are shown where they were delivered (iOS 9fca0d3e6). */
class QueuedDisplayOrderTest {
    private fun user(id: String, queued: Boolean = false) = ChatMessage(id = id, role = "user", content = id, isQueued = queued)
    private fun reply(id: String) = ChatMessage(id = id, role = "assistant", content = id)
    private fun List<ChatMessage>.ids() = map { it.id }

    @Test fun `a chat where nothing was queued is the same list`() {
        val t = QueuedDisplayOrderTracker()
        val list = listOf(user("u1"), reply("a1"), user("u2"), reply("a2"))
        assertSame(list, t.apply(list))
    }

    @Test fun `two waiting - the reply to the first stands under it, the second stays last`() {
        val t = QueuedDisplayOrderTracker()
        t.apply(listOf(user("u1"), reply("a1")))
        // A typed message and a scheduled card are queued while a1 runs a tool.
        t.apply(listOf(user("u1"), reply("a1"), user("q2", queued = true), user("q3", queued = true)))
        // q2 is delivered; its reply is appended at the end of the messages.
        val live = t.apply(listOf(user("u1"), reply("a1"), user("q2"), user("q3", queued = true), reply("a2")))
        assertEquals(listOf("u1", "a1", "q2", "a2", "q3"), live.ids())
        // Then q3 is delivered and answered.
        val done = t.apply(listOf(user("u1"), reply("a1"), user("q2"), user("q3"), reply("a2"), reply("a3")))
        assertEquals(listOf("u1", "a1", "q2", "a2", "q3", "a3"), done.ids())
    }

    @Test fun `the bubble that flips and the reply it starts arrive in one update`() {
        val t = QueuedDisplayOrderTracker()
        t.apply(listOf(user("u1"), reply("a1"), user("q2", queued = true), user("q3", queued = true)))
        val live = t.apply(listOf(user("u1"), reply("a1"), user("q2"), user("q3", queued = true), reply("a2")))
        assertEquals(listOf("u1", "a1", "q2", "a2", "q3"), live.ids())
    }

    @Test fun `three inserts, one per gap`() {
        val t = QueuedDisplayOrderTracker()
        fun q(n: Int, queued: Boolean) = user("q$n", queued)
        t.apply(listOf(reply("a0"), q(1, true), q(2, true), q(3, true)))
        t.apply(listOf(reply("a0"), q(1, false), q(2, true), q(3, true), reply("a1")))
        t.apply(listOf(reply("a0"), q(1, false), q(2, false), q(3, true), reply("a1"), reply("a2")))
        val out = t.apply(listOf(reply("a0"), q(1, false), q(2, false), q(3, false), reply("a1"), reply("a2"), reply("a3")))
        assertEquals(listOf("a0", "q1", "a1", "q2", "a2", "q3", "a3"), out.ids())
    }

    @Test fun `the second waiting prompt is delivered before the first`() {
        val t = QueuedDisplayOrderTracker()
        t.apply(listOf(reply("a0"), user("fire", queued = true), user("typed", queued = true)))
        // The typed message goes first; the card keeps waiting, last.
        val out = t.apply(listOf(reply("a0"), user("fire", queued = true), user("typed"), reply("a1")))
        assertEquals(listOf("a0", "typed", "a1", "fire"), out.ids())
    }

    @Test fun `two drained in one take stand together above their one reply`() {
        val t = QueuedDisplayOrderTracker()
        t.apply(listOf(reply("a0"), user("q1", queued = true), user("q2", queued = true), user("q3", queued = true)))
        val out = t.apply(listOf(reply("a0"), user("q1"), user("q2"), user("q3", queued = true), reply("a1")))
        assertEquals(listOf("a0", "q1", "q2", "a1", "q3"), out.ids())
    }

    @Test fun `a message sent after the turn stays after it, and a withdrawn prompt just leaves`() {
        val t = QueuedDisplayOrderTracker()
        t.apply(listOf(reply("a0"), user("q1", queued = true), user("q2", queued = true)))
        // q2 is withdrawn; q1 is delivered and answered; a new message follows.
        val out = t.apply(listOf(reply("a0"), user("q1"), reply("a1"), user("u9"), reply("a9")))
        assertEquals(listOf("a0", "q1", "a1", "u9", "a9"), out.ids())
    }

    @Test fun `a delivered row never moves up, and moves down past what was made before its delivery`() {
        // "x" was made after the delivery but stands earlier in the list: the row stays below it.
        val up = listOf(QueuedDisplayOrder.Row("x", createdSeq = 9), QueuedDisplayOrder.Row("q", createdSeq = 2, deliveredSeq = 3))
        assertEquals(listOf("x", "q"), QueuedDisplayOrder.ordered(up))
        // "b" was made before the delivery: the row goes below it.
        val down = listOf(
            QueuedDisplayOrder.Row("q", createdSeq = 2, deliveredSeq = 5),
            QueuedDisplayOrder.Row("b", createdSeq = 3),
            QueuedDisplayOrder.Row("c", createdSeq = 6),
        )
        assertEquals(listOf("b", "q", "c"), QueuedDisplayOrder.ordered(down))
    }

    @Test fun `a reloaded chat is already in delivery order and shows what was shown live`() {
        val reloaded = listOf(user("u1"), reply("a1"), user("row-q2"), reply("a2"), user("row-q3"), reply("a3"))
        assertSame(reloaded, QueuedDisplayOrderTracker().apply(reloaded))
    }

    @Test fun `a streamed reply is a new copy with the same id and keeps its stamp`() {
        val t = QueuedDisplayOrderTracker()
        t.apply(listOf(reply("a0"), user("q1", queued = true), user("q2", queued = true)))
        t.apply(listOf(reply("a0"), user("q1"), user("q2", queued = true), reply("a1")))
        val grown = reply("a1").copy(content = "a much longer reply")
        val out = t.apply(listOf(reply("a0"), user("q1"), user("q2", queued = true), grown))
        assertEquals(listOf("a0", "q1", "a1", "q2"), out.ids())
        assertEquals("a much longer reply", out[2].content)
    }

    @Test fun `wiring - the list is built from the display order, the view model's list is untouched`() {
        val screen = File("src/main/java/com/openminis/app/ui/chat/ChatScreen.kt").readText()
        assertTrue(screen.contains("{ msgs, stream, _ -> toolFold.queuedOrder.apply(msgs) to stream }"))
        val vm = File("src/main/java/com/openminis/app/ui/chat/ChatViewModel.kt").readText()
        assertTrue("display only", !vm.contains("QueuedDisplayOrder"))
    }
}
