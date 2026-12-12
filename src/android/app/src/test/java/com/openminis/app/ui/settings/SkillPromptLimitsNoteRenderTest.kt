package com.openminis.app.ui.settings

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import com.openminis.app.data.repository.SkillPromptText
import com.openminis.app.ui.theme.MinisTheme
import java.io.File
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper

/**
 * [FEAT-261123-03] Renders the top of the Skills list as the screen builds
 * it - the limits note (open or folded), then the Installed section with a
 * skill far over the description limit and a short one - to PNGs under
 * build/feat-261123-03 for a visual check, and asserts no orange warning
 * colour is drawn and that folding hides the text. Strings come from res
 * XML (Robolectric here cannot load app resources).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class SkillPromptLimitsNoteRenderTest {

    private fun str(loc: String, name: String): String {
        val dir = if (loc.isEmpty()) "values" else "values-$loc"
        val xml = File("src/main/res/$dir/strings.xml").readText()
        val raw = Regex("<string name=\"$name\">([^<]*)</string>").find(xml)!!.groupValues[1]
        return raw.replace("\\'", "'").replace("\\\"", "\"").replace("&amp;", "&")
    }

    private fun render(name: String, loc: String, dark: Boolean, expanded: Boolean): Bitmap {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val labels = SkillPromptLimitsNoteLabels(
            title = str(loc, "skill_prompt_limits_note_title"),
            body = String.format(str(loc, "skill_prompt_limits_note_body"), SkillPromptText.DESCRIPTION_LIMIT, SkillPromptText.TRIGGERS_LIMIT),
        )
        val long = "TEST-ZZ long description. " + "Use this skill when the user asks about invoices, receipts and expense reports. ".repeat(6)
        check(SkillPromptText.length(long) > SkillPromptText.DESCRIPTION_LIMIT)
        activity.setContent {
            MinisTheme(darkTheme = dark) {
                Column(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.surface)) {
                    SkillPromptLimitsNote(expanded = expanded, onToggle = {}, labels = labels)
                    SettingsSection(header = str(loc, "skill_section_installed"), footer = str(loc, "skill_section_footer")) {
                        SettingsRow(
                            title = "TEST-ZZ-long-skill",
                            subtitle = long,
                            showChevron = true,
                            onClick = {},
                            trailing = { SettingsSwitch(checked = true, onCheckedChange = {}) },
                        )
                        SettingsRow(
                            title = "TEST-ZZ-short-skill",
                            subtitle = "Short description.",
                            showChevron = true,
                            showDivider = false,
                            onClick = {},
                            trailing = { SettingsSwitch(checked = false, onCheckedChange = {}) },
                        )
                    }
                }
            }
        }
        ShadowLooper.idleMainLooper()
        val root: View = activity.findViewById(android.R.id.content)
        val bitmap = Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888)
        root.draw(Canvas(bitmap))
        val out = File("build/feat-261123-03").apply { mkdirs() }
        File(out, "$name.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        return bitmap
    }

    /** Pixels close to the old warning orange (#FF9500). */
    private fun orangePixels(b: Bitmap): Int {
        var n = 0
        for (y in 0 until b.height step 2) for (x in 0 until b.width step 2) {
            val p = b.getPixel(x, y)
            if (android.graphics.Color.red(p) > 220 && android.graphics.Color.green(p) in 120..175 && android.graphics.Color.blue(p) < 60) n++
        }
        return n
    }

    private fun both(name: String, loc: String, dark: Boolean) {
        val open = render("${name}_open", loc, dark, expanded = true)
        val folded = render("${name}_folded", loc, dark, expanded = false)
        assertEquals("no orange (open)", 0, orangePixels(open))
        assertEquals("no orange (folded)", 0, orangePixels(folded))
        // The switch's "on" track is the first strongly blue pixel column
        // crossing below the note; folding the note moves it up.
        val blue = { p: Int -> android.graphics.Color.blue(p) > 180 && android.graphics.Color.red(p) < 120 }
        val openY = (0 until open.height).firstOrNull { y -> (0 until open.width).any { blue(open.getPixel(it, y)) } } ?: -1
        val foldedY = (0 until folded.height).firstOrNull { y -> (0 until folded.width).any { blue(folded.getPixel(it, y)) } } ?: -1
        assertTrue("folding hides the text ($openY vs $foldedY)", foldedY in 0 until openY)
    }

    @Test fun `en light`() = both("note_en_light", "", false)

    @Test fun `en dark`() = both("note_en_dark", "", true)

    @Test fun `zh light`() = both("note_zh_light", "zh", false)

    @Test fun `zh-TW dark`() = both("note_zh_tw_dark", "zh-rTW", true)

    @Test @Config(qualifiers = "w320dp-h640dp-xhdpi")
    fun `ru small screen`() = both("note_ru_small", "ru", false)

    @Test @Config(qualifiers = "w320dp-h640dp-xhdpi")
    fun `de small screen dark`() = both("note_de_small_dark", "de", true)
}
