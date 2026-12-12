package com.openminis.app.ui.settings

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.node.RootForTest
import androidx.compose.ui.semantics.SemanticsNode
import androidx.compose.ui.semantics.SemanticsProperties
import androidx.compose.ui.semantics.getOrNull
import androidx.compose.ui.unit.dp
import com.openminis.app.config.ConfigRisk
import com.openminis.app.config.confirm.PendingConfigChangeItem
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper
import java.io.File

/**
 * [UI-261114-08] The minis-config approval dialog, laid out for real at phone
 * widths. The old rows put a setting's name and its switch in one unweighted
 * row, and the old and the new value side by side: a long name ran under the
 * switch or pushed it off the card, and a long value cut the other one off.
 * Also writes a PNG of each case under build/ui-261114-08 for a visual check.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class, qualifiers = "w411dp-h891dp-420dpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ConfigConfirmCardLayoutTest {

    private fun item(
        name: String,
        path: String,
        old: String,
        new: String,
        verb: String = "set",
        risk: ConfigRisk = ConfigRisk.NORMAL,
        approved: Boolean = true,
    ) = PendingConfigChangeItem(
        id = path, displayName = name, path = path, oldDisplay = old, newDisplay = new,
        verb = verb, risk = risk, isApproved = approved,
    )

    private val batch = listOf(
        item("Notify about questions in the background", "agentTools.userAsk.notifyInBackground", "true", "false"),
        item("Update channel", "updates.channel", "beta", "stable", risk = ConfigRisk.SENSITIVE),
        item(
            "Models Minis can call at runtime, including image, voice and video models from every provider",
            "defaults.agentLoopEntries",
            "[\"EE657185-F684-44FC-A0C8-BA23F12D80CC/deepseek-flash\", \"2231F70D/gpt-image-2\"]",
            "[\"EE657185-F684-44FC-A0C8-BA23F12D80CC/deepseek-flash\", \"2231F70D/gpt-image-2\", \"EE657185-F684-44FC-A0C8-BA23F12D80CC/deepseek-asr\"]",
            verb = "append",
        ),
        item("Allow minis-config", "permissions.minisConfig.enabled", "true", "false", risk = ConfigRisk.DESTRUCTIVE),
        item("Backup device name", "backup.deviceName", "", "Pixel 6 test phone, second shelf", verb = "add", approved = false),
    )

    private class Shot(val nodes: List<SemanticsNode>, val widthPx: Int, val density: Float) {
        fun tagged(tag: String): List<Rect> =
            nodes.filter { it.config.getOrNull(SemanticsProperties.TestTag) == tag }.map { it.boundsInRoot }
    }

    private fun collect(node: SemanticsNode, into: MutableList<SemanticsNode>) {
        into.add(node)
        node.children.forEach { collect(it, into) }
    }

    private fun findRoot(v: View): RootForTest? {
        if (v is RootForTest) return v
        if (v is ViewGroup) for (i in 0 until v.childCount) findRoot(v.getChildAt(i))?.let { return it }
        return null
    }

    /** Lays [content] out [widthDp] wide, saves it as [name].png and returns what was laid out. */
    private fun render(name: String, widthDp: Int, dark: Boolean = false, content: @Composable () -> Unit): Shot {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val scheme = if (dark) darkColorScheme() else lightColorScheme()
        activity.setContent {
            MaterialTheme(colorScheme = scheme) {
                Box(
                    Modifier.width(widthDp.dp).background(if (dark) Color(0xFF101014) else Color(0xFFE9E9EE)).padding(12.dp),
                ) { content() }
            }
        }
        ShadowLooper.idleMainLooper()
        val root: View = activity.findViewById(android.R.id.content)
        val density = activity.resources.displayMetrics.density
        val nodes = ArrayList<SemanticsNode>()
        val owner = findRoot(root)!!.semanticsOwner
        collect(owner.unmergedRootSemanticsNode, nodes)
        val bottom = nodes.maxOf { it.boundsInRoot.bottom }.toInt()
        val widthPx = (widthDp * density).toInt()
        val bitmap = Bitmap.createBitmap(widthPx, bottom + (12 * density).toInt(), Bitmap.Config.ARGB_8888)
        Canvas(bitmap).apply { root.draw(this) }
        val out = File("build/ui-261114-08").apply { mkdirs() }
        File(out, "$name.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        return Shot(nodes, widthPx, density)
    }

    /** The English resources: unit tests run without the app's resource table. */
    private fun strings(count: Int) = ConfigConfirmStrings(
        title = if (count > 1) "Confirm $count changes" else "Confirm change",
        cancel = "Cancel", apply = "Apply", rejectAll = "Reject All",
        riskDestructive = "This may affect later tool calls.",
        riskSensitive = "Reversible, but worth a quick look.",
        summaryHeader = "Summary",
    )

    private fun card(items: List<PendingConfigChangeItem>, caption: String? = "minis-config set-batch --file /tmp/changes.json") =
        @Composable {
            // Tall enough that nothing scrolls out of the capture.
            ConfigConfirmCard(items, caption, { _, _ -> }, {}, {}, Modifier.heightIn(max = 4000.dp), strings(items.size))
        }

    private fun assertRowsHold(shot: Shot, rows: Int, label: String) {
        val cards = shot.tagged(ConfigConfirmTags.ROW)
        val names = shot.tagged(ConfigConfirmTags.NAME)
        val switches = shot.tagged(ConfigConfirmTags.SWITCH)
        assertEquals("$label rows", rows, cards.size)
        assertEquals("$label names", rows, names.size)
        assertEquals("$label switches", rows, switches.size)
        for (i in 0 until rows) {
            val card = cards[i]; val name = names[i]; val sw = switches[i]
            assertTrue("$label row $i: the name ends before the switch", name.right <= sw.left - 8 * shot.density + 0.5f)
            assertTrue("$label row $i: the switch is inside the card", sw.right <= card.right && sw.left >= card.left)
            assertTrue("$label row $i: the switch keeps its full width", sw.width >= 48 * shot.density)
            assertTrue("$label row $i: the name is inside the card", name.left >= card.left && name.right <= card.right)
            assertTrue("$label row $i: the card is inside the screen", card.right <= shot.widthPx && card.left >= 0)
        }
        // Old and new values are stacked and each stays inside its card.
        val olds = shot.tagged(ConfigConfirmTags.OLD_VALUE)
        val news = shot.tagged(ConfigConfirmTags.NEW_VALUE)
        for (v in olds + news) {
            val card = cards.first { it.top <= v.top && it.bottom >= v.bottom }
            assertTrue("$label: a value leaves its card", v.left >= card.left && v.right <= card.right)
        }
        for (o in olds) {
            val below = news.filter { it.top >= o.bottom - 0.5f }
            val sameCard = cards.first { it.top <= o.top && it.bottom >= o.bottom }
            val pair = news.firstOrNull { it.top >= sameCard.top && it.bottom <= sameCard.bottom } ?: continue
            assertTrue("$label: the new value is under the old one, not beside it", pair in below)
        }
    }

    @Test
    @Config(qualifiers = "w411dp-h2600dp-420dpi")
    fun `a batch with long names and values - phone width`() {
        assertRowsHold(render("after_batch_light", 411, content = card(batch)), 5, "411dp")
    }

    @Test
    @Config(qualifiers = "w411dp-h2600dp-420dpi")
    fun `the same batch on a narrow screen and in dark`() {
        assertRowsHold(render("after_batch_narrow", 320, content = card(batch)), 5, "320dp")
        assertRowsHold(render("after_batch_dark", 411, dark = true, content = card(batch)), 5, "dark")
    }

    @Test
    fun `a single change has no switch and both buttons share the width`() {
        val shot = render("after_single", 411, content = card(listOf(batch[1]), caption = "minis-config set updates.channel stable"))
        assertEquals(1, shot.tagged(ConfigConfirmTags.ROW).size)
        assertTrue("one change is decided by the buttons", shot.tagged(ConfigConfirmTags.SWITCH).isEmpty())
        val cancel = shot.tagged(ConfigConfirmTags.CANCEL).single()
        val apply = shot.tagged(ConfigConfirmTags.APPLY).single()
        assertEquals(cancel.width, apply.width, 1.5f)
        assertTrue(cancel.right < apply.left)
        assertTrue("buttons are full size", cancel.height >= 48 * shot.density - 0.5f)
    }

    @Test
    fun `the buttons stay under a list that does not fit`() {
        val many = (1..12).map { item("Setting number $it", "group.setting$it", "old value $it", "new value $it") }
        val shot = render("after_scrolling", 411) {
            ConfigConfirmCard(many, "minis-config set-batch", { _, _ -> }, {}, {}, Modifier.heightIn(max = 560.dp), strings(many.size))
        }
        val apply = shot.tagged(ConfigConfirmTags.APPLY).single()
        assertTrue("Apply is laid out inside the 560dp card", apply.bottom <= (560 + 12) * shot.density + 0.5f)
        assertTrue("the list scrolls: not every row is composed", shot.tagged(ConfigConfirmTags.ROW).size < 12)
    }
}
