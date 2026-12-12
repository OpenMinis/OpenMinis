package com.openminis.app.deeplink

import com.openminis.app.ProductionSources
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** [FIX-261126-03] A link to a chat that is not stored says so instead of opening an empty chat. */
class SessionLinkGuardTest {

    private val stored = setOf("s-1", "S-1-Upper")

    private fun missing(id: String) = runBlocking {
        SessionLinkGuard.isMissing(id) { if (it in stored) Any() else null }
    }

    @Test
    fun `a stored chat opens and an unknown id is missing, compared as written`() {
        assertFalse(missing("s-1"))
        assertFalse(missing("S-1-Upper"))
        assertTrue(missing("s-2"))
        assertTrue("ids are not case-folded", missing("s-1-upper"))
    }

    @Test
    fun `a draft chat is never looked up`() {
        var asked = 0
        val r = runBlocking { SessionLinkGuard.isMissing("__new__abc") { asked++; null } }
        assertFalse(r)
        assertEquals(0, asked)
    }

    @Test
    fun `a lookup that fails opens the chat as before`() {
        assertFalse(runBlocking { SessionLinkGuard.isMissing("s-1") { error("storage not ready") } })
    }

    @Test
    fun `both runtime chat links go through the guard, and the notice has its three texts`() {
        val src = ProductionSources.read("MainActivity.kt")
        assertTrue(src.contains("is DeepLinkAction.OpenSession -> ifSessionExists(action.sessionId) {"))
        assertTrue(src.contains("is DeepLinkAction.OpenHtmlPreview -> ifSessionExists(action.sessionId) {"))
        assertTrue(src.contains("R.string.chat_link_session_missing"))
        for (dir in listOf("values", "values-zh", "values-zh-rTW")) {
            val xml = java.io.File("src/main/res/$dir/strings.xml").readText()
            assertTrue(dir, xml.contains("name=\"chat_link_session_missing\""))
        }
    }
}
