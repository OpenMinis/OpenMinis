package com.openminis.app.sandbox.offload

import com.openminis.app.ProductionSources
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files

/**
 * [FEAT-261111-07] `minis-scheduled create --prompt-file <path>`
 * (ref OpenMinis/OpenMinis#514).
 */
class ScheduledPromptFileTest {

    @get:Rule val tmp = TemporaryFolder()

    private val max = ScheduledTaskOffloadHandler.PROMPT_FILE_MAX_BYTES

    private fun read(host: File?, roots: List<File>) = OffloadGuestFile.readHost("/p.txt", host, roots, max)
    private fun err(r: OffloadGuestFile.Result) = (r as OffloadGuestFile.Result.Err).message

    // ── reading ───────────────────────────────────────────────────────────

    @Test fun `a UTF-8 file inside the rootfs is read whole`() {
        val root = tmp.newFolder("rootfs")
        val f = File(root, "p.txt").apply { writeText("第一行\nline two\n") }
        assertEquals(OffloadGuestFile.Result.Ok("第一行\nline two\n"), read(f, listOf(root)))
    }

    @Test fun `a BOM is dropped`() {
        val root = tmp.newFolder("rootfs")
        val f = File(root, "p.txt").apply { writeBytes(byteArrayOf(0xEF.toByte(), 0xBB.toByte(), 0xBF.toByte()) + "hi".toByteArray()) }
        assertEquals(OffloadGuestFile.Result.Ok("hi"), read(f, listOf(root)))
    }

    @Test fun `64 KB is accepted, one byte more is not`() {
        val root = tmp.newFolder("rootfs")
        val ok = File(root, "ok.txt").apply { writeText("a".repeat(max)) }
        assertTrue(read(ok, listOf(root)) is OffloadGuestFile.Result.Ok)
        val big = File(root, "big.txt").apply { writeText("a".repeat(max + 1)) }
        assertTrue(err(read(big, listOf(root))).contains("64 KB limit"))
    }

    @Test fun `invalid UTF-8 is refused`() {
        val root = tmp.newFolder("rootfs")
        val f = File(root, "bin").apply { writeBytes(byteArrayOf(0x66, 0xC3.toByte(), 0x28)) }
        assertTrue(err(read(f, listOf(root))).contains("not valid UTF-8"))
    }

    @Test fun `missing, unresolvable and directory paths are refused`() {
        val root = tmp.newFolder("rootfs")
        assertTrue(err(read(File(root, "nope"), listOf(root))).contains("no such file"))
        assertTrue(err(read(null, listOf(root))).contains("cannot be resolved"))
        assertTrue(err(read(File(root, "d").apply { mkdirs() }, listOf(root))).contains("not a regular file"))
    }

    @Test fun `a file outside the rootfs and its mounts is refused`() {
        val root = tmp.newFolder("rootfs")
        val outside = tmp.newFile("secret.xml").apply { writeText("api_key") }
        assertTrue(err(read(outside, listOf(root))).contains("outside the Linux file system"))
        // A bind mount's host directory counts as inside.
        val mount = tmp.newFolder("workspace")
        val inMount = File(mount, "p.txt").apply { writeText("ok") }
        assertEquals(OffloadGuestFile.Result.Ok("ok"), read(inMount, listOf(root, mount)))
    }

    @Test fun `a symlink out of the rootfs is not followed`() {
        val root = tmp.newFolder("rootfs")
        val secret = tmp.newFile("prefs.xml").apply { writeText("api_key") }
        val link = File(root, "link.txt")
        Files.createSymbolicLink(link.toPath(), secret.toPath())
        assertTrue(err(read(link, listOf(root))).contains("outside the Linux file system"))
        // A sibling directory whose name merely starts with the root's is not inside it.
        val sibling = tmp.newFolder("rootfs-other")
        val f = File(sibling, "p.txt").apply { writeText("x") }
        assertTrue(err(read(f, listOf(root))).contains("outside"))
    }

    // ── guest paths ───────────────────────────────────────────────────────

    @Test fun `guest paths are made absolute and folded in guest space`() {
        assertEquals("/root/p.txt", OffloadGuestFile.normalize("p.txt", "/root"))
        assertEquals("/var/minis/workspace/a.md", OffloadGuestFile.normalize("./a.md", "/var/minis/workspace/"))
        assertEquals("/etc/x", OffloadGuestFile.normalize("../../../../etc/x", "/root"))
        assertEquals("/tmp/p", OffloadGuestFile.normalize("/tmp//./p", null))
        assertNull(OffloadGuestFile.normalize("  ", "/root"))
    }

    // ── options ───────────────────────────────────────────────────────────

    private fun args(vararg a: String) = OffloadArgs(a.toList(), booleanFlags = setOf("disabled", "h", "help"))

    @Test fun `--prompt-file and --prompt are exclusive`() {
        assertEquals("/root/p.txt", ScheduledTaskOffloadHandler.promptSource(args("create", "--prompt-file", "/root/p.txt")))
        assertNull(ScheduledTaskOffloadHandler.promptSource(args("create", "--prompt", "hi")))
        val both = runCatching {
            ScheduledTaskOffloadHandler.promptSource(args("create", "--prompt", "hi", "--prompt-file", "/p"))
        }.exceptionOrNull()
        assertTrue(both is IllegalArgumentException && both.message!!.contains("not both"))
        val bare = runCatching { ScheduledTaskOffloadHandler.promptSource(args("create", "--prompt-file")) }.exceptionOrNull()
        assertTrue(bare is IllegalArgumentException && bare.message!!.contains("needs a path"))
    }

    @Test fun `the file is read once, at create, into the stored prompt`() {
        val h = ProductionSources.read("sandbox/offload/ScheduledTaskOffloadHandler.kt")
        val create = h.substringAfter("private fun handleCreate(").substringBefore("\n    private fun ")
        assertTrue(create.contains("val prompt = promptSource(args)?.let { readPromptFile(it) } ?: args.get(\"prompt\", \"p\") ?: \"\""))
        assertTrue(create.contains("prompt = prompt,"))
        // Nothing at fire time reads it.
        val runner = ProductionSources.read("scheduled/ScheduledAgentRunner.kt")
        assertTrue(!runner.contains("prompt-file") && !runner.contains("OffloadGuestFile"))
    }
}
