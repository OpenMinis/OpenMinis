package com.openminis.app.data.repository

import com.openminis.app.ProductionSources
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261112-01] A chat whose last message is a photo with no text showed
 * "[Image]" in the session list (Telegram, 2026-11-11). The stored token stays
 * (sync, backup and the other platforms read it); the row shows a word in the
 * UI language.
 */
class SessionPreviewDisplayTest {

    private val en = MediaPreviewLabel.Shown("Photo", "Video", "Audio", "File", { "File: $it" })

    @Test fun `bare tokens read as words, a named file keeps its name`() {
        assertEquals("Photo", MediaPreviewLabel.display("[Image]", en))
        assertEquals("Video", MediaPreviewLabel.display("[Video]", en))
        assertEquals("Audio", MediaPreviewLabel.display("[Audio]", en))
        assertEquals("File", MediaPreviewLabel.display("[File]", en))
        assertEquals("File: report 2.pdf", MediaPreviewLabel.display("[File] report 2.pdf", en))
    }

    @Test fun `text previews are shown as they are`() {
        for (raw in listOf("hello", "[Image] and some text", "[Images]", "[File]x", "[File] ", "see [Image]")) {
            assertEquals(raw, MediaPreviewLabel.display(raw, en))
        }
    }

    @Test fun `the session row uses it, and every locale has the five words`() {
        val screen = ProductionSources.read("ui/sessions/SessionListScreen.kt")
        assertTrue(screen.contains("text = session.lastMessage?.let { sessionPreviewText(it) } ?: \"No messages yet\""))
        val res = File("src/main/res")
        val dirs = res.listFiles { f -> f.name.startsWith("values") && File(f, "strings.xml").isFile && !f.name.contains("night") }!!
        assertEquals(26, dirs.size)
        val keys = listOf("session_preview_photo", "session_preview_video", "session_preview_audio", "session_preview_file", "session_preview_file_named")
        for (d in dirs) {
            val xml = File(d, "strings.xml").readText()
            for (k in keys) assertTrue("${d.name}: $k", Regex("<string name=\"$k\">[^<]+</string>").containsMatchIn(xml))
            assertTrue("${d.name}: the name goes through %1\$s", Regex("<string name=\"session_preview_file_named\">[^<]*%1\\\$s[^<]*</string>").containsMatchIn(xml))
        }
    }
}
