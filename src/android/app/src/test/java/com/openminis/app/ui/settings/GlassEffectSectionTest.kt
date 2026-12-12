package com.openminis.app.ui.settings

import com.openminis.app.ProductionSources
import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test

/** [UI-261102-08] The setting's wiring; its rules are in ChatGlassPolicyTest. */
class GlassEffectSectionTest {
    private val section = ProductionSources.read("ui/settings/GlassEffectSection.kt")

    @Test fun `below API 31 there is no section at all, not greyed rows`() {
        assertTrue(section.contains("if (!glassSettingShown(Build.VERSION.SDK_INT)) return"))
        assertTrue(ProductionSources.read("ui/settings/AppearanceScreen.kt").contains("GlassEffectSection(prefs)"))
    }

    @Test fun `a row writes the setting's token, under the key minis-config uses`() {
        assertTrue(section.contains("prefs.edit().putString(KEY_GLASS_STYLE, level.token).apply()"))
    }

    @Test fun `a row that cannot be chosen says why`() {
        assertTrue(section.contains("enabled = option == GlassOption.Available"))
        assertTrue(section.contains("R.string.appearance_glass_requires_13"))
        assertTrue(section.contains("R.string.appearance_glass_unsupported"))
    }

    @Test fun `English and both Chinese have every string`() {
        val names = listOf(
            "appearance_section_glass", "appearance_glass_off", "appearance_glass_subtle", "appearance_glass_standard",
            "appearance_glass_strong", "appearance_glass_footer", "appearance_glass_following_system",
            "appearance_glass_requires_13", "appearance_glass_unsupported",
        )
        for (dir in listOf("values", "values-zh", "values-zh-rTW")) {
            val xml = File("src/main/res/$dir/strings.xml").readText()
            names.forEach { assertTrue("$dir: $it", xml.contains("name=\"$it\"")) }
        }
    }
}
