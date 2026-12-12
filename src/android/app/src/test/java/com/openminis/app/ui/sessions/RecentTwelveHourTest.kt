package com.openminis.app.ui.sessions

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FEAT-261127-RECENT12H] The Recent section on Android: members active in
 * the last 12 hours (plus unread / running / kept chats, as before), at most
 * [HomeSection.RECENT_CAP] rows, except that every row of the last hour shows
 * however many there are. Order is the spec's. All times in seconds.
 */
class RecentTwelveHourTest {

    private val now = 1_000_000.0
    private val minute = 60.0
    private val hour = 60 * minute

    private fun section(
        activeAt: Map<String, Double>,
        unread: Map<String, Double> = emptyMap(),
        running: Set<String> = emptySet(),
        keep: Set<String> = emptySet(),
        showAll: Boolean = false,
        at: Double? = now,
        maxVisible: Int = 5,
    ): UnreadPartition.Section? {
        val ids = (activeAt.keys + unread.keys + running).toList()
        return UnreadPartition.partitionRecent(
            sessions = ids.map { UnreadPartition.Session(it, 0.0) },
            folders = emptyList(),
            unread = unread, activeAt = activeAt, running = running,
            searchActive = false, enabled = true, maxVisible = maxVisible,
            collapsed = false, showAll = showAll, anchorCount = 10,
            now = at, keep = keep,
        ).section
    }

    private fun shown(s: UnreadPartition.Section?) = s!!.rows.map { it.id }

    /** [n] chats named p0.. active [start] ago, one minute apart, newest first. */
    private fun active(prefix: String, n: Int, start: Double) =
        (0 until n).associate { "$prefix$it" to now - start - it * minute }

    @Test fun `12 hour boundary - a chat leaves exactly 12 hours after its last activity`() {
        val s = section(mapOf("in" to now - 12 * hour + 1, "out" to now - 12 * hour, "older" to now - 13 * hour))
        assertEquals(listOf("in"), shown(s))
        assertEquals(0, s!!.hiddenCount)
        assertEquals("a dropped chat is not behind Show N More", 1, s.readCount)
    }

    @Test fun `more than 10 in the last hour all show, nothing of the hour is cut`() {
        val s = section(active("h", 13, 1 * minute) + active("d", 4, 2 * hour))
        assertEquals((0 until 13).map { "h$it" }, shown(s))
        assertEquals("the older 12-hour rows go behind Show N More", 4, s!!.hiddenCount)
    }

    @Test fun `fewer than 10 in the last hour are topped up to 10 by the 12-hour rows, in order`() {
        val s = section(active("h", 3, 1 * minute) + active("d", 9, 2 * hour))
        assertEquals((0 until 3).map { "h$it" } + (0 until 7).map { "d$it" }, shown(s))
        assertEquals(2, s!!.hiddenCount)
    }

    @Test fun `the hour boundary - exactly an hour ago is a 12-hour row`() {
        val s = section(active("h", 10, 30 * minute) + mapOf("edge" to now - hour, "x" to now - hour + 1))
        // 11 rows within the hour show; "edge" is past it and the cap is full.
        assertEquals((0 until 10).map { "h$it" } + "x", shown(s))
        assertEquals(1, s!!.hiddenCount)
    }

    @Test fun `exactly 10 members show all 10, nothing hidden`() {
        val s = section(active("h", 4, 1 * minute) + active("d", 6, 3 * hour))
        assertEquals(10, shown(s).size)
        assertEquals(0, s!!.hiddenCount)
        val t = section(active("d", 10, 3 * hour))
        assertEquals(10, shown(t).size)
        assertEquals(0, t!!.hiddenCount)
    }

    @Test fun `an empty list has no section`() {
        assertNull(section(emptyMap()))
        assertNull("everything older than 12 hours", section(mapOf("a" to now - 20 * hour)))
    }

    @Test fun `unread, running and kept chats stay members past 12 hours and fill like the rest`() {
        val s = section(
            activeAt = mapOf("r" to now - 20 * hour, "k" to now - 30 * hour, "old" to now - 13 * hour) + active("h", 2, 1 * minute),
            unread = mapOf("u" to now - 40 * hour),
            running = setOf("r"),
            keep = setOf("k"),
        )
        // Spec order: unread first, then by activity.
        assertEquals(listOf("u", "h0", "h1", "r", "k"), shown(s))
        assertEquals(1, s!!.totalUnread)
    }

    @Test fun `an unread row of the last hour counts by its unread time and is never cut`() {
        val unread = (0 until 12).associate { "u$it" to now - it * minute }
        val s = section(activeAt = unread + active("d", 2, 2 * hour), unread = unread)
        assertEquals((0 until 12).map { "u$it" }, shown(s))
        assertEquals(2, s!!.hiddenCount)
    }

    @Test fun `an old unread row loses its place to rows of the last hour once the cap is full`() {
        val s = section(
            // A later reply moved its activity, but an unread row counts by its unread time.
            activeAt = active("h", 10, 1 * minute) + mapOf("u" to now - 30.0),
            unread = mapOf("u" to now - 5 * hour),
        )
        assertEquals((0 until 10).map { "h$it" }, shown(s))
        assertEquals(1, s!!.hiddenCount)
        assertEquals("the header still counts it", 1, s.totalUnread)
    }

    @Test fun `Show N More shows every member`() {
        val s = section(active("h", 3, 1 * minute) + active("d", 9, 2 * hour), showAll = true)
        assertEquals(12, shown(s).size)
        assertEquals(0, s!!.hiddenCount)
    }

    @Test fun `without now the shared spec rule (maxVisible, no 12-hour drop) is unchanged`() {
        val s = section(active("d", 8, 20 * hour), at = null, maxVisible = 3)
        assertEquals(listOf("d0", "d1", "d2"), shown(s))
        assertEquals(5, s!!.hiddenCount)
    }

    @Test fun `recentVisible is a pure function of now`() {
        val times = listOf(now - 10, now - 2 * hour, now + 5)
        assertEquals(listOf(0, 2), UnreadPartition.recentVisible(times.indices.toList(), { times[it] }, now, cap = 1))
        assertEquals(listOf(0, 1, 2), UnreadPartition.recentVisible(times.indices.toList(), { times[it] }, now, cap = 3))
        assertEquals(emptyList<Int>(), UnreadPartition.recentVisible(emptyList<Int>(), { 0.0 }, now))
    }

    @Test fun `the next recompute is when the earliest row leaves the hour`() {
        assertEquals(now + 10 * minute, UnreadPartition.nextHourBoundary(listOf(now - 10 * minute, now - 50 * minute, now - 2 * hour), now)!!, 0.0)
        assertNull(UnreadPartition.nextHourBoundary(listOf(now - 2 * hour), now))
        assertNull(UnreadPartition.nextHourBoundary(emptyList(), now))
    }

    @Test fun `the store keeps 12 hours, the list passes now and the kept chats, the shared window stays an hour`() {
        assertEquals(12 * hour, HomeSection.RECENT_KEEP_SECONDS, 0.0)
        assertEquals(hour, HomeSection.RECENT_WINDOW_SECONDS, 0.0)
        assertEquals(10, HomeSection.RECENT_CAP)
        val store = ProductionSources.read("service/SessionUnreadStore.kt")
        assertTrue(store.contains("if (recentMode) HomeSection.RECENT_KEEP_SECONDS else UnreadRetention.DEFAULT_SECONDS"))
        val list = ProductionSources.read("ui/sessions/SessionListScreen.kt")
        assertTrue(list.contains("now = System.currentTimeMillis() / 1000.0,"))
        assertTrue(list.contains("keep = snap.scheduledWaiting + listOfNotNull(recentHold?.id),"))
        assertTrue(list.contains("unread = snap.unread.mapValues { it.value / 1000.0 },"))
        assertTrue(list.contains("unreadListMode, unreadAnchorCount, recentClockTick,"))
    }
}
