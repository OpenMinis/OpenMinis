package com.openminis.app.backup.remote

import com.openminis.app.ProductionSources
import com.openminis.app.backup.BackupHistory
import com.openminis.app.ui.settings.backup.opensDestinationBrowser
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.OutputStream

/**
 * [FIX-261029-02] OpenMinis#496: a folder whose provider cannot rename got
 * nothing, every time - the package was written to `.partial`, the rename
 * failed, the partial was deleted.
 */
class LocalFolderWriterTest {

    /** One folder; documents are their display names. */
    private class FakeFolder : LocalFolderWriter.Ops<String> {
        val files = linkedMapOf<String, ByteArrayOutputStream>()
        var renameFlag = true
        var renameWorks = true
        /** Names whose output stream fails on the first write. */
        val failWrites = mutableSetOf<String>()
        val log = mutableListOf<String>()

        override fun deleteChild(parent: String, displayName: String) {
            if (files.remove(displayName) != null) log += "rm $displayName"
        }

        override fun create(parent: String, displayName: String): String {
            files[displayName] = ByteArrayOutputStream()
            log += "create $displayName"
            return displayName
        }

        override fun supportsRename(doc: String) = renameFlag

        override fun openOutput(doc: String): OutputStream {
            val sink = files.getValue(doc)
            if (doc !in failWrites) return sink
            return object : OutputStream() {
                override fun write(b: Int) = throw IOException("No space left on device")
            }
        }

        override fun rename(doc: String, displayName: String): String? {
            log += "rename $doc"
            if (!renameWorks) return null
            files[displayName] = files.remove(doc)!!
            return displayName
        }

        override fun delete(doc: String) {
            if (files.remove(doc) != null) log += "rm $doc"
        }
    }

    private val name = "Minis-backup-x.minisbak"
    private val partial = "$name.partial"
    private lateinit var source: File
    private val bytes = ByteArray(20_000) { (it % 251).toByte() }

    @Before
    fun setUp() {
        source = File.createTempFile("pkg", ".minisbak").apply { writeBytes(bytes); deleteOnExit() }
    }

    private fun write(f: FakeFolder, cancelAfter: Int = Int.MAX_VALUE): LocalFolderWriter.Mode {
        var polls = 0
        return LocalFolderWriter(f).write("tree", name, source, { ++polls > cancelAfter }, null)
    }

    @Test
    fun `a provider that renames gets the partial renamed`() {
        val f = FakeFolder()
        assertEquals(LocalFolderWriter.Mode.RENAMED, write(f))
        assertEquals(setOf(name), f.files.keys)
        assertTrue(f.files.getValue(name).toByteArray().contentEquals(bytes))
    }

    @Test
    fun `a provider that cannot rename gets the final name directly, written once`() {
        val f = FakeFolder().apply { renameFlag = false; renameWorks = false }
        assertEquals(LocalFolderWriter.Mode.DIRECT, write(f))
        assertEquals(setOf(name), f.files.keys)
        assertTrue(f.files.getValue(name).toByteArray().contentEquals(bytes))
        assertFalse("no rename is attempted", f.log.any { it.startsWith("rename") })
        // The empty partial goes before the package is created.
        assertEquals(listOf("create $partial", "rm $partial", "create $name"), f.log)
    }

    @Test
    fun `a rename that fails after the write frees the partial and writes the final name`() {
        val f = FakeFolder().apply { renameWorks = false }
        assertEquals(LocalFolderWriter.Mode.REWRITTEN, write(f))
        assertEquals(setOf(name), f.files.keys)
        assertTrue(f.files.getValue(name).toByteArray().contentEquals(bytes))
        val rmPartial = f.log.indexOf("rm $partial")
        assertTrue("the partial is deleted before the rewrite", rmPartial in 0 until f.log.lastIndexOf("create $name"))
    }

    @Test
    fun `an earlier copy of the same backup is replaced, not duplicated`() {
        for (flag in listOf(true, false)) {
            val f = FakeFolder().apply { renameFlag = flag; renameWorks = flag }
            f.files[name] = ByteArrayOutputStream().apply { write(byteArrayOf(1, 2, 3)) }
            f.files[partial] = ByteArrayOutputStream()
            write(f)
            assertEquals(setOf(name), f.files.keys)
            assertEquals(bytes.size, f.files.getValue(name).size())
        }
    }

    @Test
    fun `cancel leaves nothing behind on every path`() {
        for ((flag, works) in listOf(true to true, false to false, true to false)) {
            val f = FakeFolder().apply { renameFlag = flag; renameWorks = works }
            try {
                write(f, cancelAfter = 1)
                fail("expected a stop")
            } catch (e: LocalFolderDelivery.DeliveryException) {
                assertEquals("Delivery stopped.", e.message)
            }
            assertTrue("flag=$flag works=$works left ${f.files.keys}", f.files.isEmpty())
        }
    }

    @Test
    fun `a stop during the rewrite says stopped, not rename refused`() {
        val f = FakeFolder().apply { renameWorks = false }
        // The first copy polls once per 8 KB buffer plus the final read.
        val e = runCatching { write(f, cancelAfter = 4) }.exceptionOrNull()
        assertEquals("Delivery stopped.", e?.message)
        assertTrue(f.files.isEmpty())
    }

    @Test
    fun `a write that fails and a rename that fails read differently`() {
        val full = FakeFolder().apply { failWrites += partial }
        val writeErr = runCatching { write(full) }.exceptionOrNull()!!.message!!
        assertEquals("No space left on device", writeErr)
        assertTrue(full.files.isEmpty())

        val both = FakeFolder().apply { renameWorks = false; failWrites += name }
        val renameErr = runCatching { write(both) }.exceptionOrNull()!!.message!!
        assertTrue(renameErr, renameErr.startsWith("The folder refused to rename the finished file"))
        assertTrue(renameErr, renameErr.endsWith("No space left on device"))
        assertTrue(both.files.isEmpty())
    }

    @Test
    fun `a local folder row in a record does not open the server browser`() {
        val local = BackupHistory.DestinationOutcome("Phone", succeeded = true, kind = RcloneRemoteStore.BACKEND_LOCAL)
        val server = BackupHistory.DestinationOutcome("NAS", succeeded = true, kind = "webdav")
        val old = BackupHistory.DestinationOutcome("NAS", succeeded = true)
        assertFalse(opensDestinationBrowser(local))
        assertTrue(opensDestinationBrowser(server))
        assertTrue(opensDestinationBrowser(old))
    }

    /** Drift guards: delivery goes through the writer, and the browse route refuses a local folder. */
    @Test
    fun `delivery and the browse route are wired`() {
        val delivery = ProductionSources.read("backup/remote/LocalFolderDelivery.kt")
        assertTrue(delivery.contains("LocalFolderWriter(saf).write(parentDoc, name, packageFile, isCancelled, onProgress)"))
        assertTrue(delivery.contains("DocumentsContract.Document.FLAG_SUPPORTS_RENAME"))
        val screen = ProductionSources.read("ui/settings/backup/BackupHistoryDetailScreen.kt")
        assertTrue(screen.contains("?.takeIf { opensDestinationBrowser(d) }"))
        val nav = ProductionSources.read("ui/navigation/AppNavigation.kt")
        val browse = nav.substringAfter("\"\${Routes.BACKUP_DESTINATION_BROWSE}/{remoteName}\"")
            .substringBefore("BackupDestinationBrowseScreen(")
        assertTrue(browse.contains("RcloneRemoteStore.isLocalFolder(remote.backend)"))
    }
}
