package com.openminis.app.ui.chat

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.unit.dp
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
 * [PAR-261115-01] The capsule cap rendered: three full-width tool capsules
 * stacked as rows, the thumbnail placed beside one of them, and each
 * capsule's laid-out width read back. Only the capsule in the latest tool
 * row that meets the thumbnail ends short of it (iOS FIX-261115-16); moving
 * or closing the thumbnail gives it its width back on the next layout. Also
 * writes a PNG of each case under build/par-261115-01 for a visual check.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class, qualifiers = "w411dp-h891dp-420dpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ToolCapsuleCapRenderTest {

    private class Rig(val activity: ComponentActivity, val tuck: PreviewTuckState) {
        val widths = IntArray(3)
        val bounds = arrayOfNulls<Rect>(3)
        val density get() = activity.resources.displayMetrics.density
    }

    /** Rows 0..2 top to bottom; [latest] is the latest tool row, [endsList] marks row 2 as the list's end. */
    private fun rig(latest: Int, endsList: Boolean = true): Rig {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val rig = Rig(activity, PreviewTuckState())
        activity.setContent {
            CompositionLocalProvider(LocalPreviewTuck provides rig.tuck) {
                Column(Modifier.fillMaxWidth().background(Color.White).padding(16.dp)) {
                    for (row in 0..2) {
                        CompositionLocalProvider(
                            LocalPreviewTuckLatestTool provides (row == latest),
                            LocalPreviewTuckTail provides (endsList && row == 2),
                        ) {
                            Box(
                                Modifier.padding(vertical = 6.dp)
                                    .onGloballyPositioned { rig.bounds[row] = it.boundsInRoot() }
                                    .toolCapsuleCap()
                                    .onSizeChanged { rig.widths[row] = it.width },
                            ) {
                                Box(Modifier.fillMaxWidth().height(28.dp).background(Color(0xFFD0D7E2), CircleShape))
                            }
                        }
                    }
                }
            }
        }
        ShadowLooper.idleMainLooper()
        return rig
    }

    /** The thumbnail on the trailing side, its vertical span [top]..[bottom] in root px. */
    private fun Rig.thumbnail(top: Float, bottom: Float) {
        tuck.thumbnailLeft = activity.findViewById<View>(android.R.id.content).width - 120 * density
        tuck.thumbnailTop = top
        tuck.thumbnailBottom = bottom
        ShadowLooper.idleMainLooper()
    }

    private fun Rig.shot(name: String) {
        val root: View = activity.findViewById(android.R.id.content)
        val bitmap = Bitmap.createBitmap(root.width, (bounds[2]!!.bottom + 24 * density).toInt(), Bitmap.Config.ARGB_8888)
        val edge = root.width - 8 * density
        Canvas(bitmap).apply {
            drawColor(android.graphics.Color.WHITE)
            root.draw(this)
            // The thumbnail's place, outlined.
            val left = tuck.thumbnailLeft
            val top = tuck.thumbnailTop
            val bottom = tuck.thumbnailBottom
            if (left != null && top != null && bottom != null) {
                drawRect(left, top, edge, bottom,
                    android.graphics.Paint().apply { color = 0x66FF6600; style = android.graphics.Paint.Style.FILL })
            }
        }
        val out = File("build/par-261115-01").apply { mkdirs() }
        File(out, "$name.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        println("[PAR-261115-01] $name widths(dp)=${widths.map { it / density }}")
    }

    private fun Rig.full() = widths[0]
    private fun Rig.capped(row: Int) = widths[row] < full() - 30 * density

    @Test fun `only the latest tool row beside the thumbnail ends short of it`() {
        val r = rig(latest = 2)
        val full = r.full()
        r.thumbnail(r.bounds[2]!!.top - 4 * r.density, r.bounds[2]!!.bottom + 30 * r.density)
        r.shot("latest_beside")
        assertTrue("row 2 capped: ${r.widths.toList()}", r.capped(2))
        assertEquals("rows above keep their width", full, r.widths[0])
        assertEquals(full, r.widths[1])
    }

    @Test fun `an older tool row beside the thumbnail keeps its width`() {
        val r = rig(latest = 2)
        // Beside row 1, which is not the latest tool row.
        r.thumbnail(r.bounds[1]!!.top, r.bounds[1]!!.bottom)
        r.shot("older_beside")
        assertTrue("no row capped: ${r.widths.toList()}", r.widths.all { it == r.full() })
    }

    @Test fun `the latest capsule pushed clear of the thumbnail gets its width back`() {
        // Row 1 is the latest tool row with a row under it (row 2 is not a tool).
        val r = rig(latest = 1)
        r.thumbnail(r.bounds[1]!!.top, r.bounds[1]!!.bottom)
        assertTrue("beside it: capped ${r.widths.toList()}", r.capped(1))
        // Text came in under it and pushed it up: the thumbnail now spans row 2 only.
        r.thumbnail(r.bounds[2]!!.top + 2 * r.density, r.bounds[2]!!.bottom + 40 * r.density)
        r.shot("latest_pushed_clear")
        assertEquals("pushed clear: full width", r.full(), r.widths[1])
    }

    @Test fun `the row ending the list gives way before the list comes down beside the thumbnail`() {
        val r = rig(latest = 2)
        val b = r.bounds[2]!!
        // 50px under the capsule: it will meet the thumbnail once the list drops 60px.
        r.tuck.dropPx = 60f
        r.thumbnail(b.bottom + 50f, b.bottom + 200f)
        r.shot("ends_list_pending_drop")
        assertTrue("pending drop: capped ${r.widths.toList()}", r.capped(2))
        // Without the drop (already tucked, or none) it stays wide.
        r.tuck.dropPx = 0f
        ShadowLooper.idleMainLooper()
        assertEquals(r.full(), r.widths[2])
    }

    @Test fun `closing the thumbnail releases the capsule at once`() {
        val r = rig(latest = 2)
        r.thumbnail(r.bounds[2]!!.top, r.bounds[2]!!.bottom)
        assertTrue(r.capped(2))
        r.tuck.reset()
        ShadowLooper.idleMainLooper()
        r.shot("thumbnail_closed")
        assertEquals(r.full(), r.widths[2])
    }
}
