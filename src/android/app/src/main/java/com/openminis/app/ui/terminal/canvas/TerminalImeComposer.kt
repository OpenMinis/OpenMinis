package com.openminis.app.ui.terminal.canvas

import android.text.InputType
import android.view.inputmethod.EditorInfo

/**
 * [OpenMinis#623] What the hidden terminal EditText tells the IME it is.
 *
 * It used to declare TYPE_TEXT_VARIATION_VISIBLE_PASSWORD. On MIUI / HyperOS
 * (and ColorOS, HarmonyOS) any *password* variation is treated as a secure
 * field: the system swaps in its own ASCII-only "safe keyboard", the user
 * cannot switch to a third-party IME, and Chinese cannot be typed at all.
 *
 * Plain TYPE_CLASS_TEXT + NO_SUGGESTIONS is a normal text field that asks
 * keyboards not to autocorrect, so every IME is allowed, including pinyin /
 * wubi. TYPE_NULL is deliberately not used: many IMEs then refuse to compose,
 * which breaks CJK input the same way. AUTO_CORRECT / CAP_SENTENCES are left
 * out so a shell command is not rewritten or capitalised.
 */
object TerminalInputAttrs {
    const val INPUT_TYPE: Int =
        InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS

    // [T-android-terminal-enter-keeps-focus] Action NONE, not DONE: see the
    // note in TerminalInputEditText.onCreateInputConnection.
    const val IME_OPTIONS: Int =
        EditorInfo.IME_FLAG_NO_FULLSCREEN or
            EditorInfo.IME_FLAG_NO_EXTRACT_UI or
            EditorInfo.IME_ACTION_NONE

    /** Any of the password variations that make vendors force a secure keyboard. */
    fun hasPasswordVariation(inputType: Int): Boolean {
        val variation = inputType and InputType.TYPE_MASK_VARIATION
        val cls = inputType and InputType.TYPE_MASK_CLASS
        return when (cls) {
            InputType.TYPE_CLASS_TEXT ->
                variation == InputType.TYPE_TEXT_VARIATION_PASSWORD ||
                    variation == InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD ||
                    variation == InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD
            InputType.TYPE_CLASS_NUMBER ->
                variation == InputType.TYPE_NUMBER_VARIATION_PASSWORD
            else -> false
        }
    }
}

/**
 * [OpenMinis#623] Turns the InputConnection calls of an IME into the bytes a
 * PTY should see. Pure Kotlin, no Android views, so it unit-tests on the JVM.
 *
 * While the field was a password field IMEs never composed, so the old
 * connection could write every `setComposingText` straight to the PTY. A
 * pinyin IME composes: "n", then "ni", "nih" ... and finally commits the
 * hanzi. Writing each composing update would leave "nninihniha..." plus the
 * hanzi in the shell. So:
 *
 *  - `setComposingText` only replaces the local composing buffer; nothing is
 *    sent. An empty text clears it (the user deleted the whole pinyin).
 *  - `commitText` replaces the composing text (InputConnection semantics), so
 *    the buffer is dropped and only the committed text is sent, once.
 *  - `finishComposingText` keeps what is composed: the buffer is sent as typed.
 *    This is how a Latin keyboard that composes words (e.g. one that ignores
 *    NO_SUGGESTIONS) still delivers its text, and how raw letters arrive when
 *    the user leaves pinyin un-converted.
 *  - Backspace while composing edits the buffer; with no composition it is
 *    DEL (0x7F) to the PTY, as before.
 *  - A key event (Enter, arrows, Tab, Ctrl+key) while something is composed
 *    flushes the composition first, so text and key reach the PTY in order.
 */
class TerminalImeComposer(private val send: (ByteArray) -> Unit) {

    private val composing = StringBuilder()

    val composingText: String get() = composing.toString()
    val isComposing: Boolean get() = composing.isNotEmpty()

    fun setComposingText(text: CharSequence?) {
        composing.setLength(0)
        if (text != null) composing.append(text)
    }

    fun commitText(text: CharSequence?) {
        composing.setLength(0)
        if (text.isNullOrEmpty()) return
        sendText(text.toString())
    }

    fun finishComposingText() {
        if (composing.isEmpty()) return
        val text = composing.toString()
        composing.setLength(0)
        sendText(text)
    }

    /**
     * `deleteSurroundingText(before, after)`: characters are taken from the
     * composing text first; whatever is left is DEL bytes for the shell.
     * `after` is ignored - the PTY has no text after the cursor to delete
     * through this channel (Forward-Delete arrives as a key event).
     */
    fun deleteBefore(count: Int) {
        var remaining = count
        while (remaining > 0 && composing.isNotEmpty()) {
            dropLastCodePoint()
            remaining--
        }
        repeat(remaining) { send(byteArrayOf(DEL)) }
    }

    /**
     * Backspace delivered as a key event. Returns true when it only edited the
     * composition (nothing goes to the PTY); false means "not composing", and
     * the caller maps the key as usual (0x7F).
     */
    fun consumeBackspace(): Boolean {
        if (composing.isEmpty()) return false
        dropLastCodePoint()
        return true
    }

    /** Called before any other key is forwarded. */
    fun flushBeforeKey() = finishComposingText()

    private fun dropLastCodePoint() {
        val len = composing.length
        val cut = if (len >= 2 && Character.isLowSurrogate(composing[len - 1]) &&
            Character.isHighSurrogate(composing[len - 2])
        ) 2 else 1
        composing.setLength(len - cut)
    }

    private fun sendText(text: String) = send(text.toByteArray(Charsets.UTF_8))

    companion object {
        const val DEL: Byte = 0x7F
    }
}
