package com.openminis.app.ui.terminal.canvas

import android.app.Application
import android.text.InputType
import android.view.KeyEvent
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/**
 * [OpenMinis#623] The real hidden terminal EditText, driven through the
 * InputConnection an IME gets, so the wiring (not only TerminalImeComposer)
 * is covered: the advertised inputType, pinyin composition, Backspace, Enter
 * and Ctrl keys.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = Application::class)
class TerminalInputEditTextImeTest {

    private val out = mutableListOf<ByteArray>()
    private lateinit var view: TerminalInputEditText
    private lateinit var attrs: EditorInfo
    private lateinit var ic: InputConnection

    @Before fun setUp() {
        view = TerminalInputEditText(RuntimeEnvironment.getApplication())
        view.bind({ out.add(it) }) { false }
        attrs = EditorInfo()
        ic = view.onCreateInputConnection(attrs)
    }

    private fun sent(): String = out.joinToString("") { String(it, Charsets.UTF_8) }
    private fun bytes(): List<Int> = out.flatMap { b -> b.map { it.toInt() and 0xFF } }
    private fun down(code: Int, meta: Int = 0) =
        KeyEvent(0, 0, KeyEvent.ACTION_DOWN, code, 0, meta)

    @Test fun advertisesPlainTextNotPassword() {
        assertFalse(TerminalInputAttrs.hasPasswordVariation(attrs.inputType))
        assertEquals(InputType.TYPE_CLASS_TEXT, attrs.inputType and InputType.TYPE_MASK_CLASS)
        assertEquals(EditorInfo.IME_ACTION_NONE, attrs.imeOptions and EditorInfo.IME_MASK_ACTION)
    }

    @Test fun pinyinReachesThePtyOnlyAsHanzi() {
        for (p in listOf("n", "ni", "nih", "niha", "nihao")) ic.setComposingText(p, 1)
        ic.commitText("你好", 1)
        assertEquals("你好", sent())
    }

    @Test fun backspaceKeyWhileComposingDoesNotSendDel() {
        ic.setComposingText("nih", 1)
        ic.sendKeyEvent(down(KeyEvent.KEYCODE_DEL))
        ic.commitText("你", 1)
        assertEquals("你", sent())
    }

    @Test fun backspaceKeyWithoutCompositionSendsDel() {
        ic.sendKeyEvent(down(KeyEvent.KEYCODE_DEL))
        ic.deleteSurroundingText(1, 0)
        assertEquals(listOf(0x7F, 0x7F), bytes())
    }

    @Test fun enterWhileComposingFlushesTextThenCr() {
        ic.setComposingText("ls", 1)
        ic.sendKeyEvent(down(KeyEvent.KEYCODE_ENTER))
        assertEquals("ls\r", sent())
    }

    @Test fun englishCommitsEnterAndCtrlCUnchanged() {
        ic.commitText("l", 1); ic.commitText("s", 1)
        ic.sendKeyEvent(down(KeyEvent.KEYCODE_ENTER))
        ic.sendKeyEvent(down(KeyEvent.KEYCODE_C, KeyEvent.META_CTRL_ON or KeyEvent.META_CTRL_LEFT_ON))
        assertEquals(listOf('l'.code, 's'.code, 0x0D, 0x03), bytes())
    }

    @Test fun finishComposingSendsRawLettersOnce() {
        ic.setComposingText("abc", 1)
        ic.finishComposingText()
        ic.finishComposingText()
        assertEquals("abc", sent())
    }
}
