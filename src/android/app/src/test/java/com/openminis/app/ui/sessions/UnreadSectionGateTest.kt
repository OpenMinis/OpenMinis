package com.openminis.app.ui.sessions

import com.openminis.app.ProductionSources
import com.openminis.app.service.SessionUnreadStore
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * [PAR-261028-09] The Unread section shows only with more than 4 pinned chats
 * and groups, keeps no read rows while it cannot show, and lands changes in
 * batches (UnreadBatch).
 */
class UnreadSectionGateTest {

    private fun s(id: String, t: Double, pinned: Boolean = false, folder: String? = null, child: Boolean = false) =
        UnreadPartition.Session(id, t, pinned, folder, child)

    private fun folders(n: Int) = (1..n).map { UnreadPartition.Folder("F$it", "G$it") }

    private fun run(
        sessions: List<UnreadPartition.Session>,
        folders: List<UnreadPartition.Folder>,
        unread: Map<String, Double>,
        readAt: Map<String, Double> = emptyMap(),
        anchorCount: Int? = null,
        enabled: Boolean = true,
        search: Boolean = false,
    ) = UnreadPartition.partition(
        sessions, folders, unread, readAt, searchActive = search, enabled = enabled,
        maxVisible = 5, collapsed = false, showAll = false, anchorCount = anchorCount,
    )

    @Test
    fun `four pinned and groups is not enough, five is`() {
        val base = listOf(s("A", 10.0), s("P1", 20.0, pinned = true), s("P2", 21.0, pinned = true))
        assertNull("2 pins + 2 groups = 4", run(base, folders(2), mapOf("A" to 1.0)).section)
        val on = run(base, folders(3), mapOf("A" to 1.0)).section
        assertNotNull("2 pins + 3 groups = 5", on)
        assertEquals(listOf("A"), on!!.rows.map { it.id })
        assertEquals(4, UnreadPartition.ACTIVATION_THRESHOLD)
    }

    @Test
    fun `a pinned chat in a group counts once, with its group`() {
        val list = listOf(
            s("A", 10.0),
            s("P1", 20.0, pinned = true, folder = "F1"),
            s("P2", 21.0, pinned = true, folder = "F2"),
            s("P3", 22.0, pinned = true),
        )
        assertEquals(3 + 1, UnreadPartition.anchorCount(list, folders(3)))
        assertNull(run(list, folders(3), mapOf("A" to 1.0)).section)
        assertEquals(5, UnreadPartition.anchorCount(list + s("P4", 23.0, pinned = true), folders(3)))
    }

    @Test
    fun `a hidden sub agent chat does not count as a pin`() {
        val list = listOf(s("A", 10.0), s("K", 11.0, pinned = true, child = true))
        assertEquals(4, UnreadPartition.anchorCount(list, folders(4)))
    }

    @Test
    fun `below the gate there are no mirror rows and no kept read rows`() {
        val out = run(listOf(s("A", 1.0), s("B", 2.0)), folders(1), mapOf("A" to 5.0), readAt = mapOf("B" to 6.0))
        assertNull(out.section)
        assertTrue(out.mirroredIds.isEmpty())
    }

    @Test
    fun `the screen's count overrides counting the rows passed in`() {
        val list = listOf(s("A", 1.0))
        assertNull(run(list, emptyList(), mapOf("A" to 1.0), anchorCount = 4).section)
        assertNotNull(run(list, emptyList(), mapOf("A" to 1.0), anchorCount = 5).section)
    }

    @Test
    fun `switched off or searching hides it even above the gate`() {
        val list = listOf(s("A", 1.0))
        assertNull(run(list, emptyList(), mapOf("A" to 1.0), anchorCount = 9, enabled = false).section)
        assertNull(run(list, emptyList(), mapOf("A" to 1.0), anchorCount = 9, search = true).section)
    }

    // --- UnreadBatch ---

    private fun section(vararg rows: Pair<String, Boolean>, unreadIds: List<String>? = null) = UnreadPartition.Section(
        rows = rows.map { UnreadPartition.Row(it.first, UnreadPartition.Source.None, isRead = it.second) },
        hiddenCount = 0,
        totalUnread = rows.count { !it.second },
        readCount = rows.count { it.second },
        collapsed = false,
        unreadIds = unreadIds ?: rows.filter { !it.second }.map { it.first },
    )

    @Test
    fun `a new unread row is an arrival, a row already unread is not`() {
        val before = section("A" to false)
        val after = section("B" to false, "A" to false)
        assertEquals(setOf("B"), UnreadBatch.plan(before, after, reduceMotion = false).arrivals)
        assertEquals(setOf("A"), UnreadBatch.plan(null, section("A" to false), reduceMotion = false).arrivals)
    }

    @Test
    fun `a read row turning unread again arrives, one read does not`() {
        val p = UnreadBatch.plan(section("A" to true, "B" to false), section("A" to false, "B" to true), reduceMotion = false)
        assertEquals(setOf("A"), p.arrivals)
        assertFalse(p.crossfade)
    }

    @Test
    fun `a row shown from behind Show N More is not an arrival`() {
        val before = section("A" to false, unreadIds = listOf("A", "B"))
        val after = section("A" to false, "B" to false)
        assertTrue(UnreadBatch.plan(before, after, reduceMotion = false).arrivals.isEmpty())
    }

    @Test
    fun `reduce motion or more than 12 changed rows cross-fades`() {
        assertTrue(UnreadBatch.plan(null, section("A" to false), reduceMotion = true).crossfade)
        val twelve = section(*(1..12).map { "S$it" to false }.toTypedArray())
        assertFalse(UnreadBatch.plan(null, twelve, reduceMotion = false).crossfade)
        val thirteen = section(*(1..13).map { "S$it" to false }.toTypedArray())
        val p = UnreadBatch.plan(null, thirteen, reduceMotion = false)
        assertTrue(p.crossfade)
        assertTrue(p.arrivals.isEmpty())
    }

    @Test
    fun `changes wait 200 ms, and never more than 500 ms under a stream`() {
        assertEquals(200L, UnreadBatch.waitMs(pendingSinceMs = 1_000, nowMs = 1_000))
        assertEquals(200L, UnreadBatch.waitMs(pendingSinceMs = 1_000, nowMs = 1_250))
        assertEquals(50L, UnreadBatch.waitMs(pendingSinceMs = 1_000, nowMs = 1_450))
        assertEquals(0L, UnreadBatch.waitMs(pendingSinceMs = 1_000, nowMs = 2_000))
    }

    // --- SessionUnreadStore ---

    private var now = 5_000_000L

    @Before fun setUp() {
        // [FEAT-261107-09] These pin the Unread (v1) rules; Recent mode has RecentStoreTest.
        SessionUnreadStore.recentMode = false
        SessionUnreadStore.clock = { now }
        SessionUnreadStore.setRetainingReadRows(true)
        SessionUnreadStore.forget(SessionUnreadStore.state.value.let { it.unread.keys + it.readAt.keys })
    }

    @After fun tearDown() {
        SessionUnreadStore.setRetainingReadRows(true)
        SessionUnreadStore.debugSetRetentionSeconds(null)
        SessionUnreadStore.forget(SessionUnreadStore.state.value.let { it.unread.keys + it.readAt.keys })
        SessionUnreadStore.clock = { System.currentTimeMillis() }
        SessionUnreadStore.recentMode = com.openminis.app.ui.sessions.HomeSection.RECENT
    }

    @Test
    fun `without a section a read keeps no row, and turning it off drops kept ones`() {
        SessionUnreadStore.markUnread("A")
        SessionUnreadStore.markUnread("B")
        SessionUnreadStore.markRead("A")
        assertEquals(setOf("A"), SessionUnreadStore.state.value.readAt.keys)
        SessionUnreadStore.setRetainingReadRows(false)
        assertTrue(SessionUnreadStore.state.value.readAt.isEmpty())
        SessionUnreadStore.markRead("B")
        assertTrue("read while off: no readAt", SessionUnreadStore.state.value.readAt.isEmpty())
        assertTrue("the dot still clears", SessionUnreadStore.ids.value.isEmpty())
        SessionUnreadStore.markUnread("C")
        assertEquals(setOf("C"), SessionUnreadStore.ids.value)
    }

    @Test
    fun `debug retention of 20 s and a simulated return let a read row go`() {
        SessionUnreadStore.debugSetRetentionSeconds(20.0)
        assertEquals(20_000L, SessionUnreadStore.debugRetentionMs)
        SessionUnreadStore.markUnread("A")
        SessionUnreadStore.markRead("A")
        now += 10_000
        SessionUnreadStore.debugReturnToForeground()
        assertEquals("10 s: still kept", setOf("A"), SessionUnreadStore.state.value.readAt.keys)
        now += 15_000
        assertEquals("no timer: kept until a return", setOf("A"), SessionUnreadStore.state.value.readAt.keys)
        SessionUnreadStore.debugReturnToForeground()
        assertTrue("25 s: gone", SessionUnreadStore.state.value.readAt.isEmpty())
        SessionUnreadStore.debugSetRetentionSeconds(null)
        assertEquals(30 * 60_000L, SessionUnreadStore.debugRetentionMs)
    }

    /** Drift guard: the list reports the gate to the store and batches the section. */
    @Test
    fun `SessionListScreen gates on the anchor count and applies batches`() {
        val src = ProductionSources.read("ui/sessions/SessionListScreen.kt")
        // [FEAT-261115-17] Every pinned row counts, also while the Pinned section is folded.
        assertTrue(src.contains("val unreadAnchorCount = (if (pinnedFirst) groupedSessions.first().second.size else 0) + folderBlocks.size"))
        assertTrue(src.contains("SessionUnreadStore.setRetainingReadRows(retaining)"))
        // Not before the rows and groups load: the gate would read closed at a cold start.
        assertTrue(src.contains("if (unreadListMode && isInitialLoadComplete && unreadFoldersLoaded) {"))
        assertTrue(src.contains("anchorCount = unreadAnchorCount,"))
        assertTrue(src.contains("UnreadBatch.waitMs(unreadPendingSince[0], now)"))
        assertTrue(src.contains("listState.isScrollInProgress }.first { !it }"))
        // Appearing over a list at the top: scroll to the new first item, not past it.
        assertTrue(src.contains("if (atTop && appearing) listState.requestScrollToItem(0)"))
        // The section's items come first: folder anchors are offset by them.
        assertTrue(src.contains("var idx = unreadItemCount"))
    }
}
