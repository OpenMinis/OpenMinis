package com.openminis.app.ui.sessions

import com.openminis.app.ProductionSources
import com.openminis.app.service.SessionUnreadStore.Snapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261125-RECENTORDER] In two-pane mode the chat open beside the list
 * keeps its place in Recent until it is left. The section is built the way
 * SessionListScreen builds it: store snapshot -> RecentHold.overlay ->
 * members -> UnreadPartition.partitionRecent.
 */
class RecentHoldTest {

    private val ids = listOf("a", "b", "c", "d", "e", "f", "g", "h")
    private val existing = ids.toSet()
    private val maxVisible = 5

    private fun section(snap: Snapshot): UnreadPartition.Section? {
        val members = ids.filter { it in snap.unread || it in snap.activeAt || it in snap.running }
            .map { UnreadPartition.Session(it, 1_000.0) }
        return UnreadPartition.partitionRecent(
            sessions = members, folders = emptyList(),
            unread = snap.unread.mapValues { it.value.toDouble() },
            activeAt = snap.activeAt.mapValues { it.value.toDouble() },
            running = snap.running,
            searchActive = false, enabled = true, maxVisible = maxVisible,
            collapsed = false, showAll = false, anchorCount = 10,
        ).section
    }

    private fun visible(snap: Snapshot) = section(snap)!!.rows.map { it.id }

    /** What markRead does to the store: unread gone, activity now. */
    private fun read(s: Snapshot, id: String, now: Long) =
        s.copy(unread = s.unread - id, activeAt = s.activeAt + (id to now))

    /** Six unread chats, "c" third newest: more unread than the section shows. */
    private val sixUnread = Snapshot(
        unread = mapOf("a" to 600L, "b" to 500L, "c" to 400L, "d" to 300L, "e" to 200L, "f" to 100L),
        activeAt = mapOf("g" to 50L),
    )

    /** The screen's hold for [selected], captured from [shown]. */
    private fun hold(selected: String?, shown: Snapshot) =
        RecentHold.next(null, RecentHold.holdableId(selected, existing), shown)

    @Test fun `without a hold, opening an unread chat moves it - behind Show N More when enough are left`() {
        val after = read(sixUnread, "c", 900L)
        assertEquals(listOf("a", "b", "c", "d", "e"), visible(sixUnread))
        assertFalse("the bug this fixes", "c" in visible(after))
        assertEquals(5, section(after)!!.totalUnread)
    }

    @Test fun `two-pane, an open unread chat keeps its place and stays visible with as many unread left`() {
        val held = hold("c", sixUnread)
        val live = read(sixUnread, "c", 900L)
        val shown = RecentHold.overlay(live, held)
        assertEquals(listOf("a", "b", "c", "d", "e"), visible(shown))
        assertEquals("the section looks as it did before the tap", section(sixUnread), section(shown))
    }

    @Test fun `the header count drops only when the chat is left`() {
        val held = hold("c", sixUnread)
        val live = read(sixUnread, "c", 900L)
        assertEquals(6, section(RecentHold.overlay(live, held))!!.totalUnread)
        // Left: nothing selected any more (detail closed).
        assertEquals(5, section(RecentHold.overlay(live, hold(null, live)))!!.totalUnread)
    }

    @Test fun `run start, run end and messages while open do not move it`() {
        val held = hold("c", sixUnread)
        var live = read(sixUnread, "c", 900L)
        val expected = visible(RecentHold.overlay(live, held))
        live = live.copy(running = live.running + "c", activeAt = live.activeAt + ("c" to 1_000L)) // runStart
        assertEquals(expected, visible(RecentHold.overlay(live, held)))
        live = live.copy(running = live.running - "c", activeAt = live.activeAt + ("c" to 1_100L)) // runEnd
        assertEquals(expected, visible(RecentHold.overlay(live, held)))
        live = live.copy(activeAt = live.activeAt + ("c" to 1_200L)) // message
        assertEquals(expected, visible(RecentHold.overlay(live, held)))
    }

    @Test fun `a chat not in Recent when opened is not inserted while it stays open`() {
        assertFalse("h" in sixUnread.activeAt)
        val held = hold("h", sixUnread)
        val live = sixUnread.copy(activeAt = sixUnread.activeAt + ("h" to 900L), running = setOf("h"))
        assertFalse("h" in visible(RecentHold.overlay(live, held)))
        assertTrue("left: it comes in", "h" in section(RecentHold.overlay(live, hold(null, live)))!!.rows.map { it.id } ||
            section(RecentHold.overlay(live, hold(null, live)))!!.hiddenCount > 0)
    }

    @Test fun `leaving re-sorts with the real state`() {
        val live = read(sixUnread, "c", 900L)
        val left = RecentHold.overlay(live, hold(null, live))
        assertSame(live, left)
        assertEquals(listOf("a", "b", "d", "e", "f"), visible(left))
    }

    @Test fun `switching A to B releases A and freezes B as the list showed it`() {
        val heldA = hold("c", sixUnread)
        var live = read(sixUnread, "c", 900L)
        val shownWithA = RecentHold.overlay(live, heldA)
        // B ("e") is opened: captured from what is on screen (A still held there).
        val heldB = RecentHold.next(heldA, RecentHold.holdableId("e", existing), shownWithA)!!
        assertEquals("e", heldB.id)
        assertEquals(200L, heldB.unread)
        live = read(live, "e", 950L)
        val rows = visible(RecentHold.overlay(live, heldB))
        assertFalse("A re-sorted: out of the unread run, behind Show N More", "c" in rows)
        assertEquals("B keeps its place", 3, rows.indexOf("e"))
    }

    @Test fun `the same chat stays held, captured once`() {
        val heldA = hold("c", sixUnread)
        val later = read(sixUnread, "c", 900L)
        assertSame(heldA, RecentHold.next(heldA, "c", later))
    }

    @Test fun `a chat deleted while open is let go, no orphan row`() {
        assertNull(RecentHold.holdableId("c", existing - "c"))
        val live = read(sixUnread, "c", 900L).copy(activeAt = sixUnread.activeAt) // clearAll removed it
            .let { it.copy(unread = it.unread - "c") }
        assertFalse("c" in visible(RecentHold.overlay(live, hold("c", live).takeIf { "c" in existing - "c" })))
    }

    @Test fun `drafts, blank and null are never held`() {
        assertNull(RecentHold.holdableId(null, existing))
        assertNull(RecentHold.holdableId("", existing))
        assertNull(RecentHold.holdableId("__new__123", existing + "__new__123"))
        assertNull(RecentHold.next(null, null, sixUnread))
    }

    @Test fun `one pane never holds - the scaffold passes no selection there`() {
        val live = read(sixUnread, "c", 900L)
        assertSame(live, RecentHold.overlay(live, hold(null, sixUnread)))
    }

    @Test fun `every other chat updates as usual while one is held`() {
        val held = hold("c", sixUnread)
        val live = read(sixUnread, "c", 900L).copy(unread = sixUnread.unread - "c" + ("g" to 700L))
        val rows = visible(RecentHold.overlay(live, held))
        assertEquals("g, newly unread, comes first", "g", rows.first())
        assertTrue("c still visible in its run", "c" in rows)
    }

    // ── Explicit changes take the hold again (Mac parity, 3248965f3) ──────

    /** The list's step: [shown] what is on screen, [live] the store now. */
    private fun step(state: RecentHold.State, selected: String?, request: RecentHold.Recapture,
                     shown: Snapshot, live: Snapshot) =
        RecentHold.step(state, RecentHold.holdableId(selected, existing), request, shown, live)

    @Test fun `Mark All as Read takes the hold again from the store - the row leaves the unread run, the count is 0`() {
        // "c" opened (held as unread), then read by the open; then Mark All.
        var st = step(RecentHold.State(), "c", RecentHold.Recapture(0), sixUnread, read(sixUnread, "c", 900L))
        assertEquals(400L, st.frozen!!.unread)
        val afterMarkAll = read(sixUnread, "c", 900L).let { it.copy(unread = emptyMap(), activeAt = it.activeAt + it.unread.mapValues { 950L }) }
        st = step(st, "c", RecentHold.Recapture(1, null), sixUnread, afterMarkAll)
        assertNull("taken from the live store", st.frozen!!.unread)
        val s = section(RecentHold.overlay(afterMarkAll, st.frozen))!!
        assertEquals(0, s.totalUnread)
        assertTrue(s.rows.none { !it.isRead && !it.isRunning })
    }

    @Test fun `Mark All with nothing left in the store still brings the stuck 1 down`() {
        // The held open chat was the only one still counted unread.
        val before = Snapshot(unread = mapOf("c" to 400L), activeAt = mapOf("g" to 50L))
        val live = read(before, "c", 900L)
        var st = step(RecentHold.State(), "c", RecentHold.Recapture(0), before, live)
        assertEquals(1, section(RecentHold.overlay(live, st.frozen))!!.totalUnread)
        // markAllRead clears nothing (the store has no unread) - the request still comes.
        st = step(st, "c", RecentHold.Recapture(1, null), before, live)
        assertEquals(0, section(RecentHold.overlay(live, st.frozen))!!.totalUnread)
    }

    @Test fun `Undo of Mark All takes the hold again too`() {
        val readAll = Snapshot(activeAt = mapOf("a" to 900L, "c" to 900L))
        var st = step(RecentHold.State(seenSeq = 1), "c", RecentHold.Recapture(1, null), readAll, readAll)
        val undone = readAll.copy(unread = mapOf("a" to 600L, "c" to 400L)) // restoreUnread
        st = step(st, "c", RecentHold.Recapture(2, null), readAll, undone)
        assertEquals(400L, st.frozen!!.unread)
        assertEquals(2, section(RecentHold.overlay(undone, st.frozen))!!.totalUnread)
    }

    @Test fun `the row menu's mark on the open chat takes the hold again - on another chat it does not`() {
        var st = step(RecentHold.State(), "c", RecentHold.Recapture(0), sixUnread, read(sixUnread, "c", 900L))
        val frozenAtOpen = st.frozen
        // Mark as Read on another chat: the open chat stays held as it was.
        val other = read(read(sixUnread, "c", 900L), "a", 950L)
        st = step(st, "c", RecentHold.Recapture(1, "a"), sixUnread, other)
        assertSame(frozenAtOpen, st.frozen)
        assertEquals("the request is seen", 1, st.seenSeq)
        // Mark as Unread on the open chat (a store that took it): it follows at once.
        val unreadAgain = other.copy(unread = other.unread + ("c" to 1_000L), activeAt = other.activeAt + ("c" to 1_000L))
        st = step(st, "c", RecentHold.Recapture(2, "c"), sixUnread, unreadAgain)
        assertEquals(1_000L, st.frozen!!.unread)
        assertEquals("top of the unread run", "c", visible(RecentHold.overlay(unreadAgain, st.frozen)).first())
    }

    @Test fun `a request is applied once - the next store changes are frozen again`() {
        var st = step(RecentHold.State(), "c", RecentHold.Recapture(0), sixUnread, read(sixUnread, "c", 900L))
        val markAll = read(sixUnread, "c", 900L).copy(unread = emptyMap())
        st = step(st, "c", RecentHold.Recapture(1, null), sixUnread, markAll)
        val taken = st.frozen
        val laterRun = markAll.copy(running = setOf("c"), activeAt = markAll.activeAt + ("c" to 2_000L))
        st = step(st, "c", RecentHold.Recapture(1, null), sixUnread, laterRun)
        assertSame(taken, st.frozen)
    }

    @Test fun `opening a chat is captured from what is shown, not from the store, even with a request pending`() {
        val live = read(sixUnread, "c", 900L)
        val st = step(RecentHold.State(seenSeq = 0), "c", RecentHold.Recapture(3, null), sixUnread, live)
        assertEquals("pre-read value", 400L, st.frozen!!.unread)
        assertEquals(3, st.seenSeq)
        assertEquals(RecentHold.State(null, 3), step(st, null, RecentHold.Recapture(3, null), sixUnread, live))
    }

    @Test fun `Mark All, Undo and the row menu send the request, and Mark All sends it even when nothing was cleared`() {
        val src = ProductionSources.read("ui/sessions/SessionListScreen.kt")
        val markAll = src.substringAfter("val cleared = com.openminis.app.service.SessionUnreadStore.markAllRead()")
            .substringBefore("if (cleared.isNotEmpty())")
        assertTrue("before the nothing-cleared check", markAll.contains("RecentHold.requestRecapture(null)"))
        assertTrue(src.contains("com.openminis.app.service.SessionUnreadStore.restoreUnread(cleared)\n                                                    RecentHold.requestRecapture(null)"))
        assertTrue(src.contains("else com.openminis.app.service.SessionUnreadStore.markUnread(session.id)\n" +
            "                        // [FIX-261125-RECENTORDER] On the open chat: its Recent row follows.\n" +
            "                        RecentHold.requestRecapture(session.id)"))
    }

    @Test fun `overlay restores and removes each input exactly`() {
        val frozen = RecentHold.Frozen("x", unread = null, readAt = 5L, activeAt = 7L, running = true, scheduledWaiting = false)
        val live = Snapshot(unread = mapOf("x" to 1L), activeAt = mapOf("x" to 9L), scheduledWaiting = setOf("x"))
        val out = RecentHold.overlay(live, frozen)
        assertFalse("x" in out.unread)
        assertEquals(5L, out.readAt["x"])
        assertEquals(7L, out.activeAt["x"])
        assertTrue("x" in out.running)
        assertFalse("x" in out.scheduledWaiting)
        assertSame("nothing to change: same snapshot", out, RecentHold.overlay(out, frozen))
        assertSame(live, RecentHold.overlay(live, null))
    }

    @Test fun `the list wires the hold into the section's input and captures from what it shows`() {
        val src = ProductionSources.read("ui/sessions/SessionListScreen.kt")
        assertTrue(src.contains("val recentHoldId = RecentHold.holdableId(selectedSessionId, recentSessionIds)"))
        assertTrue(src.contains("val recentRecapture by RecentHold.recaptures.collectAsState()"))
        assertTrue("opened from what is shown, explicit changes from the live store", src.contains(
            "val recentHold = RecentHold.step(\n        recentHoldState[0], recentHoldId, recentRecapture, unreadShownSnap[0],\n" +
                "        com.openminis.app.service.SessionUnreadStore.state.value,\n    ).also { recentHoldState[0] = it }.frozen"))
        assertTrue("old requests are not replayed when the list is created",
            src.contains("val recentHoldState = remember { arrayOf(RecentHold.State(seenSeq = RecentHold.recaptures.value.seq)) }"))
        assertTrue(src.contains("val unreadEffective = RecentHold.overlay(unreadSnapshot, recentHold)"))
        assertTrue(src.contains("sessions, folders, unreadEffective, unreadEnabled,"))
        assertTrue(src.contains("val snap = unreadEffective\n"))
        assertFalse("the section is never built from the raw store snapshot", src.contains("val snap = unreadSnapshot\n"))
        assertTrue("the shown snapshot follows every applied batch",
            src.contains("unreadSection = unreadTarget\n        unreadShownSnap[0] = targetSnap"))
        assertTrue(src.contains("if (unreadTarget == unreadSection) {\n            unreadShownSnap[0] = targetSnap"))
    }
}
