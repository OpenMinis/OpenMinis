package com.openminis.app.service

import com.openminis.app.ProductionSources
import com.openminis.app.ui.sessions.EvenSplit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [PAR-261028-08] SessionUnreadStore keeps the Unread section's times: first
 * unread time, read time (not extended by a second read), Mark All as Read
 * with Undo, the foreground sweep, and [PAR-261101-02] the timer: a read row
 * leaves on time whatever runs meanwhile, and an unread chat never expires.
 */
class SessionUnreadRetentionTest {

    private var now = 1_000_000L
    private val minute = 60_000L

    @Before fun setUp() {
        // [FEAT-261107-09] These pin the Unread (v1) rules; Recent mode has RecentStoreTest.
        SessionUnreadStore.recentMode = false
        SessionUnreadStore.clock = { now }
        SessionUnreadStore.setRetainingReadRows(true)
        SessionUnreadStore.forget(SessionUnreadStore.state.value.let { it.unread.keys + it.readAt.keys })
    }

    @After fun tearDown() {
        SessionUnreadStore.forget(SessionUnreadStore.state.value.let { it.unread.keys + it.readAt.keys })
        SessionUnreadStore.clock = { System.currentTimeMillis() }
        SessionUnreadStore.recentMode = com.openminis.app.ui.sessions.HomeSection.RECENT
    }

    private fun state() = SessionUnreadStore.state.value

    @Test
    fun `unread keeps its first time, read records when, a second read does not extend it`() {
        SessionUnreadStore.markUnread("A")
        now += 5_000
        SessionUnreadStore.markUnread("A")
        assertEquals(1_000_000L, state().unread["A"])
        now += 5_000
        SessionUnreadStore.markRead("A")
        assertEquals(1_010_000L, state().readAt["A"])
        assertTrue("A" !in SessionUnreadStore.ids.value)
        now += 5_000
        SessionUnreadStore.markRead("A")
        assertEquals("re-reading does not extend the stay", 1_010_000L, state().readAt["A"])
        SessionUnreadStore.markUnread("A")
        assertTrue("unread again leaves the read map", "A" !in state().readAt)
    }

    @Test
    fun `mark all as read keeps the rows read, undo brings back the old times`() {
        SessionUnreadStore.markUnread("A")
        now += 1_000
        SessionUnreadStore.markUnread("B")
        now += 1_000
        val cleared = SessionUnreadStore.markAllRead()
        assertEquals(setOf("A", "B"), state().readAt.keys)
        assertTrue(state().unread.isEmpty())
        SessionUnreadStore.restoreUnread(cleared)
        assertEquals(mapOf("A" to 1_000_000L, "B" to 1_001_000L), state().unread)
        assertTrue(state().readAt.isEmpty())
    }

    @Test
    fun `a return from the background sweeps a row whose time passed while away`() {
        SessionUnreadStore.markUnread("A")
        SessionUnreadStore.markRead("A")
        now += 35 * minute
        SessionUnreadStore.onForeground()
        assertTrue("no background in between: the sweep does not run", "A" in state().readAt)
        SessionUnreadStore.onBackground()
        now += minute
        SessionUnreadStore.onForeground()
        assertTrue("A" !in state().readAt)
    }

    @Test
    fun `a recently read row survives the return`() {
        SessionUnreadStore.markUnread("A")
        SessionUnreadStore.markRead("A")
        SessionUnreadStore.onBackground()
        now += 5 * minute
        SessionUnreadStore.onForeground()
        assertTrue("A" in state().readAt)
    }

    @Test
    fun `the timer drops a read row on time and not a moment early`() {
        SessionUnreadStore.markUnread("A")
        SessionUnreadStore.markRead("A")
        now += 30 * minute - 1
        SessionUnreadStore.expireRead()
        assertTrue("A" in state().readAt)
        now += 1
        SessionUnreadStore.expireRead()
        assertTrue("A" !in state().readAt)
    }

    @Test
    fun `a chat unread again never expires`() {
        SessionUnreadStore.markUnread("A")
        SessionUnreadStore.markRead("A")
        now += 29 * minute
        SessionUnreadStore.markUnread("A")
        now += 2 * minute
        SessionUnreadStore.expireRead()
        assertTrue("A" in state().unread)
    }

    @Test
    fun `the store has no running rule any more`() {
        val src = ProductionSources.read("service/SessionUnreadStore.kt")
        assertTrue("runningSince" !in src && "onActiveSessions" !in src)
    }

    @Test
    fun `a real short retention drops the row with no foreground`() {
        SessionUnreadStore.clock = { System.currentTimeMillis() }
        SessionUnreadStore.debugSetRetentionSeconds(0.05)
        try {
            SessionUnreadStore.markUnread("A")
            SessionUnreadStore.markRead("A")
            assertTrue("A" in state().readAt)
            val until = System.currentTimeMillis() + 2_000
            while ("A" in state().readAt && System.currentTimeMillis() < until) Thread.sleep(10)
            assertTrue("A" !in state().readAt)
        } finally {
            SessionUnreadStore.debugSetRetentionSeconds(null)
        }
    }

    @Test
    fun `even split gives a short tag its width and the rest to the message`() {
        assertEquals(listOf(30, 50), EvenSplit.widths(listOf(30, 50), listOf(30, 42), 100))
        assertEquals(listOf(30, 70), EvenSplit.widths(listOf(30, 300), listOf(30, 42), 100))
        assertEquals("even halves, the tag raised to its floor", listOf(56, 44), EvenSplit.widths(listOf(200, 300), listOf(56, 42), 100))
        assertEquals("a share under its floor is raised", listOf(56, 43), EvenSplit.widths(listOf(200, 300), listOf(56, 42), 99))
        assertEquals("narrower than the floors: they shrink together", listOf(28, 21), EvenSplit.widths(listOf(200, 300), listOf(56, 42), 50))
    }

    /** Drift guard: the app installs it and wires foreground and background. */
    @Test
    fun `the app installs the store and feeds it`() {
        val app = ProductionSources.read("MinisApp.kt")
        assertTrue(app.contains("SessionUnreadStore.install(this)"))
        assertTrue(app.contains("SessionUnreadStore.onForeground()"))
        assertTrue(app.contains("SessionUnreadStore.onBackground()"))
        assertTrue(ProductionSources.read("data/session/SessionDeleter.kt").contains("SessionUnreadStore.forget(listOf(id))"))
    }
}
