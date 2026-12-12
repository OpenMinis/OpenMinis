package com.openminis.app.ui.navigation

import com.openminis.app.data.session.SessionDeletionEvents
import com.openminis.app.ui.navigation.DeleteLanding.Landing
import com.openminis.app.ui.navigation.DeleteLanding.Row
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** [FIX-261127-03] Two-pane: where the detail lands when its chat is deleted. */
class DeleteLandingTest {
    private val now = 10_000_000_000L
    private val fresh = now - 60_000L                       // 1 min ago
    private val stale = now - DeleteLanding.AUTO_FRESH_MS - 1 // just past 15 min

    private val modes = listOf(
        DeleteLanding.MODE_AUTO, DeleteLanding.MODE_LAST_SESSION,
        DeleteLanding.MODE_NEW_CHAT, DeleteLanding.MODE_HOME,
    )

    private fun decide(
        mode: Int,
        visible: List<Row>,
        shown: String? = "dead",
        deleted: Set<String> = setOf("dead"),
        twoPane: Boolean = true,
    ) = DeleteLanding.decide(twoPane, shown, deleted, mode, visible, now)

    @Test
    fun `each mode with a visible chat left`() {
        val visible = listOf(Row("dead", fresh), Row("a", fresh), Row("b", fresh))
        assertEquals(Landing.Open("a"), decide(DeleteLanding.MODE_AUTO, visible))
        assertEquals(Landing.Open("a"), decide(DeleteLanding.MODE_LAST_SESSION, visible))
        assertEquals(Landing.NewChat, decide(DeleteLanding.MODE_NEW_CHAT, visible))
        assertEquals(Landing.Home, decide(DeleteLanding.MODE_HOME, visible))
    }

    @Test
    fun `each mode with no visible chat left`() {
        for (visible in listOf(emptyList(), listOf(Row("dead", fresh)))) {
            assertEquals(Landing.Home, decide(DeleteLanding.MODE_AUTO, visible))
            assertEquals(Landing.Home, decide(DeleteLanding.MODE_LAST_SESSION, visible))
            assertEquals(Landing.NewChat, decide(DeleteLanding.MODE_NEW_CHAT, visible))
            assertEquals(Landing.Home, decide(DeleteLanding.MODE_HOME, visible))
        }
    }

    @Test
    fun `auto opens a new chat when the first visible chat is older than 15 minutes`() {
        assertEquals(Landing.NewChat, decide(DeleteLanding.MODE_AUTO, listOf(Row("a", stale), Row("b", fresh))))
        // Last Session has no age rule.
        assertEquals(Landing.Open("a"), decide(DeleteLanding.MODE_LAST_SESSION, listOf(Row("a", stale))))
        // Exactly at the edge is stale (cold start uses `< threshold` for fresh).
        val edge = now - DeleteLanding.AUTO_FRESH_MS
        assertEquals(Landing.NewChat, decide(DeleteLanding.MODE_AUTO, listOf(Row("a", edge))))
    }

    @Test
    fun `an unknown mode behaves like auto, the default`() {
        assertEquals(Landing.Open("a"), decide(7, listOf(Row("a", fresh))))
        assertEquals(Landing.NewChat, decide(-1, listOf(Row("a", stale))))
    }

    @Test
    fun `a chat in a collapsed folder is never picked - no folder is opened`() {
        val order = DeleteLanding.visibleOrder(
            pinned = emptyList(),
            folders = listOf(
                true to listOf(Row("in-collapsed", fresh)),
                false to listOf(Row("in-open", fresh)),
            ),
            dated = listOf(Row("dated", fresh)),
        )
        assertEquals(listOf("in-open", "dated"), order.map { it.id })
        assertEquals(Landing.Open("in-open"), decide(DeleteLanding.MODE_LAST_SESSION, order))
        // Every folder collapsed and nothing else: Home, not a folder member.
        val allFolded = DeleteLanding.visibleOrder(
            emptyList(), listOf(true to listOf(Row("x", fresh)), true to listOf(Row("y", fresh))), emptyList(),
        )
        assertTrue(allFolded.isEmpty())
        for (m in listOf(DeleteLanding.MODE_AUTO, DeleteLanding.MODE_LAST_SESSION)) {
            assertEquals(Landing.Home, decide(m, allFolded))
        }
    }

    @Test
    fun `sidebar order is pinned, open folders, then dates`() {
        val order = DeleteLanding.visibleOrder(
            pinned = listOf(Row("p", fresh)),
            folders = listOf(false to listOf(Row("f", fresh))),
            dated = listOf(Row("d", fresh)),
        )
        assertEquals(listOf("p", "f", "d"), order.map { it.id })
    }

    @Test
    fun `rows deleted in the same batch and drafts are skipped`() {
        val visible = listOf(Row("dead", fresh), Row("also", fresh), Row("__new__x", fresh), Row("ok", fresh))
        assertEquals(
            Landing.Open("ok"),
            decide(DeleteLanding.MODE_LAST_SESSION, visible, deleted = setOf("dead", "also")),
        )
    }

    @Test
    fun `deleting a chat that is not shown moves nothing`() {
        val visible = listOf(Row("a", fresh))
        for (m in modes) {
            assertEquals(Landing.Stay, decide(m, visible, shown = "a", deleted = setOf("other")))
            assertEquals(Landing.Stay, decide(m, visible, shown = null))
            assertEquals(Landing.Stay, decide(m, visible, shown = "__new__draft"))
        }
    }

    @Test
    fun `one pane stays on the list whatever the setting`() {
        for (m in modes) {
            assertEquals(Landing.Stay, decide(m, listOf(Row("a", fresh)), twoPane = false))
        }
    }

    @Test
    fun `empty-chat cleanup on exit is not announced, user deletes are`() {
        assertFalse(SessionDeletionEvents.announces(SessionDeletionEvents.REASON_EMPTY_ON_EXIT))
        for (r in listOf("list-single", "list-multi", "folder-delete", "storage-multi", "debug-rpc")) {
            assertTrue(r, SessionDeletionEvents.announces(r))
        }
    }

    @Test
    fun `deleted set keeps the newest ids within its bound`() {
        val many = (1..SessionDeletionEvents.MAX_REMEMBERED + 5).map { "s$it" }
        val merged = SessionDeletionEvents.merge(emptySet(), many)
        assertEquals(SessionDeletionEvents.MAX_REMEMBERED, merged.size)
        assertTrue("s${many.size}" in merged)
        assertFalse("s1" in merged)
    }

    private fun src(rel: String): String =
        listOf("src/main/java/com/openminis/app", "app/src/main/java/com/openminis/app")
            .map { File("$it/$rel") }.first { it.exists() }.readText()

    @Test
    fun `scaffold lands per the setting from the deleted set and never opens a folder`() {
        val s = src("ui/navigation/ChatSplitScaffold.kt")
        val start = s.indexOf("LaunchedEffect(deletedSessionIds, currentSessionId, twoPane)")
        assertTrue(start > 0)
        val end = s.indexOf("[T-android-share-routing] Route an incoming share", start)
        val body = s.substring(start, end)
        assertTrue(body.contains("if (!twoPane) return@LaunchedEffect"))
        assertTrue(body.contains("KEY_LAUNCH_SESSION"))
        assertTrue(body.contains("DeleteLanding.decide("))
        assertTrue(body.contains("navigator.navigateTo(ListDetailPaneScaffoldRole.List)"))
        assertTrue(body.contains("DeleteLanding.Landing.NewChat -> openNewDraft()"))
        for (forbidden in listOf("expandedFolder", "toggleFolder", "expandFolder")) {
            assertFalse(forbidden, body.contains(forbidden))
        }
        assertTrue(s.contains("onVisibleSessions = { visibleSessions = it },"))
    }

    @Test
    fun `every delete funnel publishes, batches publish once`() {
        val d = src("data/session/SessionDeleter.kt")
        assertTrue(d.contains("if (announce && SessionDeletionEvents.announces(reason)) SessionDeletionEvents.markDeleted(ids)"))
        val vm = src("ui/sessions/SessionListViewModel.kt")
        assertEquals(2, Regex("""announce = false\)\.deletedIds""").findAll(vm).count())
        assertEquals(2, Regex("""SessionDeletionEvents\.markDeleted\(deleted\)""").findAll(vm).count())
    }
}
