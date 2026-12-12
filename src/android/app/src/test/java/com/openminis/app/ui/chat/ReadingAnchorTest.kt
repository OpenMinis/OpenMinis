package com.openminis.app.ui.chat

import android.view.View
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.BroadcastFrameClock
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshots.Snapshot
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.layout
import androidx.compose.ui.platform.ViewRootForTest
import androidx.compose.ui.unit.dp
import androidx.core.view.children
import com.openminis.app.ProductionSources
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper

/**
 * [FIX-261022-07 / OpenMinis#443, #472] A scrolled-away reader's text stays
 * put when the bottom-most visible row grows or the list's viewport resizes.
 */
class ReadingAnchorTest {

    /**
     * The reverseLayout list in one dimension, screen y growing downward from
     * the list's top edge: the anchor row's BOTTOM sits [offset] px below the
     * viewport's bottom edge ([viewport] px down), and a line [k] px above that
     * bottom is drawn at `viewport + offset - k`.
     */
    private class ReverseList(var viewport: Int, var offset: Int) {
        fun y(k: Int) = viewport + offset - k
    }

    @Test fun `the keyboard opening and closing leaves the text where it was`() {
        val list = ReverseList(viewport = 1700, offset = 120)
        val k = 900 // a line the user is reading, 900 px above the anchor's bottom
        val y0 = list.y(k)
        for (newHeight in listOf(1000, 1062, 1700, 1650)) { // IME up, composer +1 line, IME down, ...
            val old = list.viewport
            assertTrue(ReadingAnchorMath.shouldKeepOnResize(old, newHeight, readerAway = true))
            list.offset = ReadingAnchorMath.offsetAfterViewportResize(list.offset, old, newHeight)
            list.viewport = newHeight
            assertEquals("viewport $old -> $newHeight", y0, list.y(k))
        }
        // Without it the bottom-anchored list carries the text up with the keyboard: the report.
        val plain = ReverseList(1700, 120)
        plain.viewport = 1000
        assertEquals(y0 - 700, plain.y(k))
    }

    @Test fun `a follower and an unmeasured list are left alone on resize`() {
        assertFalse("following the bottom: the newest line rides above the keyboard", ReadingAnchorMath.shouldKeepOnResize(1700, 1000, readerAway = false))
        assertFalse(ReadingAnchorMath.shouldKeepOnResize(-1, 1000, readerAway = true))
        assertFalse(ReadingAnchorMath.shouldKeepOnResize(1700, 1700, readerAway = true))
    }

    @Test fun `a growing anchor row keeps its top when the held height and the scroll land together`() {
        // Streamed text appended to the anchor row, one flush per frame.
        val heights = listOf(400, 452, 452, 504, 610, 610, 662)
        var bottom = 1800 // the anchor's bottom edge on screen
        var reported = heights.first()
        val top0 = bottom - reported
        var natural: Int
        for (h in heights.drop(1)) {
            natural = h
            // Measure: the new height is held back for this frame.
            if (ReadingAnchorMath.shouldHoldGrowth(reported, natural, isAnchor = true, readerAway = true)) {
                assertEquals("held frame", top0, bottom - reported)
                // Next frame callback: scroll by the change and show the new height.
                bottom += ToggleAnchorMath.keepTopScroll(reported, natural).toInt()
                reported = natural
            }
            assertEquals("after $h", top0, bottom - reported)
        }
    }

    @Test fun `only the anchor row of a reader who is away is held`() {
        assertFalse("following: the stream grows as before", ReadingAnchorMath.shouldHoldGrowth(400, 452, isAnchor = true, readerAway = false))
        assertFalse("a row above the anchor does not move the text below it", ReadingAnchorMath.shouldHoldGrowth(400, 452, isAnchor = false, readerAway = true))
        assertFalse("first measure", ReadingAnchorMath.shouldHoldGrowth(-1, 452, isAnchor = true, readerAway = true))
        assertFalse(ReadingAnchorMath.shouldHoldGrowth(452, 452, isAnchor = true, readerAway = true))
        assertTrue("a shrink (a block folding) keeps the top too", ReadingAnchorMath.shouldHoldGrowth(452, 200, isAnchor = true, readerAway = true))
    }

    private val screen = ProductionSources.read("ui/chat/ChatScreen.kt")

    @Test fun `ChatScreen wires the viewport keeper, the row hold and the dictation guard`() {
        assertTrue(screen.contains("readingAnchor.readerAway = { userScrolledAway }"))
        // A drag that dismisses the keyboard keeps the text under the finger too.
        assertTrue(screen.contains("readingAnchor.keepOnResize = { userScrolledAway || isUserDragging }"))
        assertTrue(screen.contains(".then(readingAnchor.viewportModifier)"))
        // The hold is the row's outermost layout modifier: it must see the height
        // the list places. Only a modifier that just reads the position may sit
        // outside it, and previewTuckRow is that (see the check below).
        val row = screen.substringAfter("val rowHold = remember(item.key) { readingAnchor.RowHold(item.key) }")
        assertTrue(row.substringBefore(".then(").contains("modifier = Modifier"))
        val outside = row.substringAfter("modifier = Modifier").substringBefore(".then(rowHold.modifier)")
        assertEquals(listOf(".previewTuckRow()"), outside.lines().map { it.trim() }.filter { it.isNotEmpty() })
        val tuck = ProductionSources.read("ui/chat/PreviewTuck.kt")
            .substringAfter("internal fun Modifier.previewTuckRow(): Modifier {").substringBefore("\n}")
        assertTrue(tuck.contains("return onGloballyPositioned {"))
        assertFalse("it must not take part in layout", Regex("""\.(layout|padding|offset|height|size|graphicsLayer)\b""").containsMatchIn(tuck))
        // Scroll-to-dismiss still hides the keyboard, except over a dictation.
        val dismiss = screen.substringAfter("LaunchedEffect(isUserDragging) {").substringBefore("focusManager.clearFocus()")
        assertTrue(dismiss.contains("if (ImeDictation.recordingActive(context))"))
        assertTrue(dismiss.indexOf("ImeDictation.recordingActive") < dismiss.indexOf("keyboardController?.hide()"))
    }
}

/**
 * [INV-261102-10] The same promise on a real LazyColumn: a position reader
 * outside the hold leaves everything the list places unchanged, while the
 * anchor row grows under a scrolled-away reader.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class ReadingAnchorRowOrderTest {
    private data class Frame(val rowHeight: Int, val offset: Int)

    private fun trace(tuckOutside: Boolean): Pair<List<Frame>, Float?> {
        val tuck = PreviewTuckState()
        var height by mutableIntStateOf(100)
        // The hold's frame callback, stepped by hand: Robolectric's Choreographer does not drive it.
        val holdClock = BroadcastFrameClock()
        val holdScope = CoroutineScope(holdClock + Dispatchers.Unconfined)
        lateinit var list: LazyListState
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        activity.setContent {
            val state = rememberLazyListState(0, 30).also { list = it }
            val anchor = remember { ReadingAnchor(state, ChatToggleAnchor(state)) }
            anchor.readerAway = { true }
            anchor.scope = holdScope
            LazyColumn(state = state, reverseLayout = true, modifier = Modifier.size(300.dp)) {
                item(key = "tail") {
                    val hold = remember { anchor.RowHold("tail") }
                    CompositionLocalProvider(LocalPreviewTuck provides tuck, LocalPreviewTuckTail provides true) {
                        val outside = if (tuckOutside) Modifier.previewTuckRow() else Modifier
                        Box(outside.then(hold.modifier)) {
                            // Read in layout, as streaming text is measured: no recomposition to wait for.
                            Box(Modifier.layout { _, c -> layout(c.maxWidth, height) {} })
                        }
                    }
                }
                items(20, key = { it }) { Box(Modifier.fillMaxWidth().height(80.dp)) }
            }
        }
        // Robolectric draws nothing, and a Compose root lays out on draw: each step asks for it.
        fun find(v: View): ViewRootForTest? = v as? ViewRootForTest
            ?: (v as? ViewGroup)?.children?.firstNotNullOfOrNull(::find)
        fun composeRoot() = checkNotNull(find(activity.window.decorView))
        val frames = ArrayList<Frame>()
        fun look() = list.layoutInfo.visibleItemsInfo.first().let { Frame(it.size, list.firstVisibleItemScrollOffset) }
        fun step() {
            holdClock.sendFrame(frames.size * 16_000_000L)
            Snapshot.sendApplyNotifications()
            ShadowLooper.idleMainLooper(17, TimeUnit.MILLISECONDS)
            composeRoot().measureAndLayoutForTest()
            ShadowLooper.idleMainLooper()
            frames += look()
        }
        repeat(5) { step() }
        height = 120
        Snapshot.sendApplyNotifications()
        repeat(8) { step() }
        return frames to tuck.rowBottom
    }

    @Test fun `a growing anchor row is placed the same with the position reader outside the hold`() {
        val (without, _) = trace(tuckOutside = false)
        val (with, bottom) = trace(tuckOutside = true)
        assertEquals("the height is held back for a frame", Frame(100, 30), without[5])
        assertEquals("then height and scroll land together", Frame(120, 50), without.last())
        assertEquals(without, with)
        assertTrue("the reader did see the row", bottom != null)
    }
}

/**
 * [FIX-261102-15] The list runs behind the composer on a bottom contentPadding.
 * A row in that padding is in `visibleItemsInfo` but is not the row the list
 * scrolls from, so its growth moves nothing and needs no compensating.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class ReadingAnchorPaddingTest {
    private val reader = 1

    /** Where the row being read sits in each frame, while the tail row grows to [growTo]. */
    private fun readerRowOffsets(startIndex: Int, startOffset: Int, growTo: Int, reserve: Int = 100): List<Int> {
        var height by mutableIntStateOf(100)
        lateinit var list: LazyListState
        val holdClock = BroadcastFrameClock()
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        activity.setContent {
            val state = rememberLazyListState(startIndex, startOffset).also { list = it }
            val anchor = remember { ReadingAnchor(state, ChatToggleAnchor(state)) }
            anchor.readerAway = { true }
            anchor.scope = CoroutineScope(holdClock + Dispatchers.Unconfined)
            LazyColumn(
                state = state,
                reverseLayout = true,
                contentPadding = PaddingValues(bottom = reserve.dp),
                modifier = Modifier.size(300.dp),
            ) {
                item(key = 0) {
                    val hold = remember { anchor.RowHold(0) }
                    Box(hold.modifier) { Box(Modifier.layout { _, c -> layout(c.maxWidth, height) {} }) }
                }
                items(20, key = { it + 1 }) { Box(Modifier.fillMaxWidth().height(80.dp)) }
            }
        }
        fun find(v: View): ViewRootForTest? = v as? ViewRootForTest
            ?: (v as? ViewGroup)?.children?.firstNotNullOfOrNull(::find)
        val root = checkNotNull(find(activity.window.decorView))
        val offsets = ArrayList<Int>()
        fun step() {
            holdClock.sendFrame(offsets.size * 16_000_000L)
            Snapshot.sendApplyNotifications()
            ShadowLooper.idleMainLooper(17, TimeUnit.MILLISECONDS)
            root.measureAndLayoutForTest()
            ShadowLooper.idleMainLooper()
            offsets += list.layoutInfo.visibleItemsInfo.first { it.key == reader }.offset
        }
        repeat(5) { step() }
        height = growTo
        repeat(8) { step() }
        return offsets
    }

    @Test fun `a row growing behind the composer does not move the text being read`() {
        val offsets = readerRowOffsets(startIndex = 1, startOffset = 0, growTo = 140)
        assertEquals("the row above it stays where it is: $offsets", 1, offsets.toSet().size)
    }

    @Test fun `a grow past what is left of the row stays on that row`() {
        val offsets = readerRowOffsets(startIndex = 0, startOffset = 90, growTo = 140, reserve = 0)
        assertEquals("the row above keeps its place: $offsets", 1, offsets.toSet().size)
    }

    @Test fun `a grow past what is left of the row is told apart from one that fits`() {
        assertFalse(ReadingAnchorMath.passesRowEnd(offset = 30, delta = 20, rowHeight = 100))
        assertTrue(ReadingAnchorMath.passesRowEnd(offset = 90, delta = 10, rowHeight = 100))
        assertTrue(ReadingAnchorMath.passesRowEnd(offset = 90, delta = 40, rowHeight = 100))
        assertFalse("a shrink has no end to pass", ReadingAnchorMath.passesRowEnd(offset = 90, delta = -40, rowHeight = 100))
    }

    @Test fun `the same grow with nothing in the padding is held as before`() {
        val offsets = readerRowOffsets(startIndex = 0, startOffset = 30, growTo = 120, reserve = 0)
        assertEquals("the row above keeps its place: $offsets", 1, offsets.toSet().size)
    }
}
