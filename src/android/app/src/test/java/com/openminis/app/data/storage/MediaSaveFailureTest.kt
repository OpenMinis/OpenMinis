package com.openminis.app.data.storage

import android.net.Uri
import com.openminis.app.ProductionSources
import com.openminis.app.ui.chat.ChatAttachmentIngest
import com.openminis.app.ui.chat.InputAttachment
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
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
 * [PAR-261112-01] Port of iOS 119711a1f (FIX-261112-03, OpenMinis/OpenMinis#253):
 * a media file that cannot be written is reported, not left for the chat to
 * show as an attachment whose file is missing.
 *
 * Android's saveMedia already threw instead of returning a ref without a
 * file, but the callers dropped the attachment without a word: the message
 * went out without its picture (a file kept its name chip, with nothing
 * behind it) and only logcat knew. These tests run the real MediaStore and
 * the real attachment ingest against a media directory that cannot be
 * written.
 */
@RunWith(RobolectricTestRunner::class)
class MediaSaveFailureTest {

    private val context get() = RuntimeEnvironment.getApplication()
    private lateinit var store: MediaStore
    private val sid = "sess-media-save"

    @Before fun setUp() {
        File(context.filesDir, "media").let { it.deleteRecursively(); it.delete() }
        File(context.filesDir, "minis-sessions/$sid").deleteRecursively()
        store = MediaStore(context)
    }

    @After fun tearDown() {
        File(context.filesDir, "media").let { it.setWritable(true); it.deleteRecursively(); it.delete() }
        File(context.filesDir, "minis-sessions/$sid").deleteRecursively()
    }

    /** A regular file where the media directory should be: nothing can be created under it. */
    private fun blockMediaDir() {
        store.mediaBaseDir.parentFile?.mkdirs()
        store.mediaBaseDir.writeText("not a directory")
    }

    private fun leftovers(): List<File> =
        if (store.mediaBaseDir.isDirectory) store.mediaBaseDir.walkTopDown().filter { it.isFile }.toList() else emptyList()

    @Test fun `a saved file holds the bytes and leaves no temporary file`() {
        val data = ByteArray(4096) { (it % 251).toByte() }
        val ref = store.saveMedia(data, "image/png", sid, "a.png")
        assertArrayEquals(data, File(store.mediaBaseDir, ref.relativePath).readBytes())
        assertEquals("only the file itself", 1, leftovers().size)
    }

    @Test fun `a directory that cannot be created is an error that says what failed`() {
        blockMediaDir()
        try {
            store.saveMedia(ByteArray(10), "image/png", sid, "a.png")
            fail("no ref may come back without a file")
        } catch (e: IOException) {
            val m = e.message.orEmpty()
            assertTrue(m, m.startsWith("[MediaSave] failed path="))
            assertTrue(m, m.contains("/$sid/"))
            assertTrue(m, m.contains("bytes=10"))
            assertTrue(m, m.contains("freeBytes="))
        }
    }

    @Test fun `a write that fails half way leaves no file behind`() {
        val failing = object : InputStream() {
            var sent = 0
            override fun read(): Int = if (sent++ < 1000) 7 else throw IOException("disk full (test)")
        }
        assertNull(store.saveMediaStreamed(failing, "application/zip", sid, "big.zip"))
        assertEquals(emptyList<File>(), leftovers())
    }

    @Test fun `the streamed copy is complete before the file appears under its name`() {
        val ref = store.saveMediaStreamed(ByteArrayInputStream(ByteArray(5000) { 1 }), "application/zip", sid, "ok.zip")!!
        assertEquals(5000L, File(store.mediaBaseDir, ref.relativePath).length())
        assertEquals(1, leftovers().size)
        val src = ProductionSources.read("data/storage/MediaStore.kt")
        assertEquals("both writers go through the temporary file", 2, src.split("writeAtomically(").size - 2)
    }

    // -- the callers ------------------------------------------------------

    private fun attachment(name: String, image: Boolean) = InputAttachment(
        fileName = name,
        uri = Uri.parse("content://test/$name"),
        mimeType = if (image) "image/png" else "application/zip",
        kind = if (image) InputAttachment.Kind.IMAGE else InputAttachment.Kind.DOCUMENT,
    )

    private fun prepare(attachments: List<InputAttachment>, unsaved: MutableList<String>) = ChatAttachmentIngest.prepare(
        attachments = attachments,
        sessionId = sid,
        filesDir = context.filesDir,
        mediaStore = store,
        openStream = { ByteArrayInputStream(ByteArray(64) { 3 }) },
        clockMs = { 1_794_000_000_000L },
        onBudgetMutated = {},
        fileUri = { Uri.fromFile(it) },
        onUnsaved = { unsaved += it },
    )

    @Test fun `an image that cannot be stored is reported by name, and no part points at a missing file`() {
        // [FIX-261121-11] An image is stored in the session folder (its
        // original in uploads, the model's copy beside it); the media
        // directory no longer takes part.
        File(context.filesDir, "minis-sessions/$sid/attachments").mkdirs()
        File(context.filesDir, "minis-sessions/$sid/attachments/uploads").writeText("not a directory")
        val unsaved = mutableListOf<String>()
        val prepared = prepare(listOf(attachment("photo.png", image = true)), unsaved)
        assertEquals(listOf("photo.png"), unsaved)
        assertEquals(emptyList<String>(), prepared.mediaRefPartsJson)
        assertEquals(emptyList<String>(), prepared.attachmentNames)
        assertTrue(prepared.imageParts.isEmpty())
    }

    @Test fun `a file that cannot be stored is reported and keeps no name chip`() {
        // [FIX-261121-07] A file has one copy, in the session's uploads
        // folder; the media directory no longer takes part. A regular file
        // where that folder should be makes the copy fail.
        File(context.filesDir, "minis-sessions/$sid/attachments").mkdirs()
        File(context.filesDir, "minis-sessions/$sid/attachments/uploads").writeText("not a directory")
        val unsaved = mutableListOf<String>()
        val prepared = prepare(listOf(attachment("notes.zip", image = false)), unsaved)
        assertEquals(listOf("notes.zip"), unsaved)
        assertEquals("no chip for a file that is not there", emptyList<String>(), prepared.attachmentNames)
        assertEquals(emptyList<String>(), prepared.mediaRefPartsJson)
    }

    @Test fun `attachments that are stored report nothing`() {
        val unsaved = mutableListOf<String>()
        val prepared = prepare(listOf(attachment("notes.zip", image = false)), unsaved)
        assertEquals(emptyList<String>(), unsaved)
        assertEquals(listOf("notes.zip"), prepared.attachmentNames)
        // [FIX-261121-10] A file has no part; the inventory text names it.
        assertEquals(0, prepared.mediaRefPartsJson.size)
        assertTrue(prepared.attachedFilesXml!!.contains("/var/minis/attachments/uploads/notes.zip"))
    }

    @Test fun `the chat tells the user`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        assertTrue(vm.contains("onUnsaved = { names ->"))
        assertTrue(vm.contains("_attachmentSaveFailedEvent.tryEmit(names.size)"))
        val screen = ProductionSources.read("ui/chat/ChatScreen.kt")
        assertTrue(screen.contains("viewModel.attachmentSaveFailedEvent.collect"))
        assertTrue(screen.contains("R.plurals.attachment_save_failed"))
    }
}
