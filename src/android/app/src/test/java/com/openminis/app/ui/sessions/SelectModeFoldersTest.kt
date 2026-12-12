package com.openminis.app.ui.sessions

import com.openminis.app.data.db.ChatSessionEntity
import com.openminis.app.data.db.FolderEntity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** [PAR-261117-01] Folders in select mode (iOS FEAT-261117-02). */
class SelectModeFoldersTest {
    private val members = listOf("a-0", "a-1", "a-2")

    @Test fun `the rule is in force in select mode outside a result set only`() {
        assertTrue(SelectModeFolders.applies(isSelecting = true, searchResultsActive = false))
        assertFalse(SelectModeFolders.applies(isSelecting = true, searchResultsActive = true))
        assertFalse(SelectModeFolders.applies(isSelecting = false, searchResultsActive = false))
    }

    @Test fun `every folder starts folded and the arrow opens any number of them`() {
        var open = emptySet<String>()
        assertTrue(SelectModeFolders.collapsed("a", open))
        open = SelectModeFolders.afterArrowTap(open, "a")
        open = SelectModeFolders.afterArrowTap(open, "b")
        assertFalse(SelectModeFolders.collapsed("a", open))
        assertFalse(SelectModeFolders.collapsed("b", open))
        open = SelectModeFolders.afterArrowTap(open, "a")
        assertTrue(SelectModeFolders.collapsed("a", open))
        assertFalse(SelectModeFolders.collapsed("b", open))
    }

    @Test fun `the circle selects the whole folder and keeps what is selected outside it`() {
        val after = SelectModeFolders.afterCircleTap(setOf("x", "a-1"), members)
        assertEquals(setOf("x", "a-0", "a-1", "a-2"), after)
        assertTrue(SelectModeFolders.ticked(members, after))
        assertEquals(setOf("x"), SelectModeFolders.afterCircleTap(after, members))
    }

    @Test fun `the count and the tick follow the members picked one by one`() {
        assertEquals("0/3", SelectModeFolders.countLabel(members, emptySet()))
        assertEquals("1/3", SelectModeFolders.countLabel(members, setOf("a-1", "x")))
        assertFalse(SelectModeFolders.ticked(members, setOf("a-0", "a-1")))
        assertEquals("3/3", SelectModeFolders.countLabel(members, members.toSet()))
        assertTrue(SelectModeFolders.ticked(members, members.toSet() + "x"))
    }

    @Test fun `an empty folder is never ticked and its circle changes nothing`() {
        assertFalse(SelectModeFolders.ticked(emptyList(), setOf("x")))
        assertEquals(setOf("x"), SelectModeFolders.afterCircleTap(setOf("x"), emptyList()))
        assertEquals("0/0", SelectModeFolders.countLabel(emptyList(), setOf("x")))
    }

    private fun blocks(selectOpen: Set<String>?, saved: String? = "a", n: Int = 45) = partitionByFolder(
        sessions = listOf("a", "b").flatMap { fid ->
            (0 until n).map { i ->
                ChatSessionEntity(id = "$fid-$i", modelId = "m", createdAt = 0, updatedAt = 10_000L - i, folderId = fid)
            }
        },
        folders = listOf("a", "b").map { FolderEntity(id = it, name = "F-$it", createdAt = 0, updatedAt = 0) },
        expandedFolderId = saved,
        showAllMembers = selectOpen != null,
        selectExpandedFolderIds = selectOpen,
    ).first.associateBy { it.folder.id }

    @Test fun `in select mode the saved open folder is folded too, and still holds every member`() {
        val b = blocks(selectOpen = emptySet())
        assertTrue(b.getValue("a").isCollapsed)
        assertTrue(b.getValue("b").isCollapsed)
        assertEquals(emptyList<String>(), b.getValue("a").ids)
        assertEquals(45, b.getValue("a").memberIds.size)
    }

    @Test fun `a folder opened in select mode lists every member, no paging, and two can be open`() {
        val b = blocks(selectOpen = setOf("a", "b"), saved = null)
        assertEquals(45, b.getValue("a").ids.size)
        assertEquals(0, b.getValue("a").hiddenCount)
        assertEquals(45, b.getValue("b").ids.size)
    }

    @Test fun `outside select mode the saved fold is what it was`() {
        val b = blocks(selectOpen = null)
        assertFalse(b.getValue("a").isCollapsed)
        assertTrue(b.getValue("b").isCollapsed)
        assertEquals(20, b.getValue("a").ids.size)
        assertEquals(45, b.getValue("a").memberIds.size)
    }

    @Test fun `wiring - a fold of its own, reset with select mode, and the card's two taps`() {
        val dir = File("src/main/java/com/openminis/app/ui/sessions")
        val vm = File(dir, "SessionListViewModel.kt").readText()
        assertTrue(vm.contains("isSelecting.collect { selectExpandedFolderIds.value = emptySet() }"))
        assertTrue(vm.contains("SelectModeFolders.afterArrowTap(it, folderId)"))
        assertTrue(vm.contains("SelectModeFolders.afterCircleTap(it, memberIds)"))
        // Never saved: the state is not written to preferences.
        assertFalse(Regex("put\\w+\\([^)]*selectExpanded").containsMatchIn(vm))
        val screen = File(dir, "SessionListScreen.kt").readText()
        assertTrue(screen.contains("SelectModeFolders.applies(isSelecting, searchResultsActive)"))
        assertTrue(screen.contains("onTap = { if (selecting) currentSelectToggle() else currentToggle() }"))
        assertTrue(screen.contains("onClick = onSelectFoldToggle"))
        assertTrue(screen.contains("selectCount != null -> \"\${selectCount.first}/\${selectCount.second}\""))
        for (suffix in listOf("", "-zh", "-zh-rTW")) {
            assertTrue(File("src/main/res/values$suffix/strings.xml").readText().contains("name=\"group_select_count_spoken\""))
        }
    }
}
