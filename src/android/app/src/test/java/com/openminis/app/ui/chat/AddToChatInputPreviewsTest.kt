package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [FEAT-261112-07] Every preview offers "Add to Chat Input" through the one
 * [AddToChatInput.action]: a preview added later, or one that builds its own
 * attachment, shows up here.
 */
class AddToChatInputPreviewsTest {

    private val previews = listOf(
        "ui/preview/WebPreviewBottomSheet.kt",
        "ui/preview/WebPreviewFullscreenScreen.kt",
        "ui/sandbox/FilePreviewScreen.kt",
        "ui/components/ImageGalleryViewer.kt",
        "ui/floating/FloatingMediaContent.kt",
        "ui/media/InlineMediaPlayer.kt",
    )

    @Test fun `each preview goes through the shared action`() {
        for (path in previews) {
            val src = ProductionSources.read(path)
            assertTrue("$path offers Add to Chat Input", src.contains("AddToChatInput.action("))
            assertTrue("$path builds no attachment of its own", !src.contains("InputAttachment("))
        }
        // The managed video player and the audio sheet are two previews in one file.
        assertEquals(2, Regex("AddToChatInput\\.action\\(").findAll(ProductionSources.read("ui/floating/FloatingMediaContent.kt")).count())
    }

    @Test fun `the menus name the item from the string resource`() {
        for (path in listOf("ui/preview/WebPreviewBottomSheet.kt", "ui/preview/WebPreviewFullscreenScreen.kt", "ui/sandbox/FilePreviewScreen.kt")) {
            assertTrue(path, ProductionSources.read(path).contains("R.string.add_to_chat_input)"))
        }
    }

    @Test fun `the web menus keep Close and Pin after it`() {
        val full = ProductionSources.read("ui/preview/WebPreviewFullscreenScreen.kt")
        assertTrue(full.indexOf("R.string.add_to_chat_input)") in 0 until full.lastIndexOf("R.string.webpreview_close)"))
        val sheet = ProductionSources.read("ui/preview/WebPreviewBottomSheet.kt")
        assertTrue(sheet.indexOf("R.string.add_to_chat_input)") in 0 until sheet.indexOf("R.string.webpreview_reload)"))
    }

    @Test fun `every locale has the strings`() {
        val res = File(ProductionSources.mainRoot()!!, "../../../../res").canonicalFile
        val keys = listOf(
            "add_to_chat_input", "add_to_chat_input_short", "add_to_chat_input_already",
            "add_to_chat_input_missing", "add_to_chat_input_failed", "add_to_chat_input_added",
        )
        val locales = res.listFiles()!!.filter { it.isDirectory && File(it, "strings.xml").exists() }
        assertTrue("found the locales", locales.size >= 25)
        for (dir in locales) {
            val text = File(dir, "strings_add_to_chat_input.xml").takeIf { it.exists() }?.readText().orEmpty()
            for (k in keys) assertTrue("${dir.name} has $k", text.contains("name=\"$k\""))
        }
    }
}
