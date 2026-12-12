package com.openminis.app.widget

import androidx.room.Room
import com.openminis.app.data.db.AppDatabase
import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.WidgetSessionRow
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

/**
 * [FEAT-WIDGET-V1-ANDROID] The rows the "Chats" widget reads: which sessions,
 * in what order, and what happens when the read fails.
 */
@RunWith(RobolectricTestRunner::class)
class WidgetRecentQueryTest {

    private lateinit var db: AppDatabase

    @Before
    fun setUp() {
        db = Room.inMemoryDatabaseBuilder(RuntimeEnvironment.getApplication(), AppDatabase::class.java)
            .allowMainThreadQueries().build()
        WidgetRecentStore.resetForTest()
    }

    @After
    fun tearDown() {
        db.close()
        WidgetRecentStore.resetForTest()
    }

    private fun insert(
        id: String,
        updatedAt: Long,
        pinnedAt: Long? = null,
        parent: String? = null,
        title: String? = id,
        lastMessage: String? = "preview of $id",
        category: String? = null,
        folderId: String? = null,
    ) = runBlocking {
        db.chatDao().insertSession(
            ChatSessionEntity(
                id = id, title = title, modelId = "m", createdAt = updatedAt, updatedAt = updatedAt,
                category = category, lastMessage = lastMessage, pinnedAt = pinnedAt,
                folderId = folderId, parentSessionId = parent,
            ),
        )
    }

    private fun ids(limit: Int = WidgetRecentStore.LIMIT) =
        db.chatDao().recentSessionsForWidget(limit).map { it.id }

    @Test
    fun `newest first when nothing is pinned`() {
        insert("old", 100)
        insert("new", 300)
        insert("mid", 200)
        assertEquals(listOf("new", "mid", "old"), ids())
    }

    @Test
    fun `a pinned chat does not lead - only the time of the last change orders the rows`() {
        insert("recent", 900)
        insert("pin-early", updatedAt = 100, pinnedAt = 10)
        insert("pin-late", updatedAt = 50, pinnedAt = 20)
        insert("older", 800)
        assertEquals(listOf("recent", "older", "pin-early", "pin-late"), ids())
    }

    @Test
    fun `the chat that just got a message is first, above pinned and grouped chats`() {
        insert("pin", updatedAt = 500, pinnedAt = 999)
        insert("grouped-pin", updatedAt = 700, pinnedAt = 5, folderId = "f1")
        insert("grouped", 800, folderId = "f1")
        insert("just-now", 900)
        assertEquals(listOf("just-now", "grouped", "grouped-pin", "pin"), ids())
    }

    @Test
    fun `sub agent sessions are left out before the limit is applied`() {
        insert("parent", 100)
        // Three newer children: with the filter applied after the limit they
        // would use up both places and the widget would be empty.
        insert("child-1", 500, parent = "parent")
        insert("child-2", 400, parent = "parent")
        insert("child-3", 300, parent = "parent")
        insert("other", 200)
        assertEquals(listOf("other", "parent"), ids(limit = 2))
    }

    @Test
    fun `the limit caps the rows`() {
        repeat(30) { insert("s$it", updatedAt = it.toLong()) }
        val rows = ids()
        assertEquals(WidgetRecentStore.LIMIT, rows.size)
        assertEquals("s29", rows.first())
    }

    @Test
    fun `a row carries the columns the widget draws`() {
        insert("a", 123, pinnedAt = 7, title = "Trip plan", lastMessage = "Day 1", category = "travel", folderId = "f1")
        val row = db.chatDao().recentSessionsForWidget(1).single()
        assertEquals(WidgetSessionRow("a", "Trip plan", "Day 1", 123, 7, "f1", "travel"), row)
    }

    @Test
    fun `sessions with the same time keep a fixed order`() {
        insert("b", 100)
        insert("a", 100)
        assertEquals(listOf("a", "b"), ids())
    }

    @Test
    fun `no sessions is an empty list, not an error`() {
        assertTrue(ids().isEmpty())
    }

    // ---- [FEAT-WIDGET-V2-ANDROID] content types and scope ----

    private fun load(content: WidgetChatsData.Content, folder: String? = null, signals: WidgetChatsData.Signals = WidgetChatsData.Signals()) =
        WidgetChatsData.load(db.chatDao(), content, folder, signals)

    private fun addFolder(id: String, name: String = id) = runBlocking {
        db.chatDao().insertFolder(com.openminis.app.data.db.FolderEntity(id = id, name = name, createdAt = 1, updatedAt = 1))
    }

    @Test
    fun `recent in a group lists only that group's chats, newest first`() {
        addFolder("f1")
        insert("a", 100, folderId = "f1")
        insert("b", 300, folderId = "f1")
        insert("other", 900)
        insert("child", 950, folderId = "f1", parent = "a")
        assertEquals(listOf("b", "a"), load(WidgetChatsData.Content.RECENT, "f1").map { it.session.id })
    }

    @Test
    fun `a group that no longer exists falls back to all chats`() {
        insert("a", 100, folderId = "gone")
        insert("b", 300)
        assertEquals(listOf("b", "a"), load(WidgetChatsData.Content.RECENT, "gone").map { it.session.id })
    }

    @Test
    fun `pinned lists every pinned chat, grouped or not, newest pin first`() {
        addFolder("f1")
        insert("plain", 900)
        insert("pin-old", updatedAt = 800, pinnedAt = 10)
        insert("pin-grouped", updatedAt = 100, pinnedAt = 30, folderId = "f1")
        insert("pin-child", updatedAt = 950, pinnedAt = 99, parent = "plain")
        val rows = load(WidgetChatsData.Content.PINNED)
        assertEquals(listOf("pin-grouped", "pin-old"), rows.map { it.session.id })
        assertTrue(rows.all { it.pinned })
    }

    @Test
    fun `unfinished lists chats waiting for an answer first, then interrupted ones`() {
        insert("ask-old", 100)
        insert("ask-new", 300)
        insert("paused", 900)
        insert("both", 200)
        insert("fine", 950)
        insert("child-ask", 990, parent = "fine")
        val signals = WidgetChatsData.Signals(
            awaiting = setOf("ask-old", "ask-new", "both", "child-ask", "deleted-chat"),
            interrupted = setOf("paused", "both"),
        )
        val rows = load(WidgetChatsData.Content.UNFINISHED, signals = signals)
        assertEquals(listOf("ask-new", "both", "ask-old", "paused"), rows.map { it.session.id })
        assertEquals(
            listOf("pending_ask", "pending_ask", "pending_ask", "interrupted"),
            rows.map { it.reason!!.wire },
        )
    }

    @Test
    fun `nothing unfinished is an empty list and runs no query for ids`() {
        insert("a", 100)
        assertTrue(load(WidgetChatsData.Content.UNFINISHED).isEmpty())
    }

    @Test
    fun `rows carry the running, unread and pinned marks`() {
        insert("run", 300)
        insert("unread", 200)
        insert("both", 100, pinnedAt = 5)
        val signals = WidgetChatsData.Signals(running = setOf("run", "both"), unread = setOf("unread", "both"))
        val rows = load(WidgetChatsData.Content.RECENT, signals = signals).associateBy { it.session.id }
        assertEquals(WidgetChatsData.Dot.RUNNING, WidgetChatsData.dot(rows.getValue("run")))
        assertEquals(WidgetChatsData.Dot.UNREAD, WidgetChatsData.dot(rows.getValue("unread")))
        assertEquals("running wins over unread", WidgetChatsData.Dot.RUNNING, WidgetChatsData.dot(rows.getValue("both")))
        assertTrue(rows.getValue("both").pinned)
        assertFalse(rows.getValue("run").pinned)
    }

    @Test
    fun `no signals - as after a process restart - is no marks, not a failure`() {
        insert("a", 100)
        val row = load(WidgetChatsData.Content.RECENT).single()
        assertEquals(WidgetChatsData.Dot.NONE, WidgetChatsData.dot(row))
        assertNull(row.reason)
    }

    // ---- keeping the last rows ----

    private fun rows(vararg ids: String) = ids.map {
        WidgetChatsData.Row(WidgetSessionRow(it, it, null, 1, null, null, null))
    }

    @Test
    fun `a failed read keeps the last rows and marks them stale`() {
        val good = WidgetRecentStore.reload(7, { rows("a") }, now = 1_000)
        assertFalse(good.stale)
        assertEquals(1_000L, good.loadedAt)

        val failed = WidgetRecentStore.reload(7, { error("database is from a newer build") }, now = 2_000)
        assertTrue(failed.stale)
        assertEquals(listOf("a"), failed.rows.map { it.session.id })
        assertEquals("the time is the last GOOD read's", 1_000L, failed.loadedAt)

        val recovered = WidgetRecentStore.reload(7, { emptyList() }, now = 3_000)
        assertFalse(recovered.stale)
        assertTrue(recovered.rows.isEmpty())
    }

    @Test
    fun `a first read that fails shows nothing and no time`() {
        val failed = WidgetRecentStore.reload(7, { error("boom") }, now = 5)
        assertTrue(failed.stale)
        assertTrue(failed.rows.isEmpty())
        assertNull(failed.loadedAt)
    }

    @Test
    fun `each widget keeps its own rows`() {
        WidgetRecentStore.reload(1, { rows("recent") }, now = 1)
        WidgetRecentStore.reload(2, { rows("pinned") }, now = 1)
        WidgetRecentStore.reload(2, { error("boom") }, now = 2)
        assertEquals(listOf("recent"), WidgetRecentStore.snapshot(1).rows.map { it.session.id })
        assertFalse(WidgetRecentStore.snapshot(1).stale)
        assertTrue(WidgetRecentStore.snapshot(2).stale)
        WidgetRecentStore.forget(intArrayOf(2))
        assertTrue(WidgetRecentStore.snapshot(2).rows.isEmpty())
    }
}
