package com.openminis.app.ui.sessions

import com.openminis.app.data.db.ChatSessionEntity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** [PAR-261117-01] The chat list's two search modes (iOS FEAT-261117-01). */
class SessionSearchModeTest {
    private fun chat(id: String, title: String?, last: String? = null) =
        ChatSessionEntity(id = id, title = title, modelId = "m", createdAt = 0, updatedAt = 0, lastMessage = last)

    private val chats = listOf(
        chat("a", "Trip to Kyoto", "Book the ryokan"),
        chat("b", "Budget", "the kyoto hotel is 100% booked"),
        chat("c", null, null),
        chat("d", "Recipes", "soy_sauce and mirin"),
    )

    private fun ids(q: String) = SessionQuickFilter.filter(chats, q).map { it.session.id }

    @Test fun `the default is the full text search and an unknown value falls back to it`() {
        assertEquals(SessionSearchMode.FULL_TEXT, SessionSearchMode.fromKey(null))
        assertEquals(SessionSearchMode.FULL_TEXT, SessionSearchMode.fromKey("nonsense"))
        assertEquals(SessionSearchMode.QUICK, SessionSearchMode.fromKey("quick"))
        assertEquals(SessionSearchMode.FULL_TEXT, SessionSearchMode.fromKey("fullText"))
        assertEquals("sessionList.searchMode", SessionSearchMode.PREF_KEY)
    }

    @Test fun `quick filter matches the title or the last message, ignoring case, in list order`() {
        assertEquals(listOf("a", "b"), ids("KYOTO"))
        assertEquals(listOf("a"), ids("ryokan"))
        assertEquals(listOf("d"), ids("recipes"))
    }

    @Test fun `any one keyword is enough`() {
        assertEquals(listOf("a", "b", "d"), ids("ryokan budget mirin"))
    }

    @Test fun `a last-message match carries that line, a title-only match carries none`() {
        val hits = SessionQuickFilter.filter(chats, "kyoto").associateBy { it.session.id }
        assertNull(hits.getValue("a").snippet)
        assertEquals("the kyoto hotel is 100% booked", hits.getValue("b").snippet)
    }

    @Test fun `a keyword late in a long last message stays in the line shown`() {
        val long = "first line of the answer\n" + "x".repeat(300) + " needle " + "y".repeat(300)
        val line = SessionQuickFilter.filter(listOf(chat("z", "T", long)), "needle").single().snippet!!
        assertTrue(line.contains("needle"))
        assertTrue(line.indexOf("needle") <= 20)
        assertTrue(line.length <= 92)
    }

    @Test fun `percent and underscore are ordinary characters`() {
        assertEquals(listOf("b"), ids("100%"))
        assertEquals(listOf("d"), ids("soy_sauce"))
        assertEquals(emptyList<String>(), ids("%"). minus("b"))
        assertEquals(emptyList<String>(), ids("_").minus("d"))
    }

    @Test fun `a blank query and an untitled empty chat match nothing`() {
        assertEquals(emptyList<String>(), ids("   "))
        assertTrue("c" !in ids("null"))
    }

    @Test fun `quick filter does not wait, the full text search waits 300 ms`() {
        assertEquals(0L, SessionQuickFilter.debounceMs(SessionSearchMode.QUICK))
        assertEquals(300L, SessionQuickFilter.debounceMs(SessionSearchMode.FULL_TEXT))
    }

    @Test fun `twenty thousand chats are filtered well under a second`() {
        val many = List(20_000) { chat("s$it", "Chat number $it", "last message of chat $it about things") }
        val started = System.nanoTime()
        val hits = SessionQuickFilter.filter(many, "19999 nothing-matches")
        assertEquals(1, hits.size)
        assertTrue((System.nanoTime() - started) / 1_000_000 < 1_000)
    }

    @Test fun `the view model searches in memory in quick mode and the button offers both modes`() {
        val dir = File("src/main/java/com/openminis/app/ui/sessions")
        val vm = File(dir, "SessionListViewModel.kt").readText()
        assertTrue(vm.contains("mode == SessionSearchMode.QUICK"))
        assertTrue(vm.contains("SessionQuickFilter.filter(_allSessions.value, q)"))
        assertTrue(vm.contains("SessionQuickFilter.debounceMs(mode)"))
        val screen = File(dir, "SessionListScreen.kt").readText()
        assertTrue(screen.contains("onPick(SessionSearchMode.QUICK)"))
        assertTrue(screen.contains("onPick(SessionSearchMode.FULL_TEXT)"))
        assertTrue(screen.contains("R.string.search_quick_filter_placeholder"))
        for (suffix in listOf("", "-zh", "-zh-rTW")) {
            val strings = File("src/main/res/values$suffix/strings.xml").readText()
            for (name in listOf("search_mode_quick", "search_mode_quick_detail", "search_mode_full", "search_mode_full_detail", "search_quick_filter_placeholder")) {
                assertTrue("$name in values$suffix", strings.contains("name=\"$name\""))
            }
        }
    }
}
