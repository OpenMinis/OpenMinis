package com.openminis.app.i18n

import androidx.compose.ui.text.style.TextDirection
import androidx.compose.ui.unit.LayoutDirection.Ltr
import androidx.compose.ui.unit.LayoutDirection.Rtl
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** [FEAT-261105-14] First-strong-character direction for chat content. */
class ContentDirectionTest {

    private fun fs(s: String) = ContentDirection.firstStrong(s)

    @Test fun `arabic and persian are rtl`() {
        assertEquals(Rtl, fs("مرحبا بالعالم"))
        assertEquals(Rtl, fs("سلام دنیا"))
        assertEquals(Rtl, fs("שלום")) // Hebrew is R too; app-language gating is separate
    }

    @Test fun `latin and cjk are ltr`() {
        assertEquals(Ltr, fs("Hello"))
        assertEquals(Ltr, fs("你好"))
        assertEquals(Ltr, fs("こんにちは"))
    }

    @Test fun `leading spaces punctuation digits and symbols are skipped`() {
        assertEquals(Rtl, fs("   مرحبا"))
        assertEquals(Rtl, fs("«مرحبا»"))
        assertEquals(Rtl, fs("1. مرحبا"))
        assertEquals(Rtl, fs("2026-11-05 — مرحبا"))
        assertEquals(Rtl, fs("**مرحبا** world"))
        assertEquals(Rtl, fs("(٣) مرحبا")) // Arabic-Indic digits are AN, not strong
        assertEquals(Rtl, fs("🙂 مرحبا"))
        assertEquals(Ltr, fs("> 42% done مرحبا"))
        assertEquals(Ltr, fs("\n\n   Hello مرحبا"))
    }

    @Test fun `english first means ltr even with arabic after`() {
        assertEquals(Ltr, fs("Minis هو مساعد"))
        assertEquals(Rtl, fs("مساعد Minis"))
    }

    @Test fun `no strong character gives null`() {
        assertNull(fs(""))
        assertNull(fs("   "))
        assertNull(fs("123 456"))
        assertNull(fs("!?.,;:-()"))
        assertNull(fs("٣٤٥"))
    }

    @Test fun `code spans and fences are skipped`() {
        assertEquals(Rtl, fs("`ls -la` يعرض الملفات"))
        assertEquals(Rtl, fs("``a`b`` مرحبا"))
        assertEquals(Rtl, fs("```\ncode here\n```\nمرحبا"))
        assertEquals(Ltr, fs("`مرحبا` hello"))
    }

    @Test fun `unclosed code span skips to the end so streaming cannot flip`() {
        assertNull(fs("`npm install"))
        // once the span closes, the first letter after it decides
        assertEquals(Rtl, fs("`npm install` ثم"))
    }

    @Test fun `isolates are skipped and marks count`() {
        assertEquals(Rtl, fs("⁦abc⁩ مرحبا"))
        assertEquals(Rtl, fs("⁨⁦x⁩y⁩ مرحبا"))
        assertEquals(Ltr, fs("‎123"))
        assertEquals(Rtl, fs("‏123"))
    }

    @Test fun `streaming prefixes never change a settled direction`() {
        for (full in listOf("مرحبا، هذا اختبار. Hello world, `code` و 100%.", "Hello مرحبا world")) {
            val settled = fs(full)
            var seen: Any? = null
            for (end in 1..full.length) {
                val d = fs(full.substring(0, end)) ?: continue
                if (seen == null) seen = d
                assertEquals("prefix $end of $full", seen, d)
            }
            assertEquals(settled, seen)
        }
    }

    @Test fun `resolve falls back to the app language only when there is no strong character`() {
        assertEquals(Ltr, ContentDirection.resolve("123", appRtl = false))
        assertEquals(Rtl, ContentDirection.resolve("123", appRtl = true))
        assertEquals(Ltr, ContentDirection.resolve("Hello", appRtl = true))
        assertEquals(Rtl, ContentDirection.resolve("مرحبا", appRtl = false))
    }

    @Test fun `field direction is the theme's content direction under ltr languages`() {
        assertEquals(TextDirection.ContentOrLtr, ContentDirection.fieldDirection(appRtl = false))
        assertEquals(TextDirection.ContentOrRtl, ContentDirection.fieldDirection(appRtl = true))
    }
}
