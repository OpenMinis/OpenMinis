package com.openminis.app.ui.sessions

import com.openminis.app.ProductionSources
import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.FolderEntity
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261124-08] The scheduled-wait clock (FIX-261124-06) carries up to the
 * group tile like the running comet does: a COLLAPSED group with a member
 * only waiting for its own scheduled task shows the rows' still clock in the
 * tile's bottom-end corner. Open, the member rows show their own clocks and
 * the tile shows none. A working member's comet and the clock show together;
 * the answer-card and paused badges win the corner.
 */
class FolderScheduledBadgeTest {

    private fun folder(id: String) = FolderEntity(id = id, name = "F-$id", createdAt = 0, updatedAt = 0)

    private fun session(id: String, folderId: String?) =
        ChatSessionEntity(id = id, modelId = "m", createdAt = 0, updatedAt = 0, folderId = folderId)

    private fun blocks(
        waiting: Set<String> = emptySet(),
        active: Set<String> = emptySet(),
        paused: Set<String> = emptySet(),
        expanded: String? = null,
    ) = partitionByFolder(
        sessions = listOf(session("s1", "a"), session("s2", "a"), session("s3", "b")),
        folders = listOf(folder("a"), folder("b")),
        expandedFolderId = expanded,
        freshBadgedIds = paused,
        activeSessionIds = active,
        awaitingScheduleIds = waiting,
    ).first

    private fun List<FolderGroupBlock>.a() = first { it.folder.id == "a" }
    private fun List<FolderGroupBlock>.b() = first { it.folder.id == "b" }

    /** What the tile's corner chain draws for the clock (the render rule, see the guards below). */
    private fun FolderGroupBlock.showsClock() =
        isCollapsed && !anyAwaitingAnswer && !anyPaused && anyAwaitingSchedule

    // ── Data and the render rule ────────────────────────────────────────

    @Test fun `collapsed with a waiting member - clock`() {
        val a = blocks(waiting = setOf("s2")).a()
        assertTrue(a.isCollapsed && a.anyAwaitingSchedule)
        assertTrue(a.showsClock())
    }

    @Test fun `expanded with a waiting member - no clock on the tile`() {
        val a = blocks(waiting = setOf("s1"), expanded = "a").a()
        assertTrue("the flag is data, kept while open", a.anyAwaitingSchedule)
        assertFalse(a.showsClock())
    }

    @Test fun `a working member and a waiting one - comet and clock together`() {
        val a = blocks(waiting = setOf("s1"), active = setOf("s2")).a()
        assertTrue("comet", a.isCollapsed && a.anyActive)
        assertTrue("clock", a.showsClock())
    }

    @Test fun `one member working with its own task planned - comet and clock together`() {
        // [FIX-261125-04] The waiting set now keeps a working member with a
        // planned task, so the folded card keeps its clock beside the comet.
        val a = blocks(waiting = setOf("s1"), active = setOf("s1")).a()
        assertTrue("comet", a.isCollapsed && a.anyActive)
        assertTrue("clock", a.showsClock())
        // A member on its one-shot's only run is not in the set: comet only.
        val b = blocks(waiting = emptySet(), active = setOf("s1")).a()
        assertTrue(b.anyActive && !b.showsClock())
    }

    @Test fun `a paused member and a waiting one - paused wins the corner`() {
        val a = blocks(waiting = setOf("s1"), paused = setOf("s2")).a()
        assertTrue(a.anyPaused && a.anyAwaitingSchedule)
        assertFalse(a.showsClock())
    }

    @Test fun `no member waiting - no clock`() {
        val bs = blocks(waiting = setOf("s1"))
        assertFalse(bs.b().anyAwaitingSchedule)
        blocks().forEach { assertFalse(it.anyAwaitingSchedule) }
        blocks(waiting = setOf("orphan")).forEach { assertFalse(it.anyAwaitingSchedule) }
    }

    // ── Source guards: what the unit above cannot render ────────────────

    private val list = ProductionSources.read("ui/sessions/SessionListScreen.kt")

    @Test fun `the tile's clock branch is collapsed-only and last in the corner chain`() {
        val answer = list.indexOf("if (block.isCollapsed && block.anyAwaitingAnswer) {")
        val paused = list.indexOf("} else if (block.isCollapsed && block.anyPaused) {")
        val clock = list.indexOf("} else if (block.isCollapsed && block.anyAwaitingSchedule) {")
        assertTrue(answer in 0 until paused && paused < clock)
        // The whole branch, up to the chain's closing brace.
        val branch = list.substring(clock).substringBefore("\n                }\n")
        assertTrue(branch.contains("ScheduledWaitingBadge(\n                        modifier = Modifier.align(Alignment.BottomEnd),\n                        ringColor = folderFillColor(),"))
        assertFalse("no clock branch without the collapse condition",
            Regex("""if \(\s*block\.anyAwaitingSchedule""").containsMatchIn(list))
    }

    @Test fun `the comet does not depend on the clock`() {
        assertTrue(list.contains("loadingColor = if (block.isCollapsed && block.anyActive) groupLoadingColor(block.activeCategory) else null,"))
    }

    @Test fun `the screen passes the waiting set into the partition`() {
        assertTrue(list.contains("val awaitingScheduleIds by SessionActivityTracker.awaitingScheduleSessions.collectAsState()"))
        assertTrue(list.contains("                awaitingScheduleIds = awaitingScheduleIds,"))
        assertTrue(list.contains("anyAwaitingSchedule = awaitingScheduleIds.isNotEmpty() && m.any { it.id in awaitingScheduleIds },"))
    }

    @Test fun `the mini-bar (an open group's stand-in header) shows no clock`() {
        val bar = list.substringAfter("// The mini-bar stands in for the header").substringBefore("Icons.Default.KeyboardArrowUp")
        assertFalse(bar.contains("ScheduledWaitingBadge") || bar.contains("anyAwaitingSchedule"))
    }
}
