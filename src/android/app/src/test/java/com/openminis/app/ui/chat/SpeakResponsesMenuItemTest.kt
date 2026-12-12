package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [PAR-261104-01] The chat overflow menu carries iOS's "Speak Responses" switch,
 * bound to the same VoiceOutputState as the voice panel's "Read replies" pill.
 */
class SpeakResponsesMenuItemTest {

    @Test
    fun `the chat menu shows the switch after the session rows`() {
        val src = ProductionSources.read("ui/chat/ChatScreen.kt")
        val memory = src.indexOf("viewModel.toggleMemorySheet()")
        val item = src.indexOf("SpeakResponsesMenuItem()")
        val tokenUsage = src.indexOf("R.string.settings_token_usage")
        assertTrue("menu item missing", item > 0)
        assertTrue("after Memories in Session", item > memory)
        assertTrue("before Token Usage", item < tokenUsage)
    }

    @Test
    fun `the switch drives the shared read-aloud state`() {
        val src = ProductionSources.read("ui/chat/SpeakResponsesMenuItem.kt")
        assertTrue(src.contains("VoiceOutputState.isEnabled.collectAsState()"))
        assertTrue(src.contains("VoiceOutputState.activateForExplicitReadAloud()"))
        assertTrue(src.contains("VoiceOutputState.setEnabled(false)"))
    }

    @Test
    fun `every locale that has the menu has the label`() {
        val res = listOf("src/main/res", "app/src/main/res", "src/android/app/src/main/res")
            .map { File(it) }.first { it.isDirectory }
        val files = res.listFiles { f -> f.name.startsWith("values") }!!
            .map { File(it, "strings.xml") }
            .filter { it.exists() && it.readText().contains("name=\"chat_menu_auto_compact\"") }
        assertTrue(files.size > 2)
        val missing = files.filterNot { it.readText().contains("name=\"chat_menu_speak_responses\"") }
        assertEquals(emptyList<File>(), missing)
    }
}
