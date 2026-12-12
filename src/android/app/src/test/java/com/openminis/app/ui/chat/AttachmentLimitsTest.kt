package com.openminis.app.ui.chat

import android.net.Uri
import com.openminis.app.ProductionSources
import com.openminis.app.data.storage.MediaStore
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.ByteArrayInputStream
import java.io.File
import java.io.IOException
import java.io.InputStream

/**
 * [FIX-261121-01] (OpenMinis/OpenMinis#593) Sending a large attachment froze
 * the app (the copy ran on the main thread) or ended the process (a 450 MB
 * image read whole: OutOfMemoryError). These run the real ingest:
 *  - a file over its limit is left out before it is opened, by name, and the
 *    rest of the message goes on;
 *  - a file whose size is not reported is stopped by the copy at the limit
 *    and its part removed;
 *  - an ingest stopped half way leaves nothing it wrote;
 *  - a picked item with no MIME type is an image only when it is one.
 */
@RunWith(RobolectricTestRunner::class)
class AttachmentLimitsTest {

    private val context get() = RuntimeEnvironment.getApplication()
    private lateinit var store: MediaStore
    private val sid = "sess-attachment-limits"
    private val uploads get() = File(context.filesDir, "minis-sessions/$sid/attachments/uploads")

    @Before fun setUp() {
        File(context.filesDir, "media").deleteRecursively()
        File(context.filesDir, "minis-sessions/$sid").deleteRecursively()
        store = MediaStore(context)
    }

    @After fun tearDown() {
        File(context.filesDir, "media").deleteRecursively()
        File(context.filesDir, "minis-sessions/$sid").deleteRecursively()
    }

    private fun attachment(name: String, image: Boolean) = InputAttachment(
        fileName = name,
        uri = Uri.parse("content://test/$name"),
        mimeType = if (image) "image/jpeg" else "video/mp4",
        kind = if (image) InputAttachment.Kind.IMAGE else InputAttachment.Kind.DOCUMENT,
    )

    private fun mediaFiles(): List<File> =
        if (store.mediaBaseDir.isDirectory) store.mediaBaseDir.walkTopDown().filter { it.isFile }.toList() else emptyList()

    private fun uploadFiles(): List<File> = uploads.listFiles()?.filter { it.isFile } ?: emptyList()

    private class Run(val tooLarge: MutableList<String> = mutableListOf(), val unsaved: MutableList<String> = mutableListOf(), var opened: MutableList<String> = mutableListOf())

    private fun prepare(
        attachments: List<InputAttachment>,
        run: Run,
        sizes: Map<String, Long> = emptyMap(),
        open: (InputAttachment) -> InputStream? = { ByteArrayInputStream(ByteArray(64) { 3 }) },
        check: () -> Unit = {},
    ) = ChatAttachmentIngest.prepare(
        attachments = attachments,
        sessionId = sid,
        filesDir = context.filesDir,
        mediaStore = store,
        openStream = { run.opened += it.fileName; open(it) },
        clockMs = { 1_795_000_000_000L },
        onBudgetMutated = {},
        fileUri = { Uri.fromFile(it) },
        onUnsaved = { run.unsaved += it },
        sizeOf = { sizes[it.fileName] },
        onTooLarge = { run.tooLarge += it },
        checkCancelled = check,
    )

    // -- the numbers ---------------------------------------------------------

    @Test fun `the limits are 100 MB for an image and 512 MB for any other file`() {
        assertEquals(100L * 1024 * 1024, AttachmentLimits.MAX_IMAGE_BYTES)
        assertEquals(512L * 1024 * 1024, AttachmentLimits.MAX_DOCUMENT_BYTES)
        assertEquals(200L * 1024 * 1024, AttachmentLimits.MAX_IMAGE_BYTES_HELD_PER_SEND)
        assertFalse("exactly at the limit is allowed", AttachmentLimits.declaredTooLarge(AttachmentLimits.MAX_IMAGE_BYTES, isImage = true))
        assertTrue(AttachmentLimits.declaredTooLarge(AttachmentLimits.MAX_IMAGE_BYTES + 1, isImage = true))
        assertFalse("an image-sized limit is not applied to a file", AttachmentLimits.declaredTooLarge(450L * 1024 * 1024, isImage = false))
        assertTrue(AttachmentLimits.declaredTooLarge(AttachmentLimits.MAX_DOCUMENT_BYTES + 1, isImage = false))
        assertFalse("an unknown size rules nothing out", AttachmentLimits.declaredTooLarge(null, isImage = true))
    }

    // -- refused before the first byte --------------------------------------

    @Test fun `a 450 MB image is left out without being opened, and the rest of the message goes on`() {
        val run = Run()
        val prepared = prepare(
            listOf(attachment("huge.jpg", image = true), attachment("notes.pdf", image = false)),
            run,
            sizes = mapOf("huge.jpg" to 450L * 1024 * 1024, "notes.pdf" to 64L),
        )
        assertEquals(listOf("huge.jpg"), run.tooLarge)
        assertEquals("the oversize image was never opened", listOf("notes.pdf"), run.opened)
        assertEquals(listOf("notes.pdf"), prepared.attachmentNames)
        assertTrue(prepared.imageParts.isEmpty())
        assertTrue("not reported as a failed save", run.unsaved.isEmpty())
    }

    @Test fun `a 1_8 GB file is left out before any copy starts`() {
        val run = Run()
        val prepared = prepare(listOf(attachment("big.mp4", image = false)), run, sizes = mapOf("big.mp4" to 1800L * 1024 * 1024))
        assertEquals(listOf("big.mp4"), run.tooLarge)
        assertTrue(run.opened.isEmpty())
        assertTrue(prepared.attachmentNames.isEmpty())
        assertTrue("nothing written", uploadFiles().isEmpty() && mediaFiles().isEmpty())
    }

    @Test fun `a file under the limit is stored as before`() {
        val run = Run()
        val prepared = prepare(listOf(attachment("ok.mp4", image = false)), run, sizes = mapOf("ok.mp4" to 64L))
        assertTrue(run.tooLarge.isEmpty() && run.unsaved.isEmpty())
        assertEquals(listOf("ok.mp4"), prepared.attachmentNames)
        assertEquals(1, uploadFiles().size)
        // [FIX-261121-07] One copy: the uploads file. The media store took a
        // second one until then.
        assertEquals(0, mediaFiles().size)
    }

    // -- the size was not reported ------------------------------------------

    @Test fun `a guarded stream stops once it passes its limit`() {
        val guarded = GuardedInputStream(ByteArrayInputStream(ByteArray(1000)), limitBytes = 300)
        try {
            guarded.readBytes()
            fail("the read must stop at the limit")
        } catch (e: AttachmentTooLargeException) {
            assertEquals(300L, e.limitBytes)
        }
        assertEquals("a stream of exactly the limit is read whole", 300, GuardedInputStream(ByteArrayInputStream(ByteArray(300)), 300).readBytes().size)
    }

    @Test fun `a guarded stream asks before every read and passes on what the check throws`() {
        var asked = 0
        val guarded = GuardedInputStream(ByteArrayInputStream(ByteArray(10)), Long.MAX_VALUE) { asked++; if (asked == 2) throw IllegalStateException("stop") }
        val buf = ByteArray(4)
        assertEquals(4, guarded.read(buf, 0, 4))
        try { guarded.read(buf, 0, 4); fail("the check's exception reaches the reader") } catch (e: IllegalStateException) { assertEquals("stop", e.message) }
    }

    @Test fun `the ingest reads through the guard - a stream that fails as too large is reported so, and its part is removed`() {
        // A source that reports no size and then turns out to be over the
        // limit: the guard's exception, raised here by the source itself so
        // the test does not have to write 512 MB.
        val run = Run()
        val prepared = prepare(
            listOf(attachment("cloud.bin", image = false), attachment("cloud.jpg", image = true)),
            run,
            open = { a ->
                object : InputStream() {
                    var n = 0
                    override fun read(): Int = throw AttachmentTooLargeException(1)
                    override fun read(b: ByteArray, off: Int, len: Int): Int {
                        if (n++ == 0) { b[off] = 1; return 1 }
                        throw AttachmentTooLargeException(1)
                    }
                }
            },
        )
        assertEquals(listOf("cloud.bin", "cloud.jpg"), run.tooLarge)
        assertTrue(run.unsaved.isEmpty())
        assertTrue(prepared.attachmentNames.isEmpty())
        assertTrue("the part that was written is gone", uploadFiles().isEmpty() && mediaFiles().isEmpty())
    }

    @Test fun `a disk that fills up fails the one file, removes its part, and is reported as not saved`() {
        val run = Run()
        val prepared = prepare(
            listOf(attachment("a.bin", image = false)),
            run,
            open = {
                object : InputStream() {
                    var n = 0
                    override fun read(): Int = throw IOException("write failed: ENOSPC (No space left on device)")
                    override fun read(b: ByteArray, off: Int, len: Int): Int {
                        if (n++ == 0) { b[off] = 1; return 1 }
                        throw IOException("write failed: ENOSPC (No space left on device)")
                    }
                }
            },
        )
        assertEquals(listOf("a.bin"), run.unsaved)
        assertTrue(run.tooLarge.isEmpty())
        assertTrue(prepared.attachmentNames.isEmpty())
        assertTrue(uploadFiles().isEmpty() && mediaFiles().isEmpty())
    }

    // -- stopped half way ----------------------------------------------------

    @Test fun `an ingest stopped during a later file removes every file it had written, and the stop reaches the caller`() {
        val run = Run()
        class Stopped : RuntimeException()
        var stop = false
        try {
            prepare(
                listOf(attachment("first.bin", image = false), attachment("second.bin", image = false)),
                run,
                open = { a ->
                    if (a.fileName == "second.bin") stop = true
                    ByteArrayInputStream(ByteArray(64) { 3 })
                },
                check = { if (stop) throw Stopped() },
            )
            fail("the stop must reach the caller")
        } catch (e: Stopped) {
            // expected
        }
        assertTrue("the first file's two copies and the second's part are gone: ${uploadFiles()} ${mediaFiles()}",
            uploadFiles().isEmpty() && mediaFiles().isEmpty())
        assertTrue("a stop is not a failed save", run.unsaved.isEmpty() && run.tooLarge.isEmpty())
    }

    // -- a picked item with no MIME type ------------------------------------

    private val jpegHead = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte(), 0, 0x10, 'J'.code.toByte(), 'F'.code.toByte())
    private val mp4Head = byteArrayOf(0, 0, 0, 0x18, 'f'.code.toByte(), 't'.code.toByte(), 'y'.code.toByte(), 'p'.code.toByte(), 'm'.code.toByte(), 'p'.code.toByte(), '4'.code.toByte(), '2'.code.toByte())

    @Test fun `a type the system reports is trusted without reading the file`() {
        val noRead: () -> ByteArray? = { fail("the file must not be read"); null }
        assertTrue(AttachmentKindSniffer.classify("image/png", "x", noRead).isImage)
        val video = AttachmentKindSniffer.classify("video/mp4", "clip.jpg", noRead)
        assertFalse("a video is a file whatever it is called", video.isImage)
        assertEquals("video/mp4", video.mimeType)
    }

    @Test fun `no type - a video is not taken for a JPEG any more`() {
        val byName = AttachmentKindSniffer.classify(null, "holiday.mp4") { fail("the extension decides"); null }
        assertFalse(byName.isImage)
        assertEquals("video/mp4", byName.mimeType)
        val byBytes = AttachmentKindSniffer.classify(null, "1000012345") { mp4Head }
        assertFalse("no extension, not a picture's first bytes", byBytes.isImage)
        assertEquals("application/octet-stream", byBytes.mimeType)
        assertFalse("nothing to go by", AttachmentKindSniffer.classify(null, null) { null }.isImage)
    }

    @Test fun `no type - a real picture is still an image, by its name or by its first bytes`() {
        val byName = AttachmentKindSniffer.classify(null, "IMG_0001.HEIC") { fail("the extension decides"); null }
        assertTrue(byName.isImage)
        assertEquals("image/heic", byName.mimeType)
        val byBytes = AttachmentKindSniffer.classify(null, "1000012345") { jpegHead }
        assertTrue(byBytes.isImage)
        assertEquals("image/jpeg", byBytes.mimeType)
        assertTrue("a generic type is no answer either", AttachmentKindSniffer.classify("application/octet-stream", "blob") { jpegHead }.isImage)
    }

    // -- wiring --------------------------------------------------------------

    @Test fun `the ingest runs on the IO dispatcher for every caller, and the send can be stopped during it`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("): PreparedAttachments = ingestUserAttachments(attachments, sessionId, stopRequested = { false })"))
        assertTrue(vm.contains("private suspend fun ingestUserAttachments("))
        assertTrue(vm.contains("): PreparedAttachments = withContext(Dispatchers.IO) {"))
        assertEquals("all three callers", 3, vm.split("val prepared = prepareUserAttachments(").size - 1)
        assertTrue(vm.contains("sizeOf = { AttachmentSize.of(context, it.uri) }"))
        assertTrue(vm.contains("_attachmentTooLargeEvent.tryEmit(names.size)"))
        assertTrue(vm.contains("if (wasStreaming && streamJob?.isActive != true) sendIngestStopped.set(true)"))
        assertTrue(vm.contains("val prepared = prepareUserAttachments(currentAttachments, activeSessionId, stopRequested = sendIngestStopped::get, reuseSource = editReuseSource)"))
        assertTrue("a stopped ingest leaves no Resume offer and gives the draft back",
            vm.contains("_canResume.value = false\n                    if (!headless) restoreDraftAfterStoppedSend(text, currentAttachments)"))
    }

    @Test fun `the picker does not default an unknown type to an image, and a stored image is checked before it is read back`() {
        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertFalse(screen.contains("getType(uri) ?: \"image/jpeg\""))
        assertTrue(screen.contains("AttachmentKindSniffer.classify(context.contentResolver.getType(uri), pickedName)"))
        assertTrue(screen.contains("R.string.attachment_too_large"))
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("if (storedBytes > AttachmentLimits.MAX_IMAGE_BYTES) {"))
        assertTrue(vm.contains("AttachmentLimits.oversizeImagePlaceholder(restoredPath, storedBytes)"))
    }

    @Test fun `the model is told about a stored image that was not read back`() {
        val text = AttachmentLimits.oversizeImagePlaceholder("/var/minis/attachments/uploads/a.jpg", 450L * 1024 * 1024)
        assertEquals("[Attached image omitted: it is 450 MB, over the 100 MB limit for images. The file is at /var/minis/attachments/uploads/a.jpg.]", text)
    }
}
