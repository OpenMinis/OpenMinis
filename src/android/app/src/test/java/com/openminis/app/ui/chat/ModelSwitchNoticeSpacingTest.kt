package com.openminis.app.ui.chat

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.unit.dp
import java.io.File
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper

/**
 * [UI-261108-10] The model-switch notice card after several fallbacks: its
 * small rows inherited the theme's 24sp line height, so three 10-11sp rows
 * stood about 100dp tall with wide gaps between them. The card must stay close
 * to the natural height of its text, both for three rows and for the folded
 * `⋯ +N` form. Also writes a PNG of each card under build/ for a visual check.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class, qualifiers = "w411dp-h891dp-420dpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ModelSwitchNoticeSpacingTest {

    private fun notice(reasons: Int) = AssistantBlock(
        id = "n",
        kind = "info",
        toolTitle = "Switched model",
        content = (1..reasons).joinToString("\n") { "⚠️ Claude Model $it: Invalid API key" } +
            "\n🔄 Switched to DeepSeek V4.1 Flash",
    )

    /** Renders the card, saves it as [name].png and returns its height in dp. */
    private fun renderHeightDp(block: AssistantBlock, name: String): Float {
        var heightPx = 0
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        activity.setContent {
            MaterialTheme {
                Box(Modifier.fillMaxWidth().background(Color.White).padding(horizontal = 16.dp)) {
                    Box(Modifier.onSizeChanged { heightPx = it.height }) { FallbackInfoBlock(block) }
                }
            }
        }
        ShadowLooper.idleMainLooper()
        val root: View = activity.findViewById(android.R.id.content)
        val density = activity.resources.displayMetrics.density
        val shotHeight = (heightPx + 8 * density).toInt()
        val bitmap = Bitmap.createBitmap(root.width, shotHeight, Bitmap.Config.ARGB_8888)
        Canvas(bitmap).apply { drawColor(android.graphics.Color.WHITE); root.draw(this) }
        val out = File("build/ui-261108-10").apply { mkdirs() }
        File(out, "$name.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        println("[UI-261108-10] $name: ${heightPx / density} dp")
        return heightPx / density
    }

    @Test fun `three rows stay close to the natural height of their text`() {
        val dp = renderHeightDp(notice(2), "notice_3_rows")
        // Three ~12-14sp line boxes, two 2dp gaps, 7dp padding each side and
        // the 4dp outer margin each side: about 64dp. The bug measured ~100dp.
        assertTrue("card is $dp dp tall", dp < 72f)
    }

    @Test fun `the folded form keeps the same rhythm`() {
        // 12 reasons fold to 4 + "⋯ +4" + 4 = 9 reason rows plus the switch row.
        val dp = renderHeightDp(notice(12), "notice_folded")
        assertTrue("card is $dp dp tall", dp < 9 * 14f + 16f + 2 * 9f + 16f + 8f)
    }
}
