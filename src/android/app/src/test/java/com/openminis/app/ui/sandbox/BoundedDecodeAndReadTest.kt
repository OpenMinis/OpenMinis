package com.openminis.app.ui.sandbox

import com.openminis.app.imagerepro.ImageRealFixtures
import com.openminis.app.imagerepro.ImageRealJvmCodec
import com.openminis.app.provider.ImageBudget
import com.openminis.app.provider.ImageCodec
import com.openminis.app.tools.ReadImageTool
import com.openminis.app.ui.DisplayBitmapLimits
import com.openminis.app.ui.VideoThumbnails
import com.openminis.app.ui.chat.AttachmentLimits
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.RandomAccessFile

/**
 * [FIX-261121-02] (OpenMinis/OpenMinis#593, second batch) Full-size decodes
 * and whole-file reads replaced by bounded ones: the text preview's bounded
 * read, read_image's size limit / sampled decode / OutOfMemoryError, the
 * preview's pixel budget, the video thumbnail size, MediaStore.loadMedia.
 */
class BoundedDecodeAndReadTest {
    @get:Rule val tmp = TemporaryFolder()

    private fun source(path: String): String {
        var dir: File? = File("").absoluteFile
        while (dir != null) {
            val f = File(dir, "src/main/java/com/openminis/app/$path")
            if (f.exists()) return f.readText()
            val g = File(dir, "app/src/main/java/com/openminis/app/$path")
            if (g.exists()) return g.readText()
            dir = dir.parentFile
        }
        error("source not found: $path")
    }

    // ── bounded text read ───────────────────────────────────────────────────

    @Test fun `a short file is read whole and not marked truncated`() {
        val f = tmp.newFile("a.txt").apply { writeText("hello\n世界") }
        val r = BoundedTextRead.read(f, 512_000)
        assertEquals("hello\n世界", r.text)
        assertFalse(r.truncated)
    }

    @Test fun `a file of exactly the limit is not truncated, one byte more is`() {
        val exact = tmp.newFile("exact.txt").apply { writeBytes(ByteArray(1000) { 'a'.code.toByte() }) }
        assertFalse(BoundedTextRead.read(exact, 1000).truncated)
        assertEquals(1000, BoundedTextRead.read(exact, 1000).text.length)
        val over = tmp.newFile("over.txt").apply { writeBytes(ByteArray(1001) { 'a'.code.toByte() }) }
        val r = BoundedTextRead.read(over, 1000)
        assertTrue(r.truncated)
        assertEquals(1000, r.text.length)
    }

    @Test fun `an empty file gives empty text`() {
        val r = BoundedTextRead.read(tmp.newFile("empty.txt"), 1000)
        assertEquals("", r.text)
        assertFalse(r.truncated)
    }

    /** Every cut position inside 2-, 3- and 4-byte characters: never a broken character, never a lost whole one. */
    @Test fun `a cut never lands inside a multi-byte character`() {
        val text = "aé中😀".repeat(40)
        val bytes = text.toByteArray(Charsets.UTF_8)
        val f = tmp.newFile("utf8.txt").apply { writeBytes(bytes) }
        for (limit in 1 until bytes.size) {
            val r = BoundedTextRead.read(f, limit)
            assertTrue("limit=$limit", r.truncated)
            assertFalse("limit=$limit has U+FFFD", r.text.contains('�'))
            assertTrue("limit=$limit is a prefix", text.startsWith(r.text))
            val used = r.text.toByteArray(Charsets.UTF_8).size
            assertTrue("limit=$limit used=$used", used <= limit && limit - used <= 3)
        }
    }

    @Test fun `bytes that are not UTF-8 are left to the decoder`() {
        val bytes = ByteArray(10) { 0x80.toByte() }
        assertEquals(10, BoundedTextRead.completeUtf8Length(bytes, 10))
        assertEquals(3, BoundedTextRead.completeUtf8Length(byteArrayOf('a'.code.toByte(), 'b'.code.toByte(), 'c'.code.toByte()), 3))
        assertEquals(1, BoundedTextRead.completeUtf8Length(byteArrayOf('a'.code.toByte(), 0xE4.toByte(), 0xB8.toByte()), 3))
    }

    /** A 600 MB sparse file: only the limit is read (a whole read would not fit the test heap twice over). */
    @Test fun `a very large file costs only the limit`() {
        val f = tmp.newFile("big.log")
        RandomAccessFile(f, "rw").use { it.setLength(600L * 1024 * 1024) }
        val r = BoundedTextRead.read(f, 512_000)
        assertTrue(r.truncated)
        assertEquals(512_000, r.text.length)
    }

    @Test fun `the previews read through the bounded read and never the whole file`() {
        val src = source("ui/sandbox/FilePreviewScreen.kt")
        assertEquals(4, Regex(Regex.escape("BoundedTextRead.read(item.file, MAX_TEXT_PREVIEW_BYTES)")).findAll(src).count())
        assertFalse(src.contains("item.file.readBytes()"))
        assertFalse(src.contains("BitmapFactory.decodeFile"))
        assertTrue(src.contains("DisplayBitmapLimits.decodeFileWithinPixels(item.file.absolutePath)"))
        assertEquals(3, Regex(Regex.escape("truncatedNotice(item)")).findAll(src).count())
        assertTrue(Regex(Regex.escape("} catch (e: OutOfMemoryError) {")).findAll(src).count() >= 4)
    }

    // ── preview pixel budget ────────────────────────────────────────────────

    @Test fun `the preview keeps ordinary images and long screenshots at full size`() {
        val max = DisplayBitmapLimits.MAX_PREVIEW_PIXELS
        assertEquals(1, DisplayBitmapLimits.sampleSizeForPixels(4000, 3000, max))
        assertEquals(1, DisplayBitmapLimits.sampleSizeForPixels(1080, 9000, max))
        assertEquals(1, DisplayBitmapLimits.sampleSizeForPixels(4000, 4000, max))
    }

    @Test fun `the preview samples down what would not fit`() {
        val max = DisplayBitmapLimits.MAX_PREVIEW_PIXELS
        assertEquals(2, DisplayBitmapLimits.sampleSizeForPixels(1264, 23545, max))
        assertEquals(4, DisplayBitmapLimits.sampleSizeForPixels(12000, 9000, max))
        assertEquals(16, DisplayBitmapLimits.sampleSizeForPixels(40000, 40000, max))
        // No int overflow on the product.
        assertEquals(32, DisplayBitmapLimits.sampleSizeForPixels(65535, 65535, max))
        assertEquals(1, DisplayBitmapLimits.sampleSizeForPixels(0, 100, max))
    }

    // ── video thumbnail ─────────────────────────────────────────────────────

    @Test fun `a 4K frame becomes 480 on its longer edge, either way up`() {
        assertEquals(480 to 270, VideoThumbnails.scaledSize(3840, 2160))
        assertEquals(270 to 480, VideoThumbnails.scaledSize(2160, 3840))
        assertEquals(480 to 360, VideoThumbnails.scaledSize(1440, 1080))
    }

    @Test fun `a small frame is left as it is`() {
        assertNull(VideoThumbnails.scaledSize(480, 270))
        assertNull(VideoThumbnails.scaledSize(320, 240))
        assertNull(VideoThumbnails.scaledSize(0, 0))
        assertEquals(480 to 1, VideoThumbnails.scaledSize(100000, 10))
    }

    @Test fun `both markdown renderers take the frame through VideoThumbnails`() {
        for (f in listOf("ui/markdown/MarkdownText.kt", "ui/chat/StreamingMarkdownText.kt")) {
            val src = source(f)
            assertTrue(f, src.contains("VideoThumbnails.firstFrame(f.absolutePath)"))
            assertFalse(f, src.contains("getFrameAtTime("))
        }
        val helper = source("ui/VideoThumbnails.kt")
        assertTrue(helper.contains("getScaledFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC, MAX_EDGE_PX, MAX_EDGE_PX)"))
        assertTrue(helper.contains("permits.withPermit"))
        assertEquals(480, VideoThumbnails.MAX_EDGE_PX)
    }

    // ── read_image ──────────────────────────────────────────────────────────

    @Test fun `read_image sample size keeps at least the output size`() {
        assertEquals(8, ReadImageTool.sampleSizeFor(2760, 21891, 252, 2000))
        assertEquals(1, ReadImageTool.sampleSizeFor(1920, 1080, 1920, 1080))
        assertEquals(1, ReadImageTool.sampleSizeFor(3000, 2000, 2000, 1333))
        assertEquals(4, ReadImageTool.sampleSizeFor(12000, 9000, 2000, 1500))
        assertEquals(1, ReadImageTool.sampleSizeFor(0, 0, 0, 0))
    }

    @Test fun `read_image refuses a file over the image limit before reading it`() = ImageRealJvmCodec.with { codec ->
        val f = tmp.newFile("huge.jpg")
        RandomAccessFile(f, "rw").use { it.setLength(AttachmentLimits.MAX_IMAGE_BYTES + 1) }
        val r = ReadImageTool.imageResult(f, "/var/minis/workspace/huge.jpg", "t")
        assertFalse(r.success)
        assertEquals(ReadImageTool.tooLargeText("/var/minis/workspace/huge.jpg", f.length()), r.output)
        assertTrue(r.output, r.output.contains("100 MB limit"))
        assertNull(r.imageData)
        assertTrue("nothing decoded: ${codec.log}", codec.log.isEmpty())
    }

    @Test fun `read_image at exactly the limit is not refused for its size`() = ImageRealJvmCodec.with {
        val f = tmp.newFile("edge.bin")
        RandomAccessFile(f, "rw").use { it.setLength(AttachmentLimits.MAX_IMAGE_BYTES) }
        val r = ReadImageTool.imageResult(f, "/x/edge.bin", "t")
        assertFalse(r.success)
        assertTrue(r.output, r.output.contains("is not a decodable image"))
    }

    @Test fun `read_image of an ordinary image is unchanged - same size, metadata and format`() = ImageRealJvmCodec.with { codec ->
        val small = tmp.newFile("small.png").apply { writeBytes(ImageRealFixtures.png(800, 600)) }
        val a = ReadImageTool.imageResult(small, "/w/small.png", "t")
        assertTrue(a.success)
        assertEquals("[/w/small.png | 800x600 | ${small.length()} bytes]", a.output)
        assertEquals(ImageRealFixtures.Dim("jpeg", 800, 600), ImageRealFixtures.dims(a.imageData!!))
        assertEquals(listOf("boundsOfFile -> 800x600", "decodeFile(sample=1)", "compress(jpeg q=85)", "recycle"), codec.log)

        codec.log.clear()
        val big = tmp.newFile("big.jpg").apply { writeBytes(ImageRealFixtures.jpeg(5000, 3000)) }
        val b = ReadImageTool.imageResult(big, "/w/big.jpg", "t")
        assertEquals("[/w/big.jpg | 5000x3000 | ${big.length()} bytes]", b.output)
        assertEquals(ImageRealFixtures.Dim("jpeg", 2000, 1200), ImageRealFixtures.dims(b.imageData!!))
        assertEquals("decodeFile(sample=2)", codec.log[1])
        assertEquals("both bitmaps released", 2, codec.log.count { it == "recycle" })
    }

    @Test fun `read_image of something that is not an image says so`() = ImageRealJvmCodec.with {
        val f = tmp.newFile("notes.png").apply { writeText("this is not a picture, just some text in a file") }
        val r = ReadImageTool.imageResult(f, "/w/notes.png", "t")
        assertFalse(r.success)
        assertTrue(r.output, r.output.contains("is not a decodable image"))
    }

    /** An OutOfMemoryError from the decoder is a tool error, not a dead process. */
    @Test fun `read_image turns an OutOfMemoryError into a tool error`() {
        val real = ImageRealJvmCodec()
        val failing = object : ImageCodec by real {
            override fun decodeFile(path: String, inSampleSize: Int): Any? = throw OutOfMemoryError("test")
        }
        val previous = ImageBudget.codec
        ImageBudget.codec = failing
        try {
            val f = tmp.newFile("oom.png").apply { writeBytes(ImageRealFixtures.png(3000, 3000)) }
            val r = ReadImageTool.imageResult(f, "/w/oom.png", "View")
            assertFalse(r.success)
            assertEquals(ReadImageTool.outOfMemoryText("/w/oom.png", 3000, 3000), r.output)
            assertEquals("View", r.toolTitle)
            assertNull(r.imageData)
        } finally {
            ImageBudget.codec = previous
        }
    }

    @Test fun `a scale that fails still releases the decoded bitmap`() {
        val real = ImageRealJvmCodec()
        val failing = object : ImageCodec by real {
            override fun scale(bitmap: Any, width: Int, height: Int): Any = throw OutOfMemoryError("test")
        }
        val previous = ImageBudget.codec
        ImageBudget.codec = failing
        try {
            val f = tmp.newFile("oom2.png").apply { writeBytes(ImageRealFixtures.png(3000, 3000)) }
            assertFalse(ReadImageTool.imageResult(f, "/w/oom2.png", "t").success)
            assertEquals(1, real.log.count { it == "recycle" })
        } finally {
            ImageBudget.codec = previous
        }
    }

    // ── MediaStore.loadMedia ────────────────────────────────────────────────

    @Test fun `loadMedia checks the length before it reads`() {
        val src = source("data/storage/MediaStore.kt")
        val fn = src.substringAfter("fun loadMedia(ref: MediaRef): ByteArray? {").substringBefore("\n    }\n")
        assertTrue(fn.indexOf("if (bytes > MAX_LOAD_BYTES)") in 0 until fn.indexOf("file.readBytes()"))
        assertTrue(fn.contains("catch (e: OutOfMemoryError)"))
        assertTrue(src.contains("const val MAX_LOAD_BYTES = 100L * 1024L * 1024L"))
        assertEquals(AttachmentLimits.MAX_IMAGE_BYTES, 100L * 1024L * 1024L)
    }
}
