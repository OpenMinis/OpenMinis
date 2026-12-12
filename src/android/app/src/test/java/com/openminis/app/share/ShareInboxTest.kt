package com.openminis.app.share

import android.net.Uri
import com.openminis.app.ProductionSources
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import java.io.File
import java.nio.file.Files

/**
 * [FIX-261121-09] (OpenMinis/OpenMinis#593) A file shared into the app is
 * moved into the inbox instead of copied, and deleted once its message is
 * stored or its chip removed. Before, it was copied (on the main thread) and
 * the copy stayed in the cache for good.
 */
@RunWith(RobolectricTestRunner::class)
class ShareInboxTest {

    private lateinit var root: File
    private val filesDir get() = File(root, "files")
    private val cacheDir get() = File(root, "cache")
    private val staging get() = File(filesDir, "share_extension")
    private val body = ByteArray(7000) { (it % 97).toByte() }

    @Before fun setUp() {
        root = Files.createTempDirectory("share-inbox").toFile()
        staging.mkdirs(); cacheDir.mkdirs()
    }

    @After fun tearDown() { root.deleteRecursively() }

    private fun staged(name: String = "shared-ab12.zip") = File(staging, name).apply { writeBytes(body) }

    // -- taking a staged file in ---------------------------------------------

    @Test fun `a staged file is moved, not copied`() {
        val src = staged()
        val taken = ShareInbox.moveIn(src, filesDir, "u1-shared-ab12.zip")!!
        assertEquals(File(filesDir, "share_inbound/u1-shared-ab12.zip"), taken)
        assertArrayEquals(body, taken.readBytes())
        assertFalse("nothing is left in the staging folder", src.exists())
        assertEquals(1, ShareInbox.dir(filesDir).listFiles()!!.size)
    }

    @Test fun `the inbox is under filesDir, next to the staging folder`() {
        // A rename between filesDir and cacheDir can be refused (they are
        // different quota projects on Android 11+), so both ends are in filesDir.
        assertEquals(staging.parentFile, ShareInbox.dir(filesDir).parentFile)
        val store = ProductionSources.read("share/SharedShareStore.kt")
        assertTrue(store.contains("File(context.filesDir, SHARE_DIR)") || store.contains("filesDir"))
    }

    @Test fun `when the inbox cannot be made the staged file stays where it is`() {
        File(filesDir, "share_inbound").writeText("not a directory")
        val src = staged()
        assertNull(ShareInbox.moveIn(src, filesDir, "u1-x.zip"))
        assertTrue(src.exists())
        assertArrayEquals(body, src.readBytes())
    }

    // -- what the inbox owns --------------------------------------------------

    @Test fun `only files directly in the inbox folders are owned`() {
        val taken = ShareInbox.moveIn(staged(), filesDir, "u1-a.zip")!!
        val legacy = File(ShareInbox.legacyDir(cacheDir).apply { mkdirs() }, "old-b.zip").apply { writeBytes(body) }
        val upload = File(filesDir, "minis-sessions/s1/attachments/uploads/a.zip").apply { parentFile!!.mkdirs(); writeBytes(body) }
        val pasted = File(cacheDir, "pasted_text/p.txt").apply { parentFile!!.mkdirs(); writeText("x") }
        assertEquals(taken, ShareInbox.owned(Uri.fromFile(taken), filesDir, cacheDir))
        assertEquals(legacy, ShareInbox.owned(Uri.fromFile(legacy), filesDir, cacheDir))
        assertNull(ShareInbox.owned(Uri.fromFile(upload), filesDir, cacheDir))
        assertNull(ShareInbox.owned(Uri.fromFile(pasted), filesDir, cacheDir))
        assertNull(ShareInbox.owned(Uri.parse("content://picker/1"), filesDir, cacheDir))
        assertNull(ShareInbox.owned(null, filesDir, cacheDir))
        // A path that only passes through the inbox is not in it.
        val through = Uri.fromFile(File(ShareInbox.dir(filesDir), "../minis-sessions/s1/attachments/uploads/a.zip"))
        assertNull(ShareInbox.owned(through, filesDir, cacheDir))
    }

    @Test fun `release deletes the inbox files and nothing else`() {
        val taken = ShareInbox.moveIn(staged(), filesDir, "u1-a.zip")!!
        val upload = File(filesDir, "minis-sessions/s1/attachments/uploads/a.zip").apply { parentFile!!.mkdirs(); writeBytes(body) }
        val removed = ShareInbox.release(
            listOf(Uri.fromFile(taken), Uri.fromFile(upload), Uri.parse("content://picker/1"), null),
            filesDir, cacheDir,
        )
        assertEquals(1, removed)
        assertFalse(taken.exists())
        assertTrue("the stored copy is not the inbox's to delete", upload.exists())
    }

    // -- the sweep --------------------------------------------------------------

    @Test fun `the sweep removes only files older than three days, in both folders`() {
        val now = 1_795_000_000_000L
        val day = 24L * 60 * 60 * 1000
        fun file(dir: File, name: String, ageMs: Long) =
            File(dir.apply { mkdirs() }, name).apply { writeBytes(body); setLastModified(now - ageMs) }
        val fresh = file(ShareInbox.dir(filesDir), "fresh.bin", 2 * day)
        val old = file(ShareInbox.dir(filesDir), "old.bin", 4 * day)
        val legacyFresh = file(ShareInbox.legacyDir(cacheDir), "lfresh.bin", day)
        val legacyOld = file(ShareInbox.legacyDir(cacheDir), "lold.bin", 30 * day)
        val sub = File(ShareInbox.dir(filesDir), "subdir").apply { mkdirs(); setLastModified(now - 30 * day) }
        val elsewhere = file(File(cacheDir, "pasted_text"), "draft.txt", 30 * day)

        val freed = ShareInbox.sweepStale(filesDir, cacheDir, nowMs = now)

        assertEquals(2L * body.size, freed)
        assertTrue(fresh.exists()); assertTrue(legacyFresh.exists())
        assertFalse(old.exists()); assertFalse(legacyOld.exists())
        assertTrue("only regular files are swept", sub.exists())
        assertTrue("no other cache folder is touched", elsewhere.exists())
        assertEquals(3L * 24 * 60 * 60 * 1000, ShareInbox.STALE_AFTER_MS)
    }

    @Test fun `the sweep does nothing when there is no inbox`() {
        assertEquals(0L, ShareInbox.sweepStale(filesDir, cacheDir, nowMs = 1_795_000_000_000L))
    }

    // -- the callers --------------------------------------------------------------

    @Test fun `the composer takes a shared file by moving it`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val take = vm.substringAfter("fun addAttachmentFromStagedShare(").substringBefore("// ─── Message Sending & Agent Loop")
        assertTrue(take.contains("com.openminis.app.share.ShareInbox.moveIn("))
        assertFalse("no second copy of the bytes", take.contains("copyTo("))
        assertFalse(take.contains("cacheDir"))
    }

    @Test fun `a finished ingest releases the inbox files, a stopped one does not reach the release`() {
        val vm = ProductionSources.read("ui/chat/ChatViewModel.kt")
        val ingest = vm.substringAfter("private suspend fun ingestUserAttachments(").substringBefore("private class AttachmentIngestStopped")
        // The release is chained on prepare()'s normal return; a stop is an
        // exception thrown from inside prepare(), so it skips it.
        assertTrue(ingest.contains(").also {"))
        assertTrue(ingest.contains("com.openminis.app.share.ShareInbox.release(attachments.map { a -> a.uri }, context.filesDir, context.cacheDir)"))
        assertTrue(ingest.contains("if (stopRequested()) throw AttachmentIngestStopped()"))
        assertTrue(vm.contains("if (_attachments.value.isEmpty()) _attachments.value = attachments"))
    }

    @Test fun `removing a chip releases its file, clearing the composer does not`() {
        val ext = ProductionSources.read("ui/chat/ChatViewModelUiStateExt.kt")
        val remove = ext.substringAfter("internal fun ChatViewModel.removeAttachment(id: String) {").substringBefore("internal fun ChatViewModel.clearAttachments()")
        assertTrue(remove.contains("ShareInbox.release(removed.map { it.uri }, context.filesDir, context.cacheDir)"))
        val clear = ext.substringAfter("internal fun ChatViewModel.clearAttachments() {").substringBefore("}")
        assertFalse("the attachments may just have moved into a send or a queued prompt", clear.contains("ShareInbox"))
    }

    @Test fun `staging a shared file applies the send's size limits`() {
        val src = ProductionSources.read("share/ShareReceiverActivity.kt")
        val stage = src.substringAfter("private fun copyUriToStaging(").substringBefore("private fun guessExtension(")
        assertTrue(stage.contains("AttachmentLimits.declaredTooLarge(AttachmentSize.of(this, uri), isImage)"))
        assertTrue(stage.contains("GuardedInputStream(input, AttachmentLimits.limitFor(isImage)).copyTo(out, 64 * 1024)"))
        assertTrue(stage.contains("catch (e: AttachmentTooLargeException)"))
        assertEquals("a failed or refused copy leaves no part behind", 2, stage.split("runCatching { dest.delete() }").size - 1)
        assertTrue(src.contains("com.openminis.app.R.string.attachment_too_large"))
    }

    @Test fun `the app sweeps the inbox once at start, off the main thread`() {
        val app = ProductionSources.read("MinisApp.kt")
        assertNotNull(Regex("""Dispatchers\.IO\)\.launch \{\s*runCatching \{ com\.openminis\.app\.share\.ShareInbox\.sweepStale\(filesDir, cacheDir\) \}""").find(app))
    }
}
