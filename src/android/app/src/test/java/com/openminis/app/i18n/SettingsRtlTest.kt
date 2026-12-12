package com.openminis.app.i18n

import androidx.compose.material3.Typography
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.LayoutDirection
import com.openminis.app.ui.navigation.Routes
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.util.Locale

/** [FEAT-261105-12] Settings-type screens mirror under ar/fa only. */
class SettingsRtlTest {

    /** Routes that must never be mirrored, in any language. */
    private val ltrRoutes = listOf(
        Routes.SESSION_LIST,
        Routes.CHAT,
        Routes.TERMINAL,
        Routes.FILE_BROWSER,
        Routes.FILE_PREVIEW,
        Routes.CHAT_FILES,
        Routes.AGENT_TRANSCRIPT,
        Routes.SKILL_DETAIL,
        Routes.SKILL_FILE,
        Routes.MEMORY_FILE_EDIT,
        Routes.SOUL,
        Routes.LOGS,
        Routes.LOG_DETAIL,
        Routes.CONFIG_AUDIT_DETAIL,
        Routes.SCHEDULED_TASKS,
        Routes.SCHEDULED_TASK_EDIT,
        Routes.ONBOARDING_MODELS,
    )

    private val allRoutes = SettingsRtl.MIRRORED_ROUTES + ltrRoutes + listOf<String?>(null, "unknown")

    @Test
    fun `no other language gets any override - layout identical to before`() {
        val others = listOf(
            "en", "zh", "zh-Hant", "ja", "ko", "de", "fr", "es", "pt-BR", "ru", "it", "nl", "pl", "tr",
            "id", "ms", "fil", "th", "vi", "uk", "ro", "hr", "hu", "cs",
            // other RTL scripts are not part of this change either
            "he", "ur",
        )
        for (tag in others) {
            val locale = Locale.forLanguageTag(tag)
            for (route in allRoutes) {
                assertNull("$tag $route", SettingsRtl.overrideFor(route, locale))
            }
        }
    }

    @Test
    fun `ar and fa mirror every whitelisted settings route`() {
        for (tag in listOf("ar", "fa", "ug", "ar-EG", "fa-IR", "ug-CN")) {
            val locale = Locale.forLanguageTag(tag)
            for (route in SettingsRtl.MIRRORED_ROUTES) {
                assertEquals("$tag $route", LayoutDirection.Rtl, SettingsRtl.overrideFor(route, locale))
            }
        }
    }

    @Test
    fun `ar and fa keep chat, terminal, files and editors left-to-right`() {
        for (tag in listOf("ar", "fa", "ug")) {
            val locale = Locale.forLanguageTag(tag)
            // null = inherit the app-wide LTR set by LocaleWrap.forceLtr
            for (route in ltrRoutes) assertNull("$tag $route", SettingsRtl.overrideFor(route, locale))
            assertNull(SettingsRtl.overrideFor(null, locale))
        }
    }

    @Test
    fun `whitelist holds the core settings pages and no chat-like route`() {
        for (r in listOf(Routes.SETTINGS, Routes.APPEARANCE, Routes.PROVIDER_LIST, Routes.PROVIDER_DETAIL, Routes.ABOUT, Routes.ENV_VARS)) {
            assertTrue(r, r in SettingsRtl.MIRRORED_ROUTES)
        }
        for (r in ltrRoutes) assertTrue(r, r !in SettingsRtl.MIRRORED_ROUTES)
    }

    @Test
    fun `mirrored typography aligns every style right and changes nothing else`() {
        val base = Typography()
        val m = SettingsRtl.mirroredTypography(base)
        val pairs = listOf(
            base.displayLarge to m.displayLarge, base.displayMedium to m.displayMedium, base.displaySmall to m.displaySmall,
            base.headlineLarge to m.headlineLarge, base.headlineMedium to m.headlineMedium, base.headlineSmall to m.headlineSmall,
            base.titleLarge to m.titleLarge, base.titleMedium to m.titleMedium, base.titleSmall to m.titleSmall,
            base.bodyLarge to m.bodyLarge, base.bodyMedium to m.bodyMedium, base.bodySmall to m.bodySmall,
            base.labelLarge to m.labelLarge, base.labelMedium to m.labelMedium, base.labelSmall to m.labelSmall,
        )
        for ((b, r) in pairs) {
            assertEquals(TextAlign.Right, r.textAlign)
            assertEquals(b.copy(textAlign = TextAlign.Right), r)
        }
    }

    /**
     * A path at the start of a token ("/v1", "/root") inside an RTL sentence
     * shows its slash on the wrong side unless an LRM precedes it.
     */
    @Test
    fun `ar and fa paths carry an LRM before the leading slash`() {
        val bare = Regex("""(^|[ >"«(])/(?=[A-Za-z0-9_.{}-])""")
        for (dir in listOf("values-ar", "values-fa", "values-ug")) {
            File("src/main/res/$dir").listFiles { f -> f.name.endsWith(".xml") }!!.forEach { f ->
                f.readLines().forEachIndexed { i, line ->
                    if ("<string" in line || "<item" in line) {
                        assertTrue("${f.path}:${i + 1} $line", !bare.containsMatchIn(line))
                    }
                }
            }
        }
        val line = File("src/main/res/values-ar/strings.xml").readLines()
            .single { "name=\"provider_detail_auto_append_v1\"" in it }
        assertTrue(line, line.contains("\\u200E/v1"))
    }
}
