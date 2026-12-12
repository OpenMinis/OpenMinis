package com.openminis.app.ui.settings

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Paint
import android.view.View
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.material3.Text
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.openminis.app.agent.SoulIcon
import com.openminis.app.agent.SoulIconCropMath
import com.openminis.app.ui.chat.UserAvatarGlyph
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
 * [FIX-261123-AVATAR-ANDROID] Renders the crop screen and the two chat
 * pictures to PNGs under build/fix-261123-avatar-android for a visual check
 * (no device or emulator was available), and asserts the parts that can be
 * read from pixels: the frame is never empty after dragging past an edge,
 * and both pictures leave their corners clear (circles).
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class SoulIconCropRenderTest {

    /** A string from the app's res/values[-loc]/strings.xml (Robolectric here cannot load resources). */
    private fun str(loc: String, name: String): String {
        val dir = if (loc.isEmpty()) "values" else "values-$loc"
        val xml = File("src/main/res/$dir/strings.xml").readText()
        val raw = Regex("<string name=\"$name\">([^<]*)</string>").find(xml)!!.groupValues[1]
        return raw.replace("\\'", "'").replace("\\\"", "\"").replace("&amp;", "&")
    }

    private fun labels(loc: String) = SoulIconCropLabels(
        title = str(loc, "soul_icon_crop_title"),
        hint = str(loc, "soul_icon_crop_hint"),
        cancel = str(loc, "cancel"),
        choose = str(loc, "soul_icon_crop_choose"),
        reset = str(loc, "soul_icon_crop_reset"),
    )

    /** A 1600x1000 test picture: quadrants in four colours, a white cross in the middle. */
    private fun testPicture(): Bitmap {
        val b = Bitmap.createBitmap(1600, 1000, Bitmap.Config.ARGB_8888)
        val c = Canvas(b)
        val p = Paint()
        val colors = intArrayOf(0xFFE53935.toInt(), 0xFF43A047.toInt(), 0xFF1E88E5.toInt(), 0xFFFDD835.toInt())
        for (i in 0..3) {
            p.color = colors[i]
            val x = (i % 2) * 800f
            val y = (i / 2) * 500f
            c.drawRect(x, y, x + 800f, y + 500f, p)
        }
        p.color = android.graphics.Color.WHITE
        c.drawRect(780f, 0f, 820f, 1000f, p)
        c.drawRect(0f, 480f, 1600f, 520f, p)
        return b
    }

    private fun shot(activity: ComponentActivity, name: String): Bitmap {
        ShadowLooper.idleMainLooper()
        val root: View = activity.findViewById(android.R.id.content)
        val bitmap = Bitmap.createBitmap(root.width, root.height, Bitmap.Config.ARGB_8888)
        Canvas(bitmap).apply {
            drawColor(android.graphics.Color.MAGENTA)
            root.draw(this)
        }
        val out = File("build/fix-261123-avatar-android").apply { mkdirs() }
        File(out, "$name.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
        return bitmap
    }

    private fun crop(name: String, zoom: Float = 1f, edge: Boolean = false, loc: String = ""): Bitmap {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val picture = testPicture()
        val dm = activity.resources.displayMetrics
        // Frame edge as the screen computes it (width minus 24dp margins; the
        // width is the short side in portrait).
        val side = dm.widthPixels - 48 * dm.density
        val offset = if (edge) {
            val (x, y) = SoulIconCropMath.clampOffset(1e6f, 1e6f, 1600f, 1000f, side, zoom)
            Offset(x, y)
        } else Offset.Zero
        activity.setContent {
            SoulIconCropContent(picture, onCancel = {}, onConfirm = {}, initialZoom = zoom, initialOffset = offset, labels = labels(loc))
        }
        return shot(activity, name)
    }

    @Test fun `crop en`() { crop("crop_en") }

    @Test fun `crop zh`() { crop("crop_zh", loc = "zh") }

    @Test fun `crop ru`() { crop("crop_ru", loc = "ru") }

    @Test fun `crop de`() { crop("crop_de", loc = "de") }

    @Test fun `crop fr`() { crop("crop_fr", loc = "fr") }

    @Test @Config(qualifiers = "w320dp-h568dp-xhdpi") fun `crop ru small screen`() { crop("crop_ru_small", loc = "ru") }

    @Test @Config(qualifiers = "w320dp-h568dp-xhdpi") fun `crop de small screen`() { crop("crop_de_small", loc = "de") }

    @Test @Config(qualifiers = "w320dp-h568dp-xhdpi") fun `crop en small screen`() { crop("crop_en_small") }

    /**
     * Zoomed 3x and dragged far past the top-left corner: the frame shows
     * only the red quadrant (undimmed red forms a square = the frame) and
     * nothing black inside it.
     */
    @Test
    fun `dragged past the corner the frame shows no blank`() {
        val shot = crop("crop_zoom3_dragged_to_corner", zoom = 3f, edge = true)
        fun bright(px: Int) = android.graphics.Color.red(px) > 180 && android.graphics.Color.green(px) < 110
        var minX = Int.MAX_VALUE; var minY = Int.MAX_VALUE; var maxX = -1; var maxY = -1
        for (y in 0 until shot.height) for (x in 0 until shot.width) {
            if (bright(shot.getPixel(x, y))) {
                minX = minOf(minX, x); maxX = maxOf(maxX, x); minY = minOf(minY, y); maxY = maxOf(maxY, y)
            }
        }
        val w = maxX - minX
        val h = maxY - minY
        assertTrue("frame found ($w x $h)", w > 100)
        assertTrue("the undimmed picture is the whole square frame ($w x $h)", kotlin.math.abs(w - h) <= 4)
        var dark = 0
        for (gy in 1..9) for (gx in 1..9) {
            val px = shot.getPixel(minX + gx * w / 10, minY + gy * h / 10)
            if (!bright(px) && android.graphics.Color.red(px) < 60) dark++
        }
        assertEquals("no blank inside the frame", 0, dark)
    }

    private fun pair(name: String, dark: Boolean, loc: String = ""): Bitmap {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val icon = (SoulIcon.encode(testPicture()) as SoulIcon.EncodeResult.Success).dataUri
        activity.setContent {
            val bg = if (dark) Color(0xFF111111) else Color.White
            val fg = if (dark) Color.White else Color.Black
            Column(Modifier.fillMaxWidth().background(bg).padding(24.dp)) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    SoulIconGlyph(icon = icon, sizeDp = 64.dp, emojiSp = 40.sp)
                    Spacer(Modifier.width(24.dp))
                    UserAvatarGlyph(icon = icon, size = 64.dp)
                }
                Spacer(Modifier.width(12.dp))
                Row(Modifier.padding(top = 16.dp), verticalAlignment = Alignment.CenterVertically) {
                    SoulIconGlyph(icon = icon, sizeDp = 18.dp, emojiSp = 15.sp)
                    Text("  Minis", color = fg, fontSize = 16.sp)
                    Spacer(Modifier.width(32.dp))
                    UserAvatarGlyph(icon = icon, size = 22.dp)
                }
                Text(
                    str(loc, "soul_icon_image_hint"),
                    color = fg.copy(alpha = 0.7f),
                    fontSize = 12.sp,
                    modifier = Modifier.padding(top = 16.dp).width(220.dp),
                )
            }
        }
        return shot(activity, name)
    }

    /** Both 64dp pictures clear their corners to the background: circles. */
    @Test
    fun `assistant and user pictures are both circles, light and dark`() {
        for (dark in listOf(false, true)) {
            val shot = pair(if (dark) "avatars_dark" else "avatars_light", dark)
            val d = Robolectric.buildActivity(ComponentActivity::class.java).setup().get().resources.displayMetrics.density
            val pad = (24 * d).toInt()
            val size = (64 * d).toInt()
            val bg = if (dark) 0xFF111111.toInt() else android.graphics.Color.WHITE
            for (left in listOf(pad, pad + size + (24 * d).toInt())) {
                // Corner pixel (inset 2 px) is background; the centre is picture.
                assertEquals("corner of the picture at $left", bg, shot.getPixel(left + 2, pad + 2))
                assertTrue("centre is picture", shot.getPixel(left + size / 2 - size / 5, pad + size / 2 - size / 5) != bg)
            }
        }
    }

    @Test fun `avatars ru hint`() { pair("avatars_hint_ru", false, "ru") }

    @Test fun `avatars de hint`() { pair("avatars_hint_de", true, "de") }

    @Test fun `avatars zh hint`() { pair("avatars_hint_zh", false, "zh") }
}
