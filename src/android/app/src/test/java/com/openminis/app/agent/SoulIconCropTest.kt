package com.openminis.app.agent

import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.util.Base64
import java.io.ByteArrayOutputStream
import java.io.File
import kotlin.random.Random
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode

/**
 * [FIX-261123-AVATAR-ANDROID] The crop screen's geometry and the encoding of
 * the chosen square. Same checks as iOS `SoulIconCropMathTests`.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class SoulIconCropTest {
    private val m = SoulIconCropMath

    // ── Geometry ─────────────────────────────────────────────────────────

    @Test
    fun `at zoom 1 the short edge fills the frame and the crop is centred`() {
        assertEquals(300f / 3000f, m.baseScale(4000f, 3000f, 300f), 1e-6f)
        assertEquals(SoulIconCropMath.CropRect(500, 0, 3000), m.cropRect(4000, 3000, 300f, 1f, 0f, 0f))
        assertEquals(SoulIconCropMath.CropRect(0, 500, 3000), m.cropRect(3000, 4000, 300f, 1f, 0f, 0f))
        assertEquals(SoulIconCropMath.CropRect(0, 0, 512), m.cropRect(512, 512, 300f, 1f, 0f, 0f))
    }

    @Test
    fun `zoom shrinks the crop around the centre`() {
        assertEquals(SoulIconCropMath.CropRect(1250, 750, 1500), m.cropRect(4000, 3000, 300f, 2f, 0f, 0f))
        assertEquals(SoulIconCropMath.CropRect(1625, 1125, 750), m.cropRect(4000, 3000, 300f, 4f, 0f, 0f))
    }

    @Test
    fun `zoom is held between 1 and 8 and survives NaN`() {
        assertEquals(1f, m.clampZoom(0.2f))
        assertEquals(8f, m.clampZoom(50f))
        assertEquals(1f, m.clampZoom(Float.NaN))
        assertEquals(1f, m.clampZoom(Float.POSITIVE_INFINITY))
        assertEquals(m.cropRect(4000, 3000, 300f, 8f, 0f, 0f), m.cropRect(4000, 3000, 300f, 100f, 0f, 0f))
        assertEquals(m.cropRect(4000, 3000, 300f, 1f, 0f, 0f), m.cropRect(4000, 3000, 300f, 0f, 0f, 0f))
    }

    @Test
    fun `dragging past an edge stops at the edge`() {
        // 4000x3000 at zoom 1 in a 300 frame is drawn 400x300: 50 px of slack each side.
        assertEquals(50f to 0f, m.clampOffset(9999f, 9999f, 4000f, 3000f, 300f, 1f))
        assertEquals(-50f to 0f, m.clampOffset(-9999f, -9999f, 4000f, 3000f, 300f, 1f))
        assertEquals(SoulIconCropMath.CropRect(0, 0, 3000), m.cropRect(4000, 3000, 300f, 1f, 9999f, 0f))
        assertEquals(SoulIconCropMath.CropRect(1000, 0, 3000), m.cropRect(4000, 3000, 300f, 1f, -9999f, 0f))
        // Zoomed in, every direction stops inside the picture.
        assertEquals(SoulIconCropMath.CropRect(0, 0, 1500), m.cropRect(4000, 3000, 300f, 2f, 1e6f, 1e6f))
        assertEquals(SoulIconCropMath.CropRect(2500, 1500, 1500), m.cropRect(4000, 3000, 300f, 2f, -1e6f, -1e6f))
        assertEquals(0f to 0f, m.clampOffset(Float.NaN, Float.NaN, 4000f, 3000f, 300f, 1f))
    }

    @Test
    fun `extreme aspect ratios, odd sizes and empty input`() {
        assertEquals(SoulIconCropMath.CropRect(3900, 0, 200), m.cropRect(8000, 200, 300f, 1f, 0f, 0f)) // 40:1
        val strip = m.cropRect(1, 5000, 300f, 8f, 0f, 1e6f)!!
        assertEquals(1, strip.side)
        assertEquals(0, strip.x)
        assertTrue(strip.y + strip.side <= 5000)
        val odd = m.cropRect(1001, 777, 301f, 1.37f, 13.3f, -7.7f)!!
        assertTrue(odd.x >= 0 && odd.y >= 0 && odd.x + odd.side <= 1001 && odd.y + odd.side <= 777)
        assertNull(m.cropRect(0, 100, 300f, 1f, 0f, 0f))
        assertNull(m.cropRect(100, 100, 0f, 1f, 0f, 0f))
        assertEquals(0f to 0f, m.clampOffset(10f, 10f, 0f, 0f, 300f, 1f))
    }

    @Test
    fun `random frames always give a whole-pixel square inside the picture`() {
        val r = Random(42)
        repeat(5000) {
            val w = r.nextInt(1, 9000)
            val h = r.nextInt(1, 9000)
            val frame = r.nextFloat() * 1200f + 1f
            val zoom = r.nextFloat() * 10f
            val ox = (r.nextFloat() - 0.5f) * 4000f
            val oy = (r.nextFloat() - 0.5f) * 4000f
            val c = m.cropRect(w, h, frame, zoom, ox, oy)!!
            assertTrue("$w x $h -> $c", c.side >= 1 && c.side <= minOf(w, h))
            assertTrue("$w x $h -> $c", c.x >= 0 && c.y >= 0 && c.x + c.side <= w && c.y + c.side <= h)
        }
    }

    @Test
    fun `output is the crop's size capped at 96 and never upscaled`() {
        assertEquals(96, m.outputSide(3000, SoulIcon.STORED_PIXELS))
        assertEquals(40, m.outputSide(40, SoulIcon.STORED_PIXELS))
        assertEquals(1, m.outputSide(0, SoulIcon.STORED_PIXELS))
    }

    @Test
    fun `decode is downsampled to about 2048 on the long edge`() {
        assertEquals(2, m.sampleSize(8000, 6000, 2048)) // 4000 wide, then scaled to 2048
        assertEquals(4, m.sampleSize(8064, 6048, 2016))
        assertEquals(1, m.sampleSize(2000, 1000, 2048))
        assertEquals(2048 to 1536, m.fitWithin(8000, 6000, 2048))
        assertEquals(800 to 600, m.fitWithin(800, 600, 2048))
        assertEquals(1 to 2048, m.fitWithin(3, 9000, 2048))
    }

    // ── Encoding ─────────────────────────────────────────────────────────

    private fun halves(w: Int, h: Int): Bitmap {
        val b = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        b.eraseColor(Color.BLUE)
        for (x in 0 until w / 2) for (y in 0 until h) b.setPixel(x, y, Color.RED)
        return b
    }

    private fun decoded(uri: String): Bitmap {
        assertTrue(uri.startsWith(SoulIcon.DATA_URI_PREFIX))
        val bytes = Base64.decode(uri.removePrefix(SoulIcon.DATA_URI_PREFIX), Base64.DEFAULT)
        return BitmapFactory.decodeByteArray(bytes, 0, bytes.size)
    }

    @Test
    fun `the chosen square is what is stored, in the same 96 px PNG form`() {
        val image = halves(400, 300)
        // Dragged right as far as it goes: the left (red) square.
        val rect = m.cropRect(400, 300, 300f, 1f, 1e6f, 0f)!!
        assertEquals(SoulIconCropMath.CropRect(0, 0, 300), rect)
        val out = (SoulIconCropIO.encodeCropped(image, rect) as SoulIcon.EncodeResult.Success).dataUri
        val bmp = decoded(out)
        assertEquals(96, bmp.width)
        assertEquals(96, bmp.height)
        assertEquals(Color.RED, bmp.getPixel(10, 48))
        assertTrue(out.length <= SoulIcon.MAX_DATA_URI_CHARS)
    }

    @Test
    fun `a small crop is stored at its own size`() {
        val out = SoulIconCropIO.encodeCropped(halves(60, 50), m.cropRect(60, 50, 300f, 1f, 0f, 0f)!!)
        val bmp = decoded((out as SoulIcon.EncodeResult.Success).dataUri)
        assertEquals(50, bmp.width)
        assertEquals(50, bmp.height)
    }

    @Test
    fun `a crop outside the picture is refused`() {
        val image = halves(100, 100)
        assertTrue(SoulIconCropIO.encodeCropped(image, SoulIconCropMath.CropRect(60, 0, 50)) is SoulIcon.EncodeResult.Failure)
        assertTrue(SoulIconCropIO.encodeCropped(image, SoulIconCropMath.CropRect(-1, 0, 50)) is SoulIcon.EncodeResult.Failure)
        assertTrue(SoulIconCropIO.encodeCropped(image, SoulIconCropMath.CropRect(0, 0, 0)) is SoulIcon.EncodeResult.Failure)
    }

    @Test
    fun `the centre crop matches what the old automatic path stored`() {
        // A crop left untouched (zoom 1, centred) is byte-identical to the
        // pre-crop-screen result, so nothing downstream changes.
        val image = halves(400, 300)
        val viaCrop = SoulIconCropIO.encodeCropped(image, m.cropRect(400, 300, 280f, 1f, 0f, 0f)!!)
        assertEquals(SoulIcon.encode(image), viaCrop)
    }

    @Test
    fun `an existing stored picture decodes unchanged`() {
        val stored = (SoulIcon.encode(halves(96, 96)) as SoulIcon.EncodeResult.Success).dataUri
        val again = SoulIcon.decode(stored)
        assertNotNull(again)
        val png = ByteArrayOutputStream().also { again!!.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
        assertEquals(stored, SoulIcon.dataUri(png))
    }

    /**
     * The API 26-27 path (BitmapFactory + inSampleSize + EXIF). The API 28+
     * ImageDecoder path cannot read a content URI under Robolectric; it is
     * covered on the device.
     */
    @Test
    @Config(sdk = [27])
    fun `loadForCropping downsamples a big picture while decoding`() {
        val ctx = RuntimeEnvironment.getApplication()
        val big = Bitmap.createBitmap(6000, 4000, Bitmap.Config.ARGB_8888).apply { eraseColor(Color.GREEN) }
        val file = File(ctx.cacheDir, "big.png")
        file.outputStream().use { big.compress(Bitmap.CompressFormat.PNG, 100, it) }
        val loaded = SoulIconCropIO.loadForCropping(ctx, android.net.Uri.fromFile(file))
        assertNotNull(loaded)
        assertEquals(2048, maxOf(loaded!!.width, loaded.height))
        assertEquals(1365, minOf(loaded.width, loaded.height), 1)
        assertNull(SoulIconCropIO.loadForCropping(ctx, android.net.Uri.fromFile(File(ctx.cacheDir, "missing.png"))))
    }

    private fun assertEquals(expected: Int, actual: Int, delta: Int) =
        assertTrue("expected $expected±$delta, got $actual", kotlin.math.abs(expected - actual) <= delta)
}
