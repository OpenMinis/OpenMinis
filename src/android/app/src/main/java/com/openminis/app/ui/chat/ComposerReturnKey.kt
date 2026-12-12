package com.openminis.app.ui.chat

import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.input.TextFieldValue

/**
 * [FIX-261123-02] What a HARDWARE Enter press does in the chat composer, from
 * the Appearance "Return key" setting (`returnKeyBehavior`) and the modifiers
 * held. Same table as Windows (`text_input` enter / shift_enter / ctrl_enter)
 * and iOS `ComposerReturnKey`:
 *
 * | setting          | Enter   | Ctrl/Meta+Enter | Shift/Alt+Enter |
 * |------------------|---------|-----------------|-----------------|
 * | Newline (default)| newline | send            | newline         |
 * | Send             | send    | newline         | newline         |
 *
 * While an IME composition is open, Enter belongs to the IME (it confirms
 * the candidate), so nothing is decided here. The soft keyboard's Send /
 * newline keys do not come through this path and are unchanged.
 */
enum class ComposerReturnAction { SEND, NEWLINE, PASS_THROUGH }

fun composerReturnAction(
    sendsOnReturn: Boolean,
    shift: Boolean,
    ctrl: Boolean,
    meta: Boolean,
    alt: Boolean,
    composing: Boolean,
): ComposerReturnAction = when {
    composing -> ComposerReturnAction.PASS_THROUGH
    shift || alt -> ComposerReturnAction.NEWLINE
    ctrl || meta -> if (sendsOnReturn) ComposerReturnAction.NEWLINE else ComposerReturnAction.SEND
    else -> if (sendsOnReturn) ComposerReturnAction.SEND else ComposerReturnAction.NEWLINE
}

/**
 * The value after a hardware newline: '\n' in place of the selection, caret
 * after it. Used when the composer inserts the newline itself, so the
 * onValueChange "a single new '\n' means Send" detector (soft keyboards in
 * Send mode) never sees it.
 */
fun TextFieldValue.withInsertedNewline(): TextFieldValue {
    val start = selection.min.coerceIn(0, text.length)
    val end = selection.max.coerceIn(start, text.length)
    val newText = text.substring(0, start) + "\n" + text.substring(end)
    return TextFieldValue(text = newText, selection = TextRange(start + 1))
}
