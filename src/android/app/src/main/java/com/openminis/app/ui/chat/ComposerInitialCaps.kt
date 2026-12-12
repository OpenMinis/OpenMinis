package com.openminis.app.ui.chat

import android.text.InputType
import android.view.inputmethod.EditorInfo
import androidx.compose.runtime.Composable
import androidx.compose.ui.ExperimentalComposeUiApi
import androidx.compose.ui.platform.InterceptPlatformTextInput
import androidx.compose.ui.platform.PlatformTextInputMethodRequest

/**
 * [FIX-261122-01] (OpenMinis/OpenMinis#601) Tells the keyboard, when it
 * attaches to a text field inside [content], whether the cursor is at a
 * place that should be capitalised.
 *
 * `KeyboardCapitalization.Sentences` puts the CAP_SENTENCES flag into the
 * field's input type, but Compose leaves `EditorInfo.initialCapsMode` at 0.
 * A keyboard reads that value when it attaches: Gboard on a Pixel 4a then
 * showed lowercase keys for the first letter of a message typed into a
 * freshly focused, empty composer - the very case the issue is about - and
 * only shifted after the text changed again (a deleted character, or ". ").
 * A platform EditText fills the field in from the text and the cursor; this
 * does the same, with the caps mode the field's own input connection
 * reports for the flags it asked for.
 *
 * It changes nothing for a field that asks for no capitalisation, or whose
 * initialCapsMode is already set.
 */
@OptIn(ExperimentalComposeUiApi::class)
@Composable
internal fun WithInitialCapsMode(content: @Composable () -> Unit) {
    InterceptPlatformTextInput(
        interceptor = { request, nextHandler ->
            nextHandler.startInputMethod(
                PlatformTextInputMethodRequest { outAttributes ->
                    val connection = request.createInputConnection(outAttributes)
                    InitialCapsMode.fill(outAttributes) { modes -> connection.getCursorCapsMode(modes) }
                    connection
                },
            )
        },
        content = content,
    )
}

internal object InitialCapsMode {
    private const val CAP_FLAGS =
        InputType.TYPE_TEXT_FLAG_CAP_SENTENCES or InputType.TYPE_TEXT_FLAG_CAP_WORDS or InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS

    /**
     * Sets [info]'s initialCapsMode from [cursorCapsMode] (asked with the
     * capitalisation flags of the field's input type) when the field is a
     * text field that asks for capitalisation and the value is still unset.
     * A connection that cannot answer leaves it at 0, as before.
     */
    fun fill(info: EditorInfo, cursorCapsMode: (Int) -> Int) {
        if (info.initialCapsMode != 0) return
        if (info.inputType and InputType.TYPE_MASK_CLASS != InputType.TYPE_CLASS_TEXT) return
        val asked = info.inputType and CAP_FLAGS
        if (asked == 0) return
        info.initialCapsMode = try { cursorCapsMode(asked) and CAP_FLAGS } catch (_: Throwable) { 0 }
    }
}
