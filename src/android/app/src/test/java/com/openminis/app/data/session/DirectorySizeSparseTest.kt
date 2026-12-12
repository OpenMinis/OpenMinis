package com.openminis.app.data.session

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.io.RandomAccessFile

/**
 * [FIX-261106-04] Issue #543: a sparse file (an interrupted aria2 download,
 * 20.7 GB long, 18 MB on disk) inflated the Shell Container by its apparent
 * length. Sizing counts a sparse file's allocated blocks; everything else
 * keeps its exact apparent size.
 *
 * The JVM has no `st_blocks`, so the walk tests inject the allocation the way
 * Android's lstat would report it.
 */
class DirectorySizeSparseTest {

    @get:Rule
    val tmp = TemporaryFolder()

    private val realAllocated = SessionStorage.allocatedBytes

    @After
    fun restore() {
        SessionStorage.allocatedBytes = realAllocated
    }

    private fun write(f: File, bytes: Int) {
        f.parentFile?.mkdirs()
        f.writeBytes(ByteArray(bytes))
    }

    @Test
    fun `a sparse file counts its allocated bytes`() {
        assertEquals(18_939_904L, SessionStorage.countedBytes(20_775_436_288L, 18_939_904L))
        assertEquals("fully unwritten", 0L, SessionStorage.countedBytes(1L shl 30, 0L))
    }

    @Test
    fun `an ordinary file keeps its exact apparent size`() {
        assertEquals("rounded up to a block", 5_000L, SessionStorage.countedBytes(5_000L, 8_192L))
        assertEquals("exactly allocated", 8_192L, SessionStorage.countedBytes(8_192L, 8_192L))
        assertEquals("less than one block short", 9_000L, SessionStorage.countedBytes(9_000L, 8_192L))
    }

    @Test
    fun `an inline small file with zero blocks keeps its size`() {
        assertEquals(100L, SessionStorage.countedBytes(100L, 0L))
        assertEquals(4_095L, SessionStorage.countedBytes(4_095L, 0L))
    }

    @Test
    fun `an unreadable allocation falls back to the apparent size`() {
        assertEquals(20_000L, SessionStorage.countedBytes(20_000L, null))
        assertEquals(20_000L, SessionStorage.countedBytes(20_000L, -1L))
    }

    @Test
    fun `the walk counts a sparse file by its blocks and the rest by size`() {
        val root = tmp.newFolder("rootfs")
        write(File(root, "usr/bin/busybox"), 1_000)
        val probe = File(root, "root/dl/t2/probe.bin").apply { parentFile!!.mkdirs() }
        RandomAccessFile(probe, "rw").use { it.setLength(1L shl 30) }
        write(File(root, "root/dl/t2/probe.bin.aria2"), 300)

        SessionStorage.allocatedBytes = { f ->
            if (f.name == "probe.bin") 36_992L * 512 else ((f.length() + 4095) / 4096) * 4096
        }

        assertEquals(36_992L * 512 + 1_000 + 300, SessionStorage.directorySize(root))
    }

    @Test
    fun `a session folder with a sparse file reads its real size`() {
        val files = tmp.newFolder("files")
        val storage = SessionStorage(files)
        val dir = storage.sessionDir("S").apply { mkdirs() }
        write(File(dir, "note.md"), 200)
        RandomAccessFile(File(dir, "big.img"), "rw").use { it.setLength(1L shl 30) }
        SessionStorage.allocatedBytes = { f -> if (f.name == "big.img") 8_192L else f.length() }

        assertEquals(8_192L + 200, storage.minisSize("S"))
    }

    @Test
    fun `off Android the lstat probe answers null, so sizes are unchanged`() {
        val f = tmp.newFile("x").apply { writeBytes(ByteArray(10)) }
        assertNull(SessionStorage.allocatedBytes(f))
        assertEquals(10L, SessionStorage.directorySize(f.parentFile!!))
    }
}
