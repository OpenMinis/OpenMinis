package com.openminis.app.i18n

import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.ReadOnlyComposable
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.text.style.TextDirection
import androidx.compose.ui.unit.LayoutDirection
import java.util.Locale

/**
 * [FEAT-261105-14] Direction of chat CONTENT (Markdown blocks, the composer's
 * text, a user bubble's text), decided by the text itself - the chat shell
 * around it (bubble sides, button order, gestures) stays left-to-right.
 *
 * The rule is the Unicode one (UAX #9 P2): the first strong character
 * decides, skipping spaces, punctuation, digits and symbols. Two Markdown
 * additions:
 *  - code spans and fences (runs of backticks) are skipped, so
 *    "`ls` يعرض الملفات" is an Arabic paragraph, not an English one;
 *  - an unclosed backtick run skips to the end. While a reply streams, the
 *    closing backtick may not have arrived yet; treating the open span as
 *    code keeps the paragraph's direction from flipping when it does.
 * Text inside directional isolates (LRI/RLI/FSI ... PDI) is skipped, as P2 says.
 *
 * Because only the FIRST strong character counts, appending text can never
 * change a direction once one is found: a streaming paragraph settles on its
 * first letter and stays there.
 */
object ContentDirection {

    /** The direction of the first strong character in [text], or null when it has none. */
    fun firstStrong(text: CharSequence): LayoutDirection? {
        val n = text.length
        var i = 0
        while (i < n) {
            val c = text[i]
            if (c == '`') {
                i = skipCode(text, i)
                continue
            }
            val cp = Character.codePointAt(text, i)
            when (Character.getDirectionality(cp)) {
                Character.DIRECTIONALITY_LEFT_TO_RIGHT,
                Character.DIRECTIONALITY_LEFT_TO_RIGHT_EMBEDDING,
                Character.DIRECTIONALITY_LEFT_TO_RIGHT_OVERRIDE,
                -> return LayoutDirection.Ltr
                Character.DIRECTIONALITY_RIGHT_TO_LEFT,
                Character.DIRECTIONALITY_RIGHT_TO_LEFT_ARABIC,
                Character.DIRECTIONALITY_RIGHT_TO_LEFT_EMBEDDING,
                Character.DIRECTIONALITY_RIGHT_TO_LEFT_OVERRIDE,
                -> return LayoutDirection.Rtl
                Character.DIRECTIONALITY_LEFT_TO_RIGHT_ISOLATE,
                Character.DIRECTIONALITY_RIGHT_TO_LEFT_ISOLATE,
                Character.DIRECTIONALITY_FIRST_STRONG_ISOLATE,
                -> {
                    i = skipIsolate(text, i + Character.charCount(cp))
                    continue
                }
            }
            i += Character.charCount(cp)
        }
        return null
    }

    /** [firstStrong], or the app language's direction when the text has no strong character. */
    fun resolve(text: CharSequence, appRtl: Boolean): LayoutDirection =
        firstStrong(text) ?: if (appRtl) LayoutDirection.Rtl else LayoutDirection.Ltr

    /**
     * For a text field whose content changes as the user types: per-paragraph
     * content direction, with the app language deciding an empty field (so
     * the caret of an empty composer sits where an ar/fa user starts typing).
     * Under an LTR language this is exactly the theme's TextDirection.Content.
     */
    fun fieldDirection(appRtl: Boolean): TextDirection =
        if (appRtl) TextDirection.ContentOrRtl else TextDirection.ContentOrLtr

    fun isRtlLanguage(locale: Locale): Boolean = SettingsRtl.isRtlLanguage(locale)

    /** Index just past the backtick-delimited code starting at [start]. */
    private fun skipCode(text: CharSequence, start: Int): Int {
        val n = text.length
        var k = start
        while (k < n && text[k] == '`') k++
        val ticks = k - start
        var j = k
        while (j < n) {
            if (text[j] == '`') {
                var m = j
                while (m < n && text[m] == '`') m++
                if (m - j == ticks) return m
                j = m
            } else {
                j++
            }
        }
        return n
    }

    /** Index just past the PDI closing an isolate whose content starts at [from] (nesting counted). */
    private fun skipIsolate(text: CharSequence, from: Int): Int {
        var depth = 1
        var i = from
        while (i < text.length) {
            when (text[i]) {
                '⁦', '⁧', '⁨' -> depth++
                '⁩' -> if (--depth == 0) return i + 1
            }
            i++
        }
        return text.length
    }
}

/** True when the app's current language lays out right-to-left content by default (ar, fa). */
@Composable
@ReadOnlyComposable
fun appLanguageIsRtl(): Boolean {
    val locales = LocalConfiguration.current.locales
    val locale = if (locales.isEmpty) Locale.getDefault() else locales[0]
    return ContentDirection.isRtlLanguage(locale)
}

/**
 * Lays [content] out in [direction] when it is RTL; adds nothing for LTR, so
 * left-to-right content composes exactly as it did before.
 */
@Composable
fun ProvideContentDirection(direction: LayoutDirection, content: @Composable () -> Unit) {
    if (direction == LayoutDirection.Rtl && LocalLayoutDirection.current != LayoutDirection.Rtl) {
        CompositionLocalProvider(LocalLayoutDirection provides LayoutDirection.Rtl) { content() }
    } else {
        content()
    }
}

/**
 * Pins [content] (code, tables, math) left-to-right inside an RTL block; adds
 * nothing when the surroundings are already LTR, which is everywhere today.
 */
@Composable
fun KeepLtr(content: @Composable () -> Unit) {
    if (LocalLayoutDirection.current == LayoutDirection.Rtl) {
        CompositionLocalProvider(LocalLayoutDirection provides LayoutDirection.Ltr) { content() }
    } else {
        content()
    }
}
