package com.openminis.app.ui.sessions

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File

/**
 * [FEAT-261115-17] The Pinned section folds like Recent, but only for this
 * process: nothing is saved, so a new start shows it open.
 */
class PinnedSectionFoldTest {

    private val root = generateSequence(File("").absoluteFile) { it.parentFile }
        .first { File(it, "app/src/main/java/com/openminis/app").isDirectory }
    private fun source(path: String) = File(root, "app/src/main/java/com/openminis/app/$path").readText()

    private val pinned = listOf("PINNED" to listOf("a", "b", "c"))

    @Before
    @After
    fun freshProcess() = PinnedSectionFold.resetForTest()

    @Test
    fun `a new process starts open and a tap folds and unfolds`() {
        assertFalse(PinnedSectionFold.collapsed)
        assertEquals(pinned, PinnedSectionFold.drawn(pinned, listMode = true))
        PinnedSectionFold.toggle()
        assertTrue(PinnedSectionFold.collapsed)
        assertEquals("the header stays, the rows go", listOf("PINNED" to emptyList<String>()), PinnedSectionFold.drawn(pinned, listMode = true))
        PinnedSectionFold.toggle()
        assertEquals(pinned, PinnedSectionFold.drawn(pinned, listMode = true))
    }

    @Test
    fun `search and selection show the rows and the fold comes back after`() {
        PinnedSectionFold.toggle()
        assertEquals(pinned, PinnedSectionFold.drawn(pinned, listMode = false))
        assertTrue("still folded", PinnedSectionFold.collapsed)
        assertFalse(PinnedSectionFold.hides(listMode = false))
        assertTrue(PinnedSectionFold.hides(listMode = true))
    }

    @Test
    fun `nothing pinned draws nothing, folded or not`() {
        PinnedSectionFold.toggle()
        assertEquals(emptyList<Pair<String, List<String>>>(), PinnedSectionFold.drawn(emptyList<Pair<String, List<String>>>(), listMode = true))
    }

    @Test
    fun `the state is process memory - no preference, saved state or database`() {
        val fold = source("ui/sessions/PinnedSectionFold.kt")
        val code = fold.lines().filterNot { it.trim().startsWith("*") || it.trim().startsWith("/**") || it.trim().startsWith("//") }.joinToString("\n")
        listOf("SharedPreferences", "getAppearancePrefs", "rememberSaveable", "SavedStateHandle", "DataStore", "Dao", "edit()").forEach {
            assertFalse("$it in PinnedSectionFold", code.contains(it))
        }
        assertTrue(code.contains("var collapsed by mutableStateOf(false)"))
        // No key for it among the appearance preferences either.
        assertFalse(source("ui/settings/AppearanceScreen.kt").contains("pinnedSectionCollapsed", ignoreCase = true))
    }

    @Test
    fun `the list draws the folded group, counts the real one, and the header toggles`() {
        val screen = source("ui/sessions/SessionListScreen.kt")
        assertTrue(screen.contains("PinnedSectionFold.drawn(groupedSessions.take(1), listMode = !isSearchActive && !isSelecting)"))
        // The Recent section's activation still counts every pinned row.
        assertTrue(screen.contains("(if (pinnedFirst) groupedSessions.first().second.size else 0) + folderBlocks.size"))
        // The scroll-anchor indices are built from the drawn group, so they follow the fold.
        assertTrue(screen.contains("leadingDateGroups.forEach { (_, rows) -> idx += 1 + rows.size }"))
        assertTrue(screen.contains("collapsed = if (isSearchActive || isSelecting) null else PinnedSectionFold.collapsed"))
        assertTrue(screen.contains("onToggle = { PinnedSectionFold.toggle() }"))
        // One chevron for both sections: down when open, turned when folded.
        val header = screen.substringAfter("private fun SectionHeader(").substringBefore("// ─── Session Item")
        val recent = screen.substringAfter("private fun UnreadSectionHeader(").substringBefore("private fun UnreadShowMoreRow(")
        val chevron = ".rotate(if (collapsed) -90f else 0f)"
        assertTrue(header.contains(chevron) && recent.contains(chevron))
        assertTrue(header.contains("Icons.Filled.KeyboardArrowDown") && recent.contains("Icons.Filled.KeyboardArrowDown"))
        // Recent keeps its own saved fold.
        assertTrue(screen.contains("putBoolean(com.openminis.app.ui.settings.KEY_UNREAD_SECTION_COLLAPSED, !section.collapsed)"))
    }
}
