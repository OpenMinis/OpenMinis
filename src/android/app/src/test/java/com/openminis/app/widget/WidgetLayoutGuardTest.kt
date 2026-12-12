package com.openminis.app.widget

import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * [FEAT-WIDGET-REMOVE-TODO-ANDROID] Widget layouts may only use the view
 * classes RemoteViews accepts. One plain `<View>` (a divider) once made the
 * launcher show "Can't load widget" for the whole Chats widget, and nothing at
 * build time said so. Kept when the feature that caused it was removed.
 */
class WidgetLayoutGuardTest {

    /** The classes carrying @RemoteView that these layouts may use. */
    private val allowed = setOf(
        "LinearLayout", "FrameLayout", "RelativeLayout", "GridLayout",
        "TextView", "ImageView", "ImageButton", "Button", "ProgressBar", "ListView", "GridView",
        "StackView", "AdapterViewFlipper", "ViewFlipper", "Chronometer", "AnalogClock", "TextClock", "ViewStub",
    )

    @Test
    fun `every widget layout uses only classes RemoteViews can inflate`() {
        val layouts = File("src/main/res/layout").listFiles { f -> f.name.startsWith("widget_") && f.extension == "xml" }!!
        assertTrue("widget layouts not found (cwd=${File(".").absolutePath})", layouts.size >= 6)
        val offenders = layouts.flatMap { file ->
            Regex("<([A-Za-z][A-Za-z0-9_.]*)").findAll(file.readText().replace(Regex("<!--.*?-->", RegexOption.DOT_MATCHES_ALL), ""))
                .map { it.groupValues[1] }
                .filter { it !in allowed }
                .map { "${file.name}: <$it>" }
                .toList()
        }
        assertTrue("not inflatable in a widget: $offenders", offenders.isEmpty())
    }

    @Test
    fun `the picker previews stay in step with the real layouts`() {
        // The preview is a copy with sample content; a view added to one and
        // not the other is how the two drift.
        fun ids(name: String) = Regex("@\\+id/([a-z_]+)").findAll(File("src/main/res/layout/$name").readText())
            .map { it.groupValues[1] }.toSet()
        assertTrue(ids("widget_chats.xml") == ids("widget_chats_preview.xml"))
        assertTrue(ids("widget_usage.xml") == ids("widget_usage_preview.xml"))
    }
}
