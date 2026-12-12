package com.openminis.app.ui.terminal.canvas

import android.text.InputType
import android.view.inputmethod.EditorInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * [OpenMinis#623] The terminal's hidden field must not be a password field
 * (vendors then force a secure ASCII keyboard), and IME composition must
 * reach the PTY only as committed text.
 */
class TerminalImeComposerTest {

    private val out = mutableListOf<ByteArray>()
    private val composer = TerminalImeComposer { out.add(it) }

    private fun sent(): String = out.joinToString("") { String(it, Charsets.UTF_8) }
    private fun sentBytes(): List<Int> = out.flatMap { b -> b.map { it.toInt() and 0xFF } }

    // -- EditorInfo attributes --

    @Test fun inputTypeIsPlainTextWithoutSuggestions() {
        val t = TerminalInputAttrs.INPUT_TYPE
        assertEquals(InputType.TYPE_CLASS_TEXT, t and InputType.TYPE_MASK_CLASS)
        assertTrue(t and InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS != 0)
        assertFalse(TerminalInputAttrs.hasPasswordVariation(t))
        assertEquals(InputType.TYPE_TEXT_VARIATION_NORMAL, t and InputType.TYPE_MASK_VARIATION)
        // A shell command must not be rewritten or capitalised.
        assertEquals(0, t and InputType.TYPE_TEXT_FLAG_AUTO_CORRECT)
        assertEquals(0, t and InputType.TYPE_TEXT_FLAG_CAP_SENTENCES)
    }

    @Test fun passwordDetectorRecognisesEveryPasswordVariation() {
        val text = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
        assertTrue(TerminalInputAttrs.hasPasswordVariation(text or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD))
        assertTrue(TerminalInputAttrs.hasPasswordVariation(text or InputType.TYPE_TEXT_VARIATION_PASSWORD))
        assertTrue(TerminalInputAttrs.hasPasswordVariation(text or InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD))
        assertTrue(TerminalInputAttrs.hasPasswordVariation(
            InputType.TYPE_CLASS_NUMBER or InputType.TYPE_NUMBER_VARIATION_PASSWORD))
        assertFalse(TerminalInputAttrs.hasPasswordVariation(text))
    }

    @Test fun imeOptionsKeepEnterAsAKey() {
        val o = TerminalInputAttrs.IME_OPTIONS
        assertEquals(EditorInfo.IME_ACTION_NONE, o and EditorInfo.IME_MASK_ACTION)
        assertTrue(o and EditorInfo.IME_FLAG_NO_FULLSCREEN != 0)
        assertTrue(o and EditorInfo.IME_FLAG_NO_EXTRACT_UI != 0)
    }

    // -- Chinese composition --

    @Test fun pinyinCompositionSendsOnlyTheCommittedHanzi() {
        for (p in listOf("n", "ni", "nih", "niha", "nihao")) composer.setComposingText(p)
        assertTrue(out.isEmpty())
        assertEquals("nihao", composer.composingText)
        composer.commitText("你好")
        assertEquals("你好", sent())
        assertEquals(1, out.size)
        assertFalse(composer.isComposing)
        assertEquals(listOf(0xE4, 0xBD, 0xA0, 0xE5, 0xA5, 0xBD), sentBytes())
    }

    @Test fun twoPhrasesInARowEachSentOnce() {
        composer.setComposingText("ni"); composer.commitText("你")
        composer.setComposingText("hao"); composer.commitText("好")
        assertEquals("你好", sent())
    }

    @Test fun clearingTheCompositionSendsNothing() {
        composer.setComposingText("ni")
        composer.setComposingText("")
        composer.finishComposingText()
        assertTrue(out.isEmpty())
    }

    @Test fun finishComposingSendsTheRawTextOnce() {
        // Pinyin left un-converted, or a Latin keyboard that composes words.
        composer.setComposingText("l"); composer.setComposingText("ls")
        composer.finishComposingText()
        composer.finishComposingText()
        assertEquals("ls", sent())
    }

    // -- Backspace --

    @Test fun backspaceWhileComposingEditsTheBuffer() {
        composer.setComposingText("nih")
        assertTrue(composer.consumeBackspace())
        assertEquals("ni", composer.composingText)
        composer.deleteBefore(1)
        assertEquals("n", composer.composingText)
        assertTrue(out.isEmpty())
    }

    @Test fun backspaceWithoutCompositionIsDel() {
        assertFalse(composer.consumeBackspace())
        composer.deleteBefore(2)
        assertEquals(listOf(0x7F, 0x7F), sentBytes())
    }

    @Test fun deleteBeyondTheCompositionSpillsToDel() {
        composer.setComposingText("a")
        composer.deleteBefore(3)
        assertFalse(composer.isComposing)
        assertEquals(listOf(0x7F, 0x7F), sentBytes())
    }

    @Test fun backspaceRemovesAWholeSurrogatePair() {
        composer.setComposingText("a😀")
        composer.consumeBackspace()
        assertEquals("a", composer.composingText)
    }

    // -- English, Enter, paste, keys --

    @Test fun directAsciiCommitsPassThrough() {
        for (c in "ls -la") composer.commitText(c.toString())
        assertEquals("ls -la", sent())
    }

    @Test fun multiCharPasteIsSentVerbatim() {
        val paste = "echo 中文 && cd /tmp\n"
        composer.commitText(paste)
        assertEquals(paste, sent())
    }

    @Test fun pendingCompositionIsFlushedBeforeAKey() {
        composer.setComposingText("ls")
        composer.flushBeforeKey()          // e.g. Enter arrives as a key event
        out.add(byteArrayOf(0x0D))
        assertEquals("ls\r", sent())
    }

    @Test fun flushWithoutCompositionSendsNothing() {
        composer.flushBeforeKey()
        assertTrue(out.isEmpty())
    }

    @Test fun emptyOrNullCommitSendsNothingButEndsComposition() {
        composer.setComposingText("ni")
        composer.commitText(null)
        composer.commitText("")
        assertTrue(out.isEmpty())
        assertFalse(composer.isComposing)
    }
}
