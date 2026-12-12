package com.openminis.app.ui.settings

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files

/** [PAR-261028-05] "Clear Temporary Files" empties the guest's /tmp, keeping what may be in use. */
class ShellTempCleanerTest {

    @get:Rule val tmp = TemporaryFolder()

    private val now = System.currentTimeMillis()
    private val old = now - ShellTempCleaner.KEEP_RECENT_MS - 60_000

    private fun file(dir: File, name: String, bytes: Int, mtime: Long) =
        File(dir, name).apply { parentFile!!.mkdirs(); writeBytes(ByteArray(bytes)); setLastModified(mtime) }

    @Test
    fun `old files go, recent ones stay, and freed bytes add up`() {
        val root = tmp.newFolder("tmp")
        val gone = file(root, "a.log", 100, old)
        val kept = file(root, "live.out", 50, now)
        val r = ShellTempCleaner.clear(root, now)
        assertFalse(gone.exists())
        assertTrue(kept.exists())
        assertEquals(ShellTempCleaner.Result(freedBytes = 100, keptCount = 1, failedCount = 0), r)
        assertTrue("/tmp itself stays", root.isDirectory)
    }

    @Test
    fun `a directory goes only once it is empty`() {
        val root = tmp.newFolder("tmp")
        file(root, "build/x/obj.o", 10, old)
        file(root, "busy/y.txt", 10, old)
        file(root, "busy/now.txt", 10, now)
        ShellTempCleaner.clear(root, now)
        assertFalse(File(root, "build").exists())
        assertTrue(File(root, "busy/now.txt").exists())
        assertFalse(File(root, "busy/y.txt").exists())
    }

    @Test
    fun `a symlink is removed as a link, its target untouched`() {
        val root = tmp.newFolder("tmp")
        val outside = tmp.newFolder("outside")
        val target = file(outside, "keep.txt", 10, old)
        val link = File(root, "link").toPath()
        Files.createSymbolicLink(link, outside.toPath())
        // A fresh link has a fresh mtime; age it (lutimes is not reachable here,
        // so check from "later" instead).
        ShellTempCleaner.clear(root, now + 2 * ShellTempCleaner.KEEP_RECENT_MS)
        assertFalse(Files.exists(link, java.nio.file.LinkOption.NOFOLLOW_LINKS))
        assertTrue(target.exists())
    }

    @Test
    fun `a FIFO is kept`() {
        val root = tmp.newFolder("tmp")
        val fifo = File(root, "pipe")
        val made = runCatching { ProcessBuilder("mkfifo", fifo.absolutePath).start().waitFor() == 0 }.getOrDefault(false)
        org.junit.Assume.assumeTrue(made)
        val r = ShellTempCleaner.clear(root, now + 2 * ShellTempCleaner.KEEP_RECENT_MS)
        assertTrue(fifo.exists())
        assertEquals(1, r.keptCount)
    }

    @Test
    fun `a missing tmp clears nothing`() {
        assertEquals(ShellTempCleaner.Result(0, 0, 0), ShellTempCleaner.clear(File(tmp.root, "none"), now))
    }
}
