package com.openminis.app.ui.chat

import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue
import com.openminis.app.ui.chat.ComposerReturnAction.NEWLINE
import com.openminis.app.ui.chat.ComposerReturnAction.PASS_THROUGH
import com.openminis.app.ui.chat.ComposerReturnAction.SEND
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/** [FIX-261123-02] Hardware Enter follows the Return-key setting like Windows. */
class ComposerReturnKeyTest {
    private fun act(
        sends: Boolean,
        shift: Boolean = false,
        ctrl: Boolean = false,
        meta: Boolean = false,
        alt: Boolean = false,
        composing: Boolean = false,
    ) = composerReturnAction(sends, shift, ctrl, meta, alt, composing)

    @Test fun `default Newline - Enter newline, Ctrl or Meta Enter sends`() {
        assertEquals(NEWLINE, act(false))
        assertEquals(SEND, act(false, ctrl = true))
        assertEquals(SEND, act(false, meta = true))
    }

    @Test fun `Send - Enter sends, Ctrl or Meta Enter newline`() {
        assertEquals(SEND, act(true))
        assertEquals(NEWLINE, act(true, ctrl = true))
        assertEquals(NEWLINE, act(true, meta = true))
    }

    @Test fun `Shift and Alt always newline`() {
        for (sends in listOf(false, true)) {
            assertEquals(NEWLINE, act(sends, shift = true))
            assertEquals(NEWLINE, act(sends, alt = true))
            assertEquals(NEWLINE, act(sends, shift = true, ctrl = true))
        }
    }

    @Test fun `composing - Enter belongs to the IME`() {
        for (sends in listOf(false, true)) {
            assertEquals(PASS_THROUGH, act(sends, composing = true))
            assertEquals(PASS_THROUGH, act(sends, ctrl = true, composing = true))
            assertEquals(PASS_THROUGH, act(sends, shift = true, composing = true))
        }
    }

    @Test fun `inserted newline replaces the selection`() {
        val v = TextFieldValue("abcdef", TextRange(2, 4)).withInsertedNewline()
        assertEquals("ab\nef", v.text)
        assertEquals(TextRange(3), v.selection)
        val caret = TextFieldValue("ab", TextRange(2)).withInsertedNewline()
        assertEquals("ab\n", caret.text)
        assertEquals(TextRange(3), caret.selection)
        val reversed = TextFieldValue("abcdef", TextRange(4, 2)).withInsertedNewline()
        assertEquals("ab\nef", reversed.text)
    }

    @Test fun `composer wires the table in its key handler`() {
        val src = File("src/main/java/com/openminis/app/ui/chat/ChatScreen.kt").readText()
        assertTrue(src.contains("when (composerReturnAction("))
        assertTrue(src.contains("composing = inputFieldValue.composition != null"))
        // The soft keyboard paths are untouched.
        assertTrue(src.contains("imeAction = if (sendOnEnter) ImeAction.Send else ImeAction.Default,"))
        assertTrue(src.contains("onSend = { performEnterSend() },"))
    }
}
