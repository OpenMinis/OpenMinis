package com.openminis.app.ui.sessions

import com.openminis.app.IosSources
import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [PAR-261104-02] Long-pressing New Chat on the home list offers a new chat in
 * each model group, as iOS's `homeNewChatToolbarButton` / `newChatFAB` do.
 *
 * Android had the menu since 6c16f88ad, but the button was a
 * FloatingActionButton with the long-press clickable stacked on its modifier:
 * the FAB's own Surface clickable sits inside that chain, takes the press
 * first, and turns a long press into its onClick. Measured on a Pixel 6: a
 * 900 ms press opened a new chat. These guards keep one clickable owning both
 * gestures, and keep the menu's rows and title matching iOS.
 */
class NewChatGroupMenuParityTest {

    private val source = ProductionSources.read("ui/sessions/SessionListScreen.kt")

    /** The new-chat button's block in DualFabRow, up to the search button. */
    private val chatFab: String by lazy {
        val start = source.indexOf("val chatFab: @Composable () -> Unit = {")
        val end = source.indexOf("val searchFab: @Composable () -> Unit = {", start)
        assertTrue("chatFab block not found", start >= 0 && end > start)
        source.substring(start, end)
    }

    @Test fun `the new chat button is not a FloatingActionButton, whose own click swallows the long press`() {
        assertFalse(
            "a FloatingActionButton's inner clickable takes the long press before ours",
            Regex("""(?m)^\s*FloatingActionButton\(""").containsMatchIn(chatFab),
        )
        assertEquals("exactly one clickable owns tap and long press", 1, Regex("""\.combinedClickable\(""").findAll(chatFab).count())
        assertFalse("no second click source", Regex("""\.clickable\(""").containsMatchIn(chatFab))
        val clickable = chatFab.substringAfter(".combinedClickable(").substringBefore("),\n            )")
        assertTrue(clickable.contains("onClick = onNewChat"))
        assertTrue(clickable.contains("showGroupMenu = true"))
    }

    @Test fun `with no model groups a long press offers nothing, as iOS shows a plain button`() {
        assertTrue(chatFab.contains("onLongClick = if (topGroups.isNotEmpty())"))
    }

    @Test fun `the menu lists at most ten groups, as iOS's prefix(10)`() {
        assertTrue(source.contains("modelGroups.take(10)"))
        val ios = IosSources.declaring("var homeNewChatToolbarButton: some View")
        assertTrue(ios.contains("config.modelGroups.prefix(10)"))
    }

    @Test fun `the menu title is iOS's New Chat with Group section, worded as iOS in en, zh-Hans and zh-Hant`() {
        assertTrue(chatFab.contains("R.string.sessionlist_new_chat_with_group"))
        val ios = IosSources.declaring("var homeNewChatToolbarButton: some View")
        assertTrue(ios.contains("""Section(AppLocalized("New Chat with Group"))"""))
        val xc = File(IosSources.root, "Localizable.xcstrings").readText()
        for ((androidDir, iosLocale) in listOf("values" to "en", "values-zh" to "zh-Hans", "values-zh-rTW" to "zh-Hant")) {
            assertEquals(
                "$androidDir vs iOS $iosLocale",
                iosValue(xc, "New Chat with Group", iosLocale),
                androidString(androidDir, "sessionlist_new_chat_with_group"),
            )
        }
    }

    private fun androidString(dir: String, name: String): String {
        val res = File(ProductionSources.mainRoot(), "../../../../res/$dir/strings.xml")
        val m = Regex("""<string name="$name">([^<]*)</string>""").find(res.readText())
        return m?.groupValues?.get(1) ?: error("$name missing in $dir")
    }

    /** The catalog value of [key] in [locale], read as text (the file is one 80k-line JSON). */
    private fun iosValue(xc: String, key: String, locale: String): String {
        val entry = xc.substringAfter("\n    \"$key\" : {", "")
        assertTrue("$key not in Localizable.xcstrings", entry.isNotEmpty())
        val loc = entry.substringAfter("\"$locale\" : {", "")
        assertTrue("$key has no $locale", loc.isNotEmpty())
        return Regex(""""value" : "([^"]*)"""").find(loc)!!.groupValues[1]
    }
}
