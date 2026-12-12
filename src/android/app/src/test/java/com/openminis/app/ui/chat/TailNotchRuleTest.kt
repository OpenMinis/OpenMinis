package com.openminis.app.ui.chat

import android.view.View
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.ViewRootForTest
import androidx.compose.ui.unit.dp
import androidx.core.view.children
import com.openminis.app.ProductionSources
import java.util.concurrent.TimeUnit
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.shadows.ShadowLooper

/**
 * [FIX-261116-11] How far the list's last row comes down beside the tool
 * preview thumbnail, decided while the row is measured.
 *
 * A row 400 wide at density 1: the thumbnail's inner edge is 106 from the
 * row's side (12 + 10 + 100 from the bar's column, which is 16 wider than the
 * row on each side), so a line is clear when it ends at 288 or before (6
 * short of the thumbnail); with a rise of 27 and 8 kept above the bar, the thumbnail's
 * top is 19 above the row's bottom, so a line is clear when its bottom is 25
 * or more above it.
 */
class TailNotchRuleTest {
    private val width = 400f
    private val height = 200f
    private val notch = TailNotchRule.notch(width, rise = 27f, listGap = 8f, density = 1f, onRight = true)!!

    private fun line(aboveBottom: Float, reach: Float) = TailNotchRule.Line(maxY = height - aboveBottom, reach = reach)
    private fun drop(vararg lines: TailNotchRule.Line) = TailNotchRule.drop(lines.toList(), height, width, notch, 1f)

    @Test fun `the notch is derived from the row's width and the bar's fixed metrics alone`() {
        assertEquals(112f, notch.width, 0f)
        assertEquals(25f, notch.band, 0f)
        assertEquals(27f, notch.rise, 0f)
        assertEquals("one buffer, not a margin per side", 6f, TailNotchRule.BUFFER, 0f)
        assertNull("no thumbnail above the bar", TailNotchRule.notch(width, 0f, 8f, 1f, true))
        assertNull("a row narrower than the thumbnail's reach", TailNotchRule.notch(106f, 27f, 8f, 1f, true))
        val dense = TailNotchRule.notch(1080f, 27f * 2.625f, 8f * 2.625f, 2.625f, true)!!
        assertEquals("dp scale with the screen", 112f * 2.625f, dense.width, 0.01f)
        assertEquals(25f * 2.625f, dense.band, 0.01f)
    }

    @Test fun `short lines leave the row all the way down`() {
        assertEquals(27f, drop(line(0f, 200f), line(24f, 280f)), 0f)
        assertEquals("nothing to judge is nothing in the way", 27f, drop(), 0f)
    }

    @Test fun `only a line that meets the thumbnail counts - a long line above it does not`() {
        // The last line is short; the line above it runs the full width but ends 26 above the bottom.
        assertEquals(27f, drop(line(0f, 150f), line(26f, 400f), line(50f, 400f)), 0f)
        // The same line one px inside the band: the row stops just short of all the way.
        assertEquals(26f, drop(line(0f, 150f), line(24f, 400f), line(48f, 400f)), 0f)
    }

    @Test fun `a last line under the thumbnail keeps the row above it`() {
        // It could come down by 2 only: not worth a move.
        assertEquals(0f, drop(line(0f, 400f), line(24f, 400f)), 0f)
        assertEquals(0f, drop(line(0f, 289f)), 0f)
    }

    @Test fun `touching the buffer is not meeting it`() {
        assertEquals("ends exactly 6 short of the thumbnail", 27f, drop(line(0f, 288f)), 0f)
        assertEquals("within the tolerance", 27f, drop(line(0f, 288.4f)), 0f)
        assertEquals("5 short", 0f, drop(line(0f, 289f)), 0f)
        assertEquals("bottom exactly 6 above the thumbnail's top", 27f, drop(line(25f, 400f)), 0f)
        assertTrue("5 above it", drop(line(24f, 400f)) < 27f)
    }

    @Test fun `the lowest line reaching the thumbnail decides, and a small drop is none`() {
        assertEquals(27f - 5f, drop(line(0f, 100f), line(20f, 400f)), 0f)
        assertEquals("12 is the least worth moving for", 12f, drop(line(0f, 100f), line(10f, 400f)), 0f)
        assertEquals(0f, drop(line(0f, 100f), line(9f, 400f)), 0f)
        assertEquals("the lower of two", 12f, drop(line(10f, 400f), line(20f, 400f)), 0f)
    }

    @Test fun `the same input gives the same answer every time`() {
        val lines = listOf(line(0f, 150f), line(24f, 400f), line(48f, 380f))
        val first = TailNotchRule.drop(lines, height, width, notch, 1f)
        repeat(20) { assertEquals(first, TailNotchRule.drop(lines, height, width, notch, 1f), 0f) }
        repeat(20) { assertEquals(notch, TailNotchRule.notch(width, 27f, 8f, 1f, true)) }
    }

    @Test fun `a notch moved by less than half a px is the same notch`() {
        assertTrue(TailNotchRule.same(notch, TailNotchRule.notch(width + 0.4f, 27f, 8f, 1f, true)?.copy(width = notch.width + 0.4f)))
        assertFalse(TailNotchRule.same(notch, notch.copy(width = notch.width + 0.6f)))
        assertFalse(TailNotchRule.same(notch, notch.copy(onRight = false)))
        assertFalse(TailNotchRule.same(notch, null))
        assertTrue(TailNotchRule.same(null, null))
    }

    @Test fun `the rule is plain arithmetic - no layout, no clock, no reported frame`() {
        val rule = ProductionSources.read("ui/chat/PreviewTuck.kt")
            .substringAfter("// BEGIN TailNotchRule").substringBefore("// END TailNotchRule")
        for (word in listOf("LayoutCoordinates", "boundsInRoot", "currentTimeMillis", "delay(", "mutableStateOf", "thumbnailLeft")) {
            assertFalse(word, rule.contains(word))
        }
    }

    @Test fun `ChatScreen feeds the tuck once and its padding no longer follows it`() {
        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertTrue(screen.contains("PreviewTuckDriver(previewTuck, previewTuckActive, viewModel.isStreaming)"))
        assertFalse("no look taken from ChatScreen", screen.contains("previewTuck.tick("))
        assertFalse("the list's padding does not read the tuck", screen.contains("previewTuck.tucked"))
        assertTrue(screen.contains(".then(rowHold.modifier)\n                                .previewTuckSpace()"))
        val tuck = ProductionSources.read("ui/chat/PreviewTuck.kt")
        val driver = tuck.substringAfter("internal fun PreviewTuckDriver(").substringBefore("\n}")
        assertTrue("the look runs only while a reply streams", driver.contains("if (!streaming) return@LaunchedEffect"))
        val space = tuck.substringAfter("fun spaceFor(row: Placeable, rtl: Boolean): Int {").substringBefore("\n    }")
        for (word in listOf("thumbnailLeft", "thumbnailTop", "rowBottom", "coords()")) {
            assertFalse("a finished reply is not judged by a reported frame: $word", space.contains(word))
        }
        // The rule's LIST_PADDING is this list's side padding; the bar's column has the same cap.
        assertTrue(screen.contains(".widthIn(max = CHAT_MAX_CONTENT_WIDTH)\n                        .padding(horizontal = 16.dp)"))
        assertEquals(16f, TailNotchRule.LIST_PADDING, 0f)
        val text = ProductionSources.read("ui/chat/StreamingMarkdownText.kt")
        assertTrue(text.contains("Modifier.tailProbe(tuckNode.probe) { if (tuckNode !in previewTuck.texts) previewTuck.texts += tuckNode }"))
        assertTrue(text.contains("if (tuckNode != null) previewTuck?.textLaidOut()"))
    }
}

/** [FIX-261116-11] The tail row in a list: laid out once, at its final height, in the first frame. */
@RunWith(RobolectricTestRunner::class)
class TailNotchLayoutTest {
    private class Trace(val heights: List<Int>, val contentMeasures: Int, val tuck: PreviewTuckState, val density: Float)

    /**
     * A reversed list 320dp wide whose last row holds one box [boxWidth] dp
     * wide and 30dp tall: the thumbnail's inner edge is at 214, so a box is
     * clear up to 208. The thumbnail never reports where it is.
     */
    private fun trace(
        boxWidth: Int,
        active: Boolean = true,
        streaming: Boolean = false,
        steps: Int = 20,
        change: (PreviewTuckState.(setBox: (Int) -> Unit) -> Unit)? = null,
    ): Trace {
        val tuck = PreviewTuckState()
        var box by mutableIntStateOf(boxWidth)
        var measures = 0
        lateinit var list: LazyListState
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val density = activity.resources.displayMetrics.density
        tuck.risePx = 27 * density
        tuck.gapPx = 8 * density
        tuck.density = density
        tuck.active = active
        tuck.streaming = streaming
        activity.setContent {
            val state = rememberLazyListState().also { list = it }
            LazyColumn(state = state, reverseLayout = true, modifier = Modifier.size(320.dp, 400.dp)) {
                item(key = "tail") {
                    CompositionLocalProvider(LocalPreviewTuck provides tuck, LocalPreviewTuckTail provides true) {
                        Box(Modifier.previewTuckRow().previewTuckSpace()) {
                            Column(
                                Modifier.fillMaxWidth().layout { m, c ->
                                    measures++
                                    val p = m.measure(c)
                                    layout(p.width, p.height) { p.place(0, 0) }
                                },
                            ) {
                                Box(Modifier.fillMaxWidth().height(40.dp))
                                Box(Modifier.previewTuckTail().width(box.dp).height(30.dp))
                            }
                        }
                    }
                }
                items(10, key = { it }) { Box(Modifier.fillMaxWidth().height(80.dp)) }
            }
        }
        fun find(v: View): ViewRootForTest? = v as? ViewRootForTest
            ?: (v as? ViewGroup)?.children?.firstNotNullOfOrNull(::find)
        val root = checkNotNull(find(activity.window.decorView))
        val heights = ArrayList<Int>()
        fun step() {
            Snapshot.sendApplyNotifications()
            ShadowLooper.idleMainLooper(17, TimeUnit.MILLISECONDS)
            root.measureAndLayoutForTest()
            ShadowLooper.idleMainLooper()
            heights += list.layoutInfo.visibleItemsInfo.first { it.key == "tail" }.size
        }
        repeat(steps) { step() }
        if (change != null) {
            tuck.change { box = it }
            repeat(steps) { step() }
        }
        return Trace(heights, measures, tuck, density)
    }

    private fun Trace.dp(v: Int) = Math.round(v * density)

    @Test fun `a row clear of the thumbnail is at its final height in the first frame`() {
        val t = trace(boxWidth = 150)
        assertEquals("no room kept: the row stands beside the thumbnail", t.dp(70), t.heights.first())
        assertEquals("and never changes", setOf(t.dp(70)), t.heights.toSet())
        assertEquals("its content is measured once", 1, t.contentMeasures)
        assertTrue(t.tuck.tucked)
        assertNull("no frame was ever reported by the thumbnail", t.tuck.thumbnailLeft)
    }

    @Test fun `a row that reaches the thumbnail keeps the rise under it, from the first frame`() {
        val t = trace(boxWidth = 300)
        assertEquals(t.dp(70) + t.dp(27), t.heights.first())
        assertEquals(1, t.heights.toSet().size)
        assertEquals(1, t.contentMeasures)
        assertFalse(t.tuck.tucked)
    }

    @Test fun `the edge is 6dp short of the thumbnail`() {
        // 320 + 16 - 12 - 10 - 100 = 214: the thumbnail's inner edge.
        assertTrue("ends 6 short: clear", trace(boxWidth = 208, steps = 2).tuck.tucked)
        assertFalse("ends 5 short: stays above", trace(boxWidth = 209, steps = 2).tuck.tucked)
    }

    @Test fun `with the tuck off the row keeps no room`() {
        val t = trace(boxWidth = 300, active = false)
        assertEquals(setOf(t.dp(70)), t.heights.toSet())
    }

    @Test fun `while a reply streams the look decides, and the row only follows it`() {
        // Not tucked yet: the room is kept whatever the row holds.
        val up = trace(boxWidth = 150, streaming = true)
        assertEquals(setOf(up.dp(97)), up.heights.toSet())
        // The reply ends: judged once, from the row as it stands.
        val ended = trace(boxWidth = 150, streaming = true) { streaming = false }
        assertEquals(ended.dp(97), ended.heights[19])
        assertEquals("one change of height when the reply ends", listOf(ended.dp(97), ended.dp(70)), ended.heights.distinct())
    }

    @Test fun `a row that grows into the thumbnail goes back up in one step and stays`() {
        val t = trace(boxWidth = 150) { setBox -> setBox(300) }
        assertEquals(listOf(t.dp(70), t.dp(97)), t.heights.distinct())
        assertEquals("stable after the change", setOf(t.dp(97)), t.heights.takeLast(15).toSet())
    }
}
