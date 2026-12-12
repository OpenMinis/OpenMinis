package com.openminis.app.sandbox

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.file.Files
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/** [FEAT-261103-02] Installing the bundled manual at /var/minis/docs. */
class MinisManualTest {
    private lateinit var tmp: File
    private lateinit var target: File

    @Before fun setUp() {
        tmp = Files.createTempDirectory("minis-manual").toFile()
        target = File(tmp, "minis-global/docs")
    }

    @After fun tearDown() {
        MinisManual.removeTree(tmp)
    }

    private fun zip(vararg entries: Pair<String, String>): ByteArray {
        val bytes = ByteArrayOutputStream()
        ZipOutputStream(bytes).use { z ->
            for ((name, text) in entries) {
                z.putNextEntry(ZipEntry(name))
                z.write(text.toByteArray())
                z.closeEntry()
            }
        }
        return bytes.toByteArray()
    }

    private fun sync(version: String?, zip: ByteArray) =
        MinisManual.sync(version, { ByteArrayInputStream(zip) }, target)

    @Test
    fun `first launch installs the manual with its stamp, read-only`() {
        val z = zip("README.md" to "# Minis manual", "errors/tool-errors.md" to "# Tool errors")
        assertEquals(MinisManual.Outcome.INSTALLED, sync("v1", z))
        assertEquals("# Minis manual", File(target, "README.md").readText())
        assertEquals("v1", MinisManual.installedVersion(target))
        val page = File(target, "errors/tool-errors.md")
        assertTrue(page.canRead())
        assertFalse("pages are read-only", page.canWrite())
        assertFalse("directories are read-only", File(target, "errors").canWrite())
        assertFalse("no staging dir is left behind", File(target.parentFile, ".docs.staging").exists())
    }

    @Test
    fun `the same stamp is not reinstalled`() {
        val z = zip("README.md" to "a")
        sync("v1", z)
        assertEquals(MinisManual.Outcome.UP_TO_DATE, sync("v1", z))
    }

    /** What the shell can do as PRoot's fake root: write through the read-only bits. */
    private fun asShell(f: File, block: (File) -> Unit) {
        f.parentFile.setWritable(true, true)
        f.setWritable(true, true)
        block(f)
    }

    @Test
    fun `a page changed from the shell is put back at the next launch`() {
        val z = zip("README.md" to "# Minis manual", "errors/tool-errors.md" to "# Tool errors")
        sync("v1", z)
        asShell(File(target, "README.md")) { it.appendText("x\n") }
        assertEquals(MinisManual.Outcome.REPAIRED, sync("v1", z))
        assertEquals("# Minis manual", File(target, "README.md").readText())
        assertFalse(File(target, "README.md").canWrite())
        assertEquals("v1", MinisManual.installedVersion(target))
    }

    @Test
    fun `a file added or removed from the shell is undone at the next launch`() {
        val z = zip("README.md" to "a", "errors/tool-errors.md" to "b")
        sync("v1", z)
        asShell(File(target, "probe.txt")) { it.writeText("x") }
        assertEquals(MinisManual.Outcome.REPAIRED, sync("v1", z))
        assertFalse(File(target, "probe.txt").exists())

        asShell(File(target, "errors/tool-errors.md")) { it.delete() }
        assertEquals(MinisManual.Outcome.REPAIRED, sync("v1", z))
        assertEquals("b", File(target, "errors/tool-errors.md").readText())
    }

    @Test
    fun `an intact manual with a write bit added is relocked, not reinstalled`() {
        val z = zip("README.md" to "a")
        sync("v1", z)
        File(target, "README.md").setWritable(true, true)
        assertEquals(MinisManual.Outcome.UP_TO_DATE, sync("v1", z))
        assertFalse(File(target, "README.md").canWrite())
    }

    @Test
    fun `a new stamp replaces the whole directory, dropping removed pages`() {
        sync("v1", zip("README.md" to "old", "faq/gone.md" to "removed in v2"))
        assertEquals(MinisManual.Outcome.INSTALLED, sync("v2", zip("README.md" to "new")))
        assertEquals("new", File(target, "README.md").readText())
        assertFalse(File(target, "faq/gone.md").exists())
        assertFalse(File(target, "faq").exists())
        assertEquals("v2", MinisManual.installedVersion(target))
    }

    @Test
    fun `a build without a manual leaves the installed one alone`() {
        sync("v1", zip("README.md" to "kept"))
        assertEquals(MinisManual.Outcome.NOT_BUNDLED, sync(null, ByteArray(0)))
        assertEquals("kept", File(target, "README.md").readText())
    }

    @Test
    fun `a zip entry escaping the manual fails and keeps the old manual`() {
        sync("v1", zip("README.md" to "kept"))
        assertEquals(MinisManual.Outcome.FAILED, sync("v2", zip("../../evil.md" to "x")))
        assertFalse(File(tmp, "evil.md").exists())
        assertEquals("kept", File(target, "README.md").readText())
        assertEquals("v1", MinisManual.installedVersion(target))
    }

    @Test
    fun `manual paths are recognised after folding dot segments`() {
        assertTrue(MinisManual.isManualPath("/var/minis/docs"))
        assertTrue(MinisManual.isManualPath("/var/minis/docs/README.md"))
        assertTrue(MinisManual.isManualPath("/var/minis//docs/./cli/x.md"))
        assertTrue(MinisManual.isManualPath("/var/minis/workspace/../docs/x.md"))
        assertFalse(MinisManual.isManualPath("/var/minis/docs/../workspace/x.md"))
        assertFalse(MinisManual.isManualPath("/var/minis/docsx/a.md"))
        assertFalse(MinisManual.isManualPath("/var/minis/workspace/docs/a.md"))
        assertFalse(MinisManual.isManualPath("docs/a.md"))
    }

    @Test
    fun `the manual is a global mount and its write error names it`() {
        assertTrue(MinisManual.GLOBAL_SUBDIR in SessionMounts.GLOBAL_SUBDIRS)
        assertEquals("/var/minis/" + MinisManual.GLOBAL_SUBDIR, MinisManual.LINUX_PATH)
        assertNull(MinisManual.installedVersion(target))
        val err = MinisManual.readOnlyError("/var/minis/docs/README.md")
        assertTrue(err.startsWith("Error: /var/minis/docs/README.md is inside the read-only Minis manual"))
    }
}
