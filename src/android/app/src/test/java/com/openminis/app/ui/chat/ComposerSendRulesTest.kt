package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [PAR-261111-03] Attachments alone are a message (iOS 9ca4c7137,
 * OpenMinis/OpenMinis#557): the rules, and every composer entry that must use
 * them (button, swipe-up, the voice panel's pull, title generation).
 */
class ComposerSendRulesTest {

    @Test
    fun attachmentAloneIsSendable() {
        assertTrue(ComposerSendRules.hasSendable("", 1))
        assertTrue(ComposerSendRules.hasSendable("   \n", 2))
    }

    @Test
    fun textAndVoiceKeepTheirOldAnswer() {
        assertTrue(ComposerSendRules.hasSendable("hi", 0))
        assertTrue(ComposerSendRules.hasSendable("", 0, voiceOwesText = true))
        assertFalse(ComposerSendRules.hasSendable("", 0))
        assertFalse(ComposerSendRules.hasSendable("  ", 0, voiceOwesText = false))
    }

    @Test
    fun titleSubjectUsesTextWithoutManifest() {
        val content = "look at this\n\n<user-attached-files>\n<file name=\"a.png\"/>\n</user-attached-files>"
        assertEquals("look at this", ComposerSendRules.titleSubject(content, listOf("a.png")))
        assertEquals("one two", ComposerSendRules.titleSubject("one\n\n  two", emptyList()))
    }

    @Test
    fun titleSubjectFallsBackToFileNames() {
        assertEquals("a.png, notes.pdf", ComposerSendRules.titleSubject("", listOf("a.png", " notes.pdf ")))
        assertEquals(
            "a.png",
            ComposerSendRules.titleSubject("<user-attached-files><file/></user-attached-files>", listOf("a.png")),
        )
        assertEquals("", ComposerSendRules.titleSubject("", emptyList()))
    }

    /** Before the fix the swipe and the voice pull asked for text only. */
    @Test
    fun everyComposerEntryUsesTheRules() {
        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        // Swipe progress, swipe end, voice-panel pull, and the button.
        assertEquals(4, Regex("ComposerSendRules\\.hasSendable\\(").findAll(screen).count())
        assertFalse(
            "the swipe still requires text",
            screen.contains("val hasText = viewModel.inputText.value.isNotBlank() ||"),
        )
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("ComposerSendRules.titleSubject(\"\", firstUser.attachmentNames)"))
        assertTrue(vm.contains("ComposerSendRules.titleSubject(firstUser?.content ?: \"\", firstUser?.attachmentNames.orEmpty())"))
        // The queue already takes an attachments-only prompt (T180).
        // [FIX-261127-SUBAGENT-QUEUE-ANDROID] ...also while a compaction runs.
        assertTrue(vm.contains("if ((trimmed.isBlank() && pendingAttachments.isEmpty()) || !(_isStreaming.value || _isCompacting.value)) return"))
    }

    // [PAR-261114-01]
    @Test
    fun `a drag down off the focused composer puts the keyboard away`() {
        assertTrue(ComposerSendRules.dragDismissesKeyboard(true, 4f, 180f, focused = true, endY = 260f, composerHeight = 150f))
    }

    @Test
    fun `other drags leave the keyboard alone`() {
        // Not focused.
        assertFalse(ComposerSendRules.dragDismissesKeyboard(true, 4f, 180f, focused = false, endY = 260f, composerHeight = 150f))
        // Released inside a tall composer.
        assertFalse(ComposerSendRules.dragDismissesKeyboard(true, 4f, 60f, focused = true, endY = 120f, composerHeight = 150f))
        // Upwards, sideways, or never past the touch slop.
        assertFalse(ComposerSendRules.dragDismissesKeyboard(true, 4f, -180f, focused = true, endY = -40f, composerHeight = 150f))
        assertFalse(ComposerSendRules.dragDismissesKeyboard(true, 200f, 180f, focused = true, endY = 260f, composerHeight = 150f))
        assertFalse(ComposerSendRules.dragDismissesKeyboard(false, 0f, 180f, focused = true, endY = 260f, composerHeight = 150f))
    }
}
