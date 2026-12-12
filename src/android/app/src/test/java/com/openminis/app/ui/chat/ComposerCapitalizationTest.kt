package com.openminis.app.ui.chat

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [FIX-261122-01] (OpenMinis/OpenMinis#601) The chat composer asks the
 * keyboard for sentence capitalisation. It never set `capitalization`, and
 * Compose's default is None, so no keyboard capitalised the first letter of a
 * sentence in a chat message. The inputs that must NOT capitalise (search,
 * the terminal) stay as they were.
 */
class ComposerCapitalizationTest {

    private val screen by lazy { ProductionSources.read("ui/chat/ChatScreen.kt") }

    /** The composer's own options: the block between its Enter-to-send comment and its actions. */
    private val composerOptions by lazy {
        screen.substringAfter("[T-android-enter-to-send-broken] When the")
            .substringAfter("keyboardOptions = KeyboardOptions(")
            .substringBefore("keyboardActions = KeyboardActions(")
    }

    @Test fun `the composer asks for sentence capitalisation`() {
        assertTrue(composerOptions.contains("capitalization = KeyboardCapitalization.Sentences,"))
        assertTrue(screen.contains("import androidx.compose.ui.text.input.KeyboardCapitalization\n"))
    }

    @Test fun `the Return-key-sends setting still decides the IME action`() {
        assertTrue(composerOptions.contains("imeAction = if (sendOnEnter) ImeAction.Send else ImeAction.Default,"))
        assertTrue(screen.contains("onSend = { performEnterSend() },"))
    }

    @Test fun `the composer is the only field in the chat screen with keyboard options`() {
        // Editing a message puts its text back into this same field, so there
        // is one place to set this and it covers both.
        assertEquals(1, screen.split("keyboardOptions = KeyboardOptions(").size - 1)
    }

    @Test fun `a typed answer to a question card is prose too`() {
        val card = ProductionSources.read("ui/chat/UserAskCard.kt")
        val field = card.substringAfter("OutlinedTextField(").substringBefore("modifier = Modifier.fillMaxWidth(),")
        assertTrue(field.contains("capitalization = androidx.compose.ui.text.input.KeyboardCapitalization.Sentences,"))
    }

    @Test fun `in-chat search and the terminal do not capitalise`() {
        val search = ProductionSources.read("ui/chat/search/ChatSearchBar.kt")
        assertTrue(search.contains("keyboardOptions = KeyboardOptions(imeAction = ImeAction.Search),"))
        assertFalse(search.contains("KeyboardCapitalization"))
        // [FIX-261130-04] FIX-261128-03 moved the terminal's input type into
        // TerminalInputAttrs; check the value both the view and its
        // InputConnection use, not the line it used to sit on.
        val terminal = ProductionSources.read("ui/terminal/canvas/TerminalInputView.kt")
        assertTrue(terminal.contains("inputType = TerminalInputAttrs.INPUT_TYPE"))
        assertTrue(terminal.contains("outAttrs.inputType = TerminalInputAttrs.INPUT_TYPE"))
        assertFalse(terminal.contains("TYPE_TEXT_FLAG_CAP_"))
        val type = com.openminis.app.ui.terminal.canvas.TerminalInputAttrs.INPUT_TYPE
        assertTrue("no suggestions", type and android.text.InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS != 0)
        val caps = android.text.InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS or
            android.text.InputType.TYPE_TEXT_FLAG_CAP_WORDS or android.text.InputType.TYPE_TEXT_FLAG_CAP_SENTENCES
        assertEquals("never capitalises", 0, type and caps)
    }

    @Test fun `the voice transcript editor already capitalised sentences`() {
        val editor = ProductionSources.read("ui/chat/voice/VoiceTranscriptEditor.kt")
        assertTrue(editor.contains("InputType.TYPE_TEXT_FLAG_CAP_SENTENCES"))
    }
}

/**
 * [FIX-261122-01] The keyboard reads EditorInfo.initialCapsMode when it
 * attaches; Compose leaves it at 0, so a freshly focused, empty composer
 * showed lowercase keys although it asked for sentence capitalisation.
 */
@org.junit.runner.RunWith(org.robolectric.RobolectricTestRunner::class)
class ComposerInitialCapsTest {

    private val sentences = android.text.InputType.TYPE_TEXT_FLAG_CAP_SENTENCES
    private val multiLineText = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_FLAG_MULTI_LINE

    private fun info(inputType: Int, initial: Int = 0) =
        android.view.inputmethod.EditorInfo().apply { this.inputType = inputType; initialCapsMode = initial }

    /** What a field's input connection answers: the platform's own rule on its text and cursor. */
    private fun capsOf(text: String, cursor: Int = text.length): (Int) -> Int =
        { modes -> android.text.TextUtils.getCapsMode(text, cursor, modes) }

    @Test fun `an empty field that asks for sentences starts capitalised`() {
        val i = info(multiLineText or sentences)
        InitialCapsMode.fill(i, capsOf(""))
        // The platform's rule reports a capital position with one of the cap
        // bits - not always the one that was asked for - and a keyboard only
        // tests for non-zero.
        assertTrue(i.initialCapsMode != 0)
    }

    @Test fun `the start of a sentence is capitalised, the middle of one is not`() {
        fun mode(text: String) = info(multiLineText or sentences).also { InitialCapsMode.fill(it, capsOf(text)) }.initialCapsMode
        assertTrue(mode("Hello world. ") != 0)
        assertTrue(mode("ok\n") != 0)
        assertEquals(0, mode("Hello wor"))
        assertEquals(0, mode("Hello world."))
    }

    @Test fun `a draft that starts with a slash or an at sign is not capitalised`() {
        fun mode(text: String) = info(multiLineText or sentences).also { InitialCapsMode.fill(it, capsOf(text)) }.initialCapsMode
        assertEquals(0, mode("/"))
        assertEquals(0, mode("/he"))
        assertEquals(0, mode("@"))
        assertEquals(0, mode("@fi"))
    }

    @Test fun `a field that asks for no capitalisation is left alone`() {
        var asked = false
        val i = info(multiLineText)
        InitialCapsMode.fill(i) { asked = true; sentences }
        assertEquals(0, i.initialCapsMode)
        assertFalse("the connection is not even asked", asked)
    }

    @Test fun `a number or password style field is left alone, and a set value is kept`() {
        val number = info(android.text.InputType.TYPE_CLASS_NUMBER or sentences)
        InitialCapsMode.fill(number) { sentences }
        assertEquals(0, number.initialCapsMode)
        val preset = info(multiLineText or sentences, initial = android.text.InputType.TYPE_TEXT_FLAG_CAP_WORDS)
        InitialCapsMode.fill(preset) { sentences }
        assertEquals(android.text.InputType.TYPE_TEXT_FLAG_CAP_WORDS, preset.initialCapsMode)
    }

    @Test fun `a connection that fails or answers other bits cannot break the field`() {
        val failing = info(multiLineText or sentences)
        InitialCapsMode.fill(failing) { throw IllegalStateException("no connection") }
        assertEquals(0, failing.initialCapsMode)
        val noisy = info(multiLineText or sentences)
        InitialCapsMode.fill(noisy) { -1 }
        assertEquals(
            sentences or android.text.InputType.TYPE_TEXT_FLAG_CAP_WORDS or android.text.InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS,
            noisy.initialCapsMode,
        )
    }

    @Test fun `the composer is wrapped, and only the composer`() {
        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertEquals(1, screen.split("WithInitialCapsMode {").size - 1)
        val wrapped = screen.substringAfter("WithInitialCapsMode {").trimStart()
        assertTrue(wrapped.startsWith("BasicTextField("))
    }
}
