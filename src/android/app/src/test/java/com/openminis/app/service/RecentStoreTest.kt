package com.openminis.app.service

import com.openminis.app.ProductionSources
import com.openminis.app.ui.sessions.HomeSection
import com.openminis.app.ui.sessions.UnreadBatch
import com.openminis.app.ui.sessions.UnreadPartition
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [FEAT-261107-09] SessionUnreadStore in Recent mode follows RecentRetention
 * (spec v2): a local activity time per chat, the running set, and expiry
 * [window] after the last activity unless the chat is unread or running.
 * [FEAT-261127-RECENT12H] The window is 12 hours on Android (an hour before).
 */
class RecentStoreTest {

    private var now = 10_000_000L
    private val minute = 60_000L
    private val hour = 60 * minute
    private val window = 12 * hour

    @Before fun setUp() {
        SessionUnreadStore.recentMode = true
        SessionUnreadStore.clock = { now }
        SessionUnreadStore.setRetainingReadRows(true)
        reset()
    }

    @After fun tearDown() {
        reset()
        SessionUnreadStore.setRetainingReadRows(true)
        SessionUnreadStore.clock = { System.currentTimeMillis() }
        SessionUnreadStore.recentMode = HomeSection.RECENT
    }

    private fun reset() {
        SessionUnreadStore.setRunning(emptySet())
        SessionUnreadStore.setScheduledWaiting(emptySet())
        SessionUnreadStore.forget(state().let { it.unread.keys + it.readAt.keys + it.activeAt.keys })
    }

    private fun state() = SessionUnreadStore.state.value

    @Test
    fun `the window is twelve hours`() {
        assertEquals(window, SessionUnreadStore.retentionMs)
        SessionUnreadStore.debugSetRetentionSeconds(20.0)
        SessionUnreadStore.debugSetRetentionSeconds(null)
        assertEquals(window, SessionUnreadStore.debugRetentionMs)
    }

    @Test
    fun `unread and read move the activity, a second read does not, no readAt is kept`() {
        SessionUnreadStore.markUnread("A")
        now += 5_000
        SessionUnreadStore.markUnread("A")
        assertEquals("first unread time kept", 10_000_000L, state().unread["A"])
        assertEquals("activity moves", 10_005_000L, state().activeAt["A"])
        now += 5_000
        SessionUnreadStore.markRead("A")
        assertEquals(10_010_000L, state().activeAt["A"])
        assertTrue("Recent mode keeps no readAt", state().readAt.isEmpty())
        now += 5_000
        SessionUnreadStore.markRead("A")
        assertEquals("re-opening never renews", 10_010_000L, state().activeAt["A"])
    }

    @Test
    fun `a read row leaves exactly twelve hours after its last activity`() {
        SessionUnreadStore.markUnread("A")
        SessionUnreadStore.markRead("A")
        now += window - 1
        SessionUnreadStore.expireRead()
        assertTrue("A" in state().activeAt)
        now += 1
        SessionUnreadStore.expireRead()
        assertTrue("A" !in state().activeAt)
    }

    @Test
    fun `local activity renews the hour`() {
        SessionUnreadStore.markActive("B")
        now += 50 * minute
        SessionUnreadStore.markActive("B")
        now += 20 * minute
        SessionUnreadStore.expireRead()
        assertEquals(10_000_000L + 50 * minute, state().activeAt["B"])
    }

    @Test
    fun `runs bump activity at start and end, and a running chat never expires`() {
        SessionUnreadStore.setRunning(setOf("A"))
        assertEquals(setOf("A"), state().running)
        assertEquals(10_000_000L, state().activeAt["A"])
        now += window + hour
        SessionUnreadStore.expireRead()
        assertTrue("running: kept past the window", "A" in state().activeAt)
        SessionUnreadStore.setRunning(emptySet())
        assertEquals("runEnd bumps", now, state().activeAt["A"])
        now += window
        SessionUnreadStore.expireRead()
        assertTrue("A" !in state().activeAt)
    }

    /**
     * [FIX-261124-06] A chat only waiting for its scheduled task stays in
     * Recent for the whole wait but is not running: no run start / end bump,
     * no running style. One Recent has not listed yet gets an activity time.
     */
    @Test
    fun `a scheduled wait keeps the chat in Recent without running it`() {
        SessionUnreadStore.markActive("A")
        now += 10 * minute
        SessionUnreadStore.setScheduledWaiting(setOf("A", "B"))
        assertTrue("not running", state().running.isEmpty())
        assertEquals("a listed chat keeps its place", 10_000_000L, state().activeAt["A"])
        assertEquals("an unlisted waiting chat enters Recent", now, state().activeAt["B"])
        now += window + hour
        SessionUnreadStore.expireRead()
        assertTrue("kept for the whole wait", "A" in state().activeAt && "B" in state().activeAt)
        SessionUnreadStore.setScheduledWaiting(emptySet())
        assertEquals("the wait ending is no activity", 10_000_000L, state().activeAt["A"])
        SessionUnreadStore.expireRead()
        assertTrue("then it expires as usual", "A" !in state().activeAt && "B" !in state().activeAt)
    }

    @Test
    fun `a fire spins, then the chat waits again without a second bump`() {
        SessionUnreadStore.setScheduledWaiting(setOf("A"))
        val entered = state().activeAt["A"]
        now += minute
        SessionUnreadStore.setScheduledWaiting(emptySet())
        SessionUnreadStore.setRunning(setOf("A"))          // the fire runs
        assertEquals("run start bumps", now, state().activeAt["A"])
        now += minute
        SessionUnreadStore.setRunning(emptySet())
        SessionUnreadStore.setScheduledWaiting(setOf("A"))  // waits for the next fire
        assertEquals("run end bumps, waiting again does not", now, state().activeAt["A"])
        assertTrue(entered != null && state().running.isEmpty())
    }

    @Test
    fun `an unread chat never expires`() {
        SessionUnreadStore.markUnread("A")
        now += window + hour
        SessionUnreadStore.onBackground()
        SessionUnreadStore.onForeground()
        assertTrue("A" in state().unread && "A" in state().activeAt)
    }

    @Test
    fun `undo leaves the Mark All time in activeAt`() {
        SessionUnreadStore.markUnread("A")
        now += 1_000
        val cleared = SessionUnreadStore.markAllRead()
        assertEquals(10_001_000L, state().activeAt["A"])
        SessionUnreadStore.restoreUnread(cleared)
        assertEquals(mapOf("A" to 10_000_000L), state().unread)
        assertEquals(10_001_000L, state().activeAt["A"])
    }

    @Test
    fun `without a section nothing is recorded, and turning it off drops activity`() {
        SessionUnreadStore.markActive("A")
        SessionUnreadStore.setRetainingReadRows(false)
        assertTrue(state().activeAt.isEmpty())
        SessionUnreadStore.markActive("B")
        SessionUnreadStore.setRunning(setOf("C"))
        assertTrue(state().activeAt.isEmpty())
        assertEquals("running is still tracked", setOf("C"), state().running)
    }

    @Test
    fun `forget drops a deleted chat's activity`() {
        SessionUnreadStore.markActive("A")
        SessionUnreadStore.forget(listOf("A"))
        assertTrue(state().activeAt.isEmpty())
    }

    @Test
    fun `a running row that is not unread is no arrival`() {
        val before = UnreadPartition.Section(emptyList(), 0, 0, 0, false)
        val after = UnreadPartition.Section(
            rows = listOf(UnreadPartition.Row("A", UnreadPartition.Source.None, isRunning = true),
                UnreadPartition.Row("B", UnreadPartition.Source.None)),
            hiddenCount = 0, totalUnread = 1, readCount = 1, collapsed = false, unreadIds = listOf("B"),
        )
        assertEquals(setOf("B"), UnreadBatch.plan(before, after, reduceMotion = false).arrivals)
    }

    /** Drift guard: the wiring a unit test cannot reach. */
    @Test
    fun `the list, the renames and the run feed are wired`() {
        val list = ProductionSources.read("ui/sessions/SessionListScreen.kt")
        assertTrue(list.contains("if (HomeSection.RECENT) UnreadPartition.partitionRecent("))
        assertTrue(list.contains("running = snap.running,"))
        assertTrue(ProductionSources.read("ui/chat/ChatViewModel.kt").contains("SessionUnreadStore.markActive(sid)"))
        assertTrue(ProductionSources.read("ui/sessions/SessionListViewModel.kt").contains("SessionUnreadStore.markActive(id)"))
        val store = ProductionSources.read("service/SessionUnreadStore.kt")
        // [FIX-261124-06] Running follows the list spinner's set; a scheduled
        // wait only keeps the row.
        assertTrue(store.contains("SessionActivityTracker.spinningSessions.collect { setRunning(it) }"))
        assertTrue(store.contains("SessionActivityTracker.awaitingScheduleSessions.collect { setScheduledWaiting(it) }"))
        assertTrue(!store.contains("processingSessions.collect"))
    }
}
