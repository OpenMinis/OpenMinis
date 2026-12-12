package com.openminis.app.fileguard

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files
import java.nio.file.Paths
import kotlin.concurrent.thread

/**
 * [FEAT-261121-07] The Trash's runtime on real directories: one batch per
 * command and folder, the copy path for another volume with its limits and
 * its fallback to the second question, hard links kept by link2symlink,
 * putting back by folder identity, and the clean-up.
 */
class TrashRuntimeTest {
    @get:Rule val tmp = TemporaryFolder()

    private lateinit var base: String
    private lateinit var store: TrashStore
    private lateinit var runtime: TrashRuntime
    private var limits = TrashLimits(itemBytes = 0, totalBytes = 0, reserveBytes = 0, retentionDays = 7)
    private var free = 10L shl 30
    private var now = 1_800_000_000_000L
    private var otherVolume = false
    private lateinit var config: FileGuardConfiguration
    private val logged = ArrayList<String>()
    private val restoredInto = ArrayList<Set<String>>()

    @Before fun setUp() {
        base = tmp.root.canonicalPath
        store = TrashStore(File(base, "minis-trash"))
        store.now = { now / 1000.0 }
        File(base, "shared").mkdirs()
        File(base, "mount").mkdirs()
        File(base, "sessions/S1/workspace").mkdirs()
        config = FileGuardConfiguration(
            roots = listOf(
                FileGuardRoot(FileGuardRootID.Shared, "$base/shared", true, "/var/minis/shared"),
                FileGuardRoot(FileGuardRootID.Mount("M1"), "$base/mount", true, "/var/minis/mounts/work", "work"),
            ),
            sessionsBase = "$base/sessions",
            workspaceProtected = true,
            trashEnabled = true,
        )
        runtime = TrashRuntime(store, { limits }, { config }, { free }, { logged.add(it) }, afterRestore = { restoredInto.add(it) })
        runtime.clock = { now }
        runtime.onAnotherVolume = { otherVolume && it.startsWith("$base/mount") }
    }

    private fun write(rel: String, text: String): String {
        val f = File(base, rel)
        f.parentFile!!.mkdirs()
        f.writeText(text)
        return f.path
    }

    private fun item(
        host: String,
        root: FileGuardRootID = FileGuardRootID.Shared,
        rel: String = File(host).name,
        token: String = "t1",
        op: FileGuardOperation = FileGuardOperation.UNLINK,
        dir: Boolean = false,
        abort: () -> Boolean = { false },
    ) = FileGuardTrashItem(
        token, op, "/guest/$rel", host, root, rel, dir, FileGuardInitiator.Session("S1"), "CMD", abort,
    )

    @Test fun `one batch per command and folder`() {
        val a = runtime.commit(item(write("shared/a", "a"))) as FileGuardTrashOutcome.Moved
        val b = runtime.commit(item(write("shared/b", "b"))) as FileGuardTrashOutcome.Moved
        val c = runtime.commit(item(write("shared/c", "c"), token = "t2")) as FileGuardTrashOutcome.Moved
        assertEquals(a.batch, b.batch)
        assertTrue(a.batch != c.batch)
        assertFalse(File(base, "shared/a").exists())
        assertEquals(2, store.batch(a.batch)!!.entries.size)
        val entry = store.batch(a.batch)!!.entries.first()
        assertEquals("shared", entry.root)
        assertEquals("session:S1", entry.initiator)
        assertEquals("CMD", entry.command)
        // A token unused for ten minutes is a finished command: a new batch.
        now += 601_000
        val d = runtime.commit(item(write("shared/d", "d"))) as FileGuardTrashOutcome.Moved
        assertTrue(d.batch != a.batch)
    }

    @Test fun `a directory is noted, a file that is gone is nothing, and neither leaves an empty batch`() {
        assertEquals(FileGuardTrashOutcome.Gone, runtime.commit(item("$base/shared/none")))
        assertTrue(store.batches().isEmpty())
        assertTrue((store.batchesDir.list() ?: emptyArray()).isEmpty())
        File(base, "shared/dir").mkdirs()
        assertEquals(FileGuardTrashOutcome.Recorded, runtime.commit(item("$base/shared/dir", op = FileGuardOperation.RMDIR, dir = true)))
        assertEquals("dir", store.batches().single().entries.single().type)
        assertTrue(File(base, "shared/dir").isDirectory)
    }

    @Test fun `a hard link kept by link2symlink is not the Trash's to move`() {
        val data = write("shared/.l2s.f0001.0002", "data")
        Files.createSymbolicLink(Paths.get("$base/shared/.l2s.f0001"), Paths.get(data))
        Files.createSymbolicLink(Paths.get("$base/shared/f"), Paths.get("$base/shared/.l2s.f0001"))
        val name = item("$base/shared/f")
        assertFalse(runtime.canTake(name))
        assertEquals(FileGuardTrashOutcome.Failed, runtime.commit(name))
        // Untouched, and nothing in the Trash - not even an empty batch.
        assertTrue(Files.isSymbolicLink(Paths.get("$base/shared/f")))
        assertEquals("data", File(data).readText())
        assertTrue((store.batchesDir.list() ?: emptyArray()).isEmpty())
        // An ordinary symbolic link is moved as a link.
        Files.createSymbolicLink(Paths.get("$base/shared/plain"), Paths.get(write("shared/target", "t")))
        assertTrue(runtime.canTake(item("$base/shared/plain")))
        assertTrue(runtime.commit(item("$base/shared/plain")) is FileGuardTrashOutcome.Moved)
        assertEquals("t", File(base, "shared/target").readText())
    }

    @Test fun `a file on another volume is copied in and left for the kernel to delete`() {
        otherVolume = true
        val f = write("mount/report.pdf", "x".repeat(1000))
        val it = item(f, FileGuardRootID.Mount("M1"))
        assertTrue(runtime.canTake(it))
        val out = runtime.commit(it) as FileGuardTrashOutcome.Copied
        assertTrue(File(f).exists())
        val entry = store.batch(out.batch)!!.entries.single()
        assertEquals(true, entry.xvol)
        assertEquals("mount:M1", entry.root)
        assertEquals(1000L, entry.size)
    }

    @Test fun `a rename that answers EXDEV is copied even when the volumes looked the same`() {
        store.renameCall = { from, to -> if (to.contains("/files/") && !from.endsWith(".partial")) TrashErrno.EXDEV else TrashFs.rename(from, to) }
        val f = write("mount/a", "a")
        assertTrue(runtime.commit(item(f, FileGuardRootID.Mount("M1"))) is FileGuardTrashOutcome.Copied)
        assertTrue(File(f).exists())
    }

    @Test fun `a copy over a limit or without room is refused before a byte is copied`() {
        otherVolume = true
        var copies = 0
        store.copyCall = { s, d, p -> copies += 1; TrashFs.copyFile(s, d, p) }
        val big = write("mount/big", "x".repeat(2000))
        // Over the per-file limit.
        limits = TrashLimits(itemBytes = 1000, totalBytes = 0, reserveBytes = 0, retentionDays = 7)
        assertFalse(runtime.canTake(item(big, FileGuardRootID.Mount("M1"))))
        assertEquals(FileGuardTrashOutcome.Failed, runtime.commit(item(big, FileGuardRootID.Mount("M1"))))
        // Over the Trash's size limit.
        limits = TrashLimits(itemBytes = 0, totalBytes = 1500, reserveBytes = 0, retentionDays = 7)
        assertFalse(runtime.canTake(item(big, FileGuardRootID.Mount("M1"))))
        // It would leave less than the reserve free.
        limits = TrashLimits(itemBytes = 0, totalBytes = 0, reserveBytes = 1L shl 30, retentionDays = 7)
        free = (1L shl 30) + 1999
        now += 6000 // past the free-space cache
        assertFalse(runtime.canTake(item(big, FileGuardRootID.Mount("M1"))))
        assertEquals(FileGuardTrashOutcome.Failed, runtime.commit(item(big, FileGuardRootID.Mount("M1"))))
        assertEquals(0, copies)
        assertEquals(2000, File(big).length().toInt())
        assertTrue((store.batchesDir.list() ?: emptyArray()).isEmpty())
        // The limits are for copies only: a move on the Trash's own volume takes no space.
        assertTrue(runtime.canTake(item(write("shared/big", "x".repeat(2000)))))
        assertTrue(runtime.commit(item("$base/shared/big")) is FileGuardTrashOutcome.Moved)
    }

    @Test fun `a copy that fails keeps the original and falls back to asking`() {
        otherVolume = true
        store.copyCall = { _, d, _ -> File(d).writeText("half"); TrashErrno.ENOSPC }
        val f = write("mount/a", "aaaa")
        assertEquals(FileGuardTrashOutcome.Failed, runtime.commit(item(f, FileGuardRootID.Mount("M1"))))
        assertEquals("aaaa", File(f).readText())
        Thread.sleep(50)
        assertTrue(store.batches().isEmpty())
    }

    @Test fun `a copy is given up when its command is stopped`() {
        otherVolume = true
        var stop = false
        store.copyCall = { _, d, progress ->
            File(d).writeText("partial")
            var n = 0L
            var r = -1
            while (r < 0) { Thread.sleep(3); n += 10; if (!progress(n)) r = TrashErrno.ECANCELED }
            r
        }
        thread { Thread.sleep(60); stop = true }
        val f = write("mount/slow", "s".repeat(100))
        assertEquals(FileGuardTrashOutcome.Interrupted, runtime.commit(item(f, FileGuardRootID.Mount("M1"), abort = { stop })))
        assertEquals(100, File(f).length().toInt())
        Thread.sleep(60)
        assertTrue(store.batches().isEmpty())
    }

    // MARK: Progress and Cancel  [FEAT-261121-08]

    /** A copy that reports 100 bytes every few milliseconds until told to stop or done. */
    private fun slowCopy(total: Long): (String, String, (Long) -> Boolean) -> Int = { src, dst, progress ->
        File(dst).writeBytes(File(src).readBytes())
        var n = 0L
        var r = -1
        while (r < 0) {
            Thread.sleep(3)
            n += 100
            if (!progress(minOf(n, total))) r = TrashErrno.ECANCELED else if (n >= total) r = 0
        }
        r
    }

    @Test fun `a long copy is shown after a moment, with what is being copied`() {
        otherVolume = true
        val f = write("mount/video.mp4", "v".repeat(3000))
        store.copyCall = slowCopy(3000)
        var changes = 0
        var shown: TrashCopyProgress? = null
        var early: TrashCopyProgress? = TrashCopyProgress("x", "", 0, 0, "", 0, 0)
        runtime.onProgressChange = {
            changes += 1
            if (changes == 2) {
                // Just started: a small file must not flash a card.
                early = runtime.visibleProgress
                now += 2000
            }
            runtime.visibleProgress?.let { if (it.currentBytes > 0) shown = it }
        }
        assertFalse(runtime.isCopying)
        val out = runtime.commit(item(f, FileGuardRootID.Mount("M1"), token = "copy1"))
        assertTrue(out is FileGuardTrashOutcome.Copied)
        assertNull(early)
        assertEquals("copy1", shown!!.id)
        assertEquals("/var/minis/mounts/work", shown!!.folder)
        assertEquals("video.mp4", shown!!.currentName)
        assertEquals(3000L, shown!!.currentSize)
        assertTrue(shown!!.currentBytes in 1..3000)
        assertEquals(0, shown!!.filesDone)
        // Done: nothing is being copied, nothing is shown.
        assertFalse(runtime.isCopying)
        assertNull(runtime.visibleProgress)
    }

    @Test fun `cancelling a copy removes the half-made copy, keeps the original, and stops the command's later copies`() {
        otherVolume = true
        val f = write("mount/big.bin", "b".repeat(5000))
        val next = write("mount/next.bin", "n")
        store.copyCall = slowCopy(5000)
        var copies = 0
        val real = store.copyCall
        store.copyCall = { s, d, p -> copies += 1; real(s, d, p) }
        runtime.onProgressChange = {
            now += 1000
            runtime.visibleProgress?.let { if (it.currentBytes >= 500) runtime.cancelCopy(it.id) }
        }
        val it1 = item(f, FileGuardRootID.Mount("M1"), token = "cmd|mount")
        assertEquals(FileGuardTrashOutcome.Cancelled, runtime.commit(it1))
        assertEquals(5000, File(f).length().toInt())
        Thread.sleep(60)
        // Nothing of it in the Trash: no entry, no ".partial", no empty batch.
        assertTrue(store.batches().isEmpty())
        assertTrue((store.batchesDir.list() ?: emptyArray()).isEmpty())
        assertFalse(runtime.isCopying)
        assertTrue(logged.any { it.startsWith("copy cancelled by the user") })
        // The same command's next file is not copied at all.
        assertEquals(FileGuardTrashOutcome.Cancelled, runtime.commit(item(next, FileGuardRootID.Mount("M1"), token = "cmd|mount")))
        assertEquals(1, copies)
        assertTrue(File(next).exists())
        // Another command is not held by that cancel.
        runtime.onProgressChange = null
        store.copyCall = TrashFs::copyFile
        assertTrue(runtime.commit(item(next, FileGuardRootID.Mount("M1"), token = "other|mount")) is FileGuardTrashOutcome.Copied)
    }

    @Test fun `what was copied before a cancel stays in the Trash, marked incomplete`() {
        otherVolume = true
        val a = write("mount/a", "aaa")
        val b = write("mount/b", "b".repeat(4000))
        val first = runtime.commit(item(a, FileGuardRootID.Mount("M1"), token = "cmd")) as FileGuardTrashOutcome.Copied
        store.copyCall = slowCopy(4000)
        runtime.onProgressChange = { now += 1000; runtime.visibleProgress?.let { runtime.cancelCopy(it.id) } }
        assertEquals(FileGuardTrashOutcome.Cancelled, runtime.commit(item(b, FileGuardRootID.Mount("M1"), token = "cmd")))
        val batch = store.batch(first.batch)!!
        assertEquals(listOf("/guest/a"), batch.entries.map { it.guest })
        assertEquals("cancelled", batch.partialReason)
        assertTrue(File(b).exists())
    }

    // MARK: After a restore  [FEAT-261121-08]

    @Test fun `a restore tells the app which folders got files back, once`() {
        File(base, "skills").mkdirs()
        config = config.copy(roots = config.roots + FileGuardRoot(FileGuardRootID.Skills, "$base/skills", true, "/var/minis/skills"))
        val out = runtime.commit(item(write("skills/weather/SKILL.md", "---"), FileGuardRootID.Skills, rel = "weather/SKILL.md")) as FileGuardTrashOutcome.Moved
        runtime.commit(item(write("skills/weather/run.sh", "#"), FileGuardRootID.Skills, rel = "weather/run.sh"))
        runtime.restore(out.batch)
        assertEquals(listOf(setOf("skills")), restoredInto)
        // Skills: the list is rescanned, and open listings re-read.
        assertEquals(true to true, TrashRestoreEffects.effects(setOf("skills")))
        // Any other folder: only the listings.
        assertEquals(false to true, TrashRestoreEffects.effects(setOf("workspace:S1", "shared")))
        assertEquals(false to false, TrashRestoreEffects.effects(emptySet()))
        assertEquals("trash_restore", TrashRestoreEffects.SKILLS_REASON)
    }

    @Test fun `a restore that puts nothing back tells nobody, and one that lands elsewhere names where it landed`() {
        val out = runtime.commit(item(write("mount/a", "a"), FileGuardRootID.Mount("M1"))) as FileGuardTrashOutcome.Moved
        config = config.copy(roots = config.roots.filter { it.id == FileGuardRootID.Shared })
        runtime.restore(out.batch)
        assertTrue(restoredInto.isEmpty())
        // Under the shared folder instead: it is the shared folder's listing that changed.
        runtime.restore(out.batch, toHostDirectory = "$base/shared/Restored from Trash/${out.batch}")
        assertEquals(listOf(setOf("shared")), restoredInto)
        // A workspace file names its chat.
        config = config.copy(roots = config.roots)
        val ws = runtime.commit(item(write("sessions/S1/workspace/x.py", "x"), FileGuardRootID.Workspace("S1"), token = "w")) as FileGuardTrashOutcome.Moved
        runtime.restore(ws.batch)
        assertEquals(setOf("workspace:S1"), restoredInto.last())
    }

    @Test fun `restore goes by the folder's identity, wherever the folder is today`() {
        val out = runtime.commit(item(write("shared/docs/plan.md", "the plan"), rel = "docs/plan.md")) as FileGuardTrashOutcome.Moved
        runtime.commit(item(write("shared/docs/b.md", "b"), rel = "docs/b.md"))
        // The name is taken again: restored beside it, and the report says where.
        write("shared/docs/plan.md", "new")
        val reports = runtime.restore(out.batch)
        assertEquals(2, reports.size)
        val plan = reports.first { it.guestPath == "/guest/docs/plan.md" }
        assertNull(plan.error)
        assertTrue(plan.renamed)
        assertTrue(plan.restoredGuestPath!!, plan.restoredGuestPath!!.startsWith("/var/minis/shared/docs/plan (restored "))
        assertEquals("new", File(base, "shared/docs/plan.md").readText())
        assertEquals("/var/minis/shared/docs/b.md", reports.first { it.guestPath == "/guest/docs/b.md" }.restoredGuestPath)
        assertEquals("b", File(base, "shared/docs/b.md").readText())
        assertNull(store.batch(out.batch))
    }

    @Test fun `one entry, a folder that is gone, and restoring somewhere else instead`() {
        val out = runtime.commit(item(write("mount/a", "a"), FileGuardRootID.Mount("M1"))) as FileGuardTrashOutcome.Moved
        runtime.commit(item(write("mount/sub/b", "b"), FileGuardRootID.Mount("M1"), rel = "sub/b"))
        // The mount was removed.
        config = config.copy(roots = config.roots.filter { it.id == FileGuardRootID.Shared })
        val failed = runtime.restore(out.batch)
        assertEquals(2, failed.size)
        assertTrue(failed.all { it.error == "The folder it came from is no longer there." })
        assertEquals(2, store.batch(out.batch)!!.entries.size)
        // One entry, to another place, keeping its relative path.
        val target = "$base/shared/Restored from Trash/${out.batch}"
        val one = runtime.restore(out.batch, entryId = "000002", toHostDirectory = target)
        assertEquals(1, one.size)
        assertNull(one[0].error)
        assertNull(one[0].restoredGuestPath)
        assertEquals("b", File(target, "sub/b").readText())
        assertEquals(1, store.batch(out.batch)!!.entries.size)
        assertTrue(runtime.restore("no-such-batch").isEmpty())
        assertTrue(runtime.restore(out.batch, entryId = "000099").isEmpty())
    }

    @Test fun `a workspace entry goes back to its chat, and leaves with the chat`() {
        val ws = FileGuardRootID.Workspace("S1")
        val out = runtime.commit(item(write("sessions/S1/workspace/main.py", "print()"), ws)) as FileGuardTrashOutcome.Moved
        assertEquals("/var/minis/workspace", runtime.guestDirectory("workspace:S1"))
        assertEquals("$base/sessions/S1/workspace", runtime.hostDirectory("workspace:S1"))
        assertEquals("/var/minis/workspace/main.py", runtime.restore(out.batch).single().restoredGuestPath)
        val again = runtime.commit(item("$base/sessions/S1/workspace/main.py", ws)) as FileGuardTrashOutcome.Moved
        val shared = runtime.commit(item(write("shared/keep", "k"), token = "t2")) as FileGuardTrashOutcome.Moved
        runtime.sessionDeleted("S1")
        assertNull(store.batch(again.batch))
        assertEquals(1, store.batch(shared.batch)!!.entries.size)
        // A chat that no longer exists has no workspace to restore into.
        assertNull(runtime.hostDirectory("workspace:GONE"))
    }

    @Test fun `the clean-up runs when due and holds the Trash to its settings`() {
        val out = runtime.commit(item(write("shared/a", "a"))) as FileGuardTrashOutcome.Moved
        now += 8L * 86400 * 1000
        // Not yet due: the move-in above has just swept.
        runtime.sweepIfDue(minIntervalSeconds = 9L * 86400)
        assertEquals(1, store.batches().size)
        runtime.sweepIfDue(minIntervalSeconds = 0)
        assertNull(store.batch(out.batch))
        assertTrue(logged.any { it.startsWith("sweep: expired=1") })
        // A shorter retention takes effect at the next sweep.
        runtime.commit(item(write("shared/b", "b"), token = "t3"))
        limits = TrashLimits(0, 0, 0, retentionDays = 1)
        now += 2L * 86400 * 1000
        runtime.sweepIfDue(0)
        assertTrue(store.batches().isEmpty())
    }

    @Test fun `removing for good from the shell waits for the user's yes`() {
        val gate = TrashConfirmGate()
        val shown = ArrayList<TrashConfirmGate.Question?>()
        gate.onChange = { shown.add(it) }
        var slices = 0
        gate.sleepSlice = { slices += 1; if (slices == 3) gate.respond(gate.currentQuestion!!.id, true) }
        assertTrue(gate.ask("empty", 4, 1234))
        assertEquals("empty", shown.first()!!.action)
        assertEquals(4, shown.first()!!.itemCount)
        assertNull(shown.last())
        // "No", an answer to another question, and nobody answering: all are no.
        gate.sleepSlice = { gate.respond(gate.currentQuestion!!.id, false) }
        assertFalse(gate.ask("purge", 1, 1))
        slices = 0
        gate.sleepSlice = { slices += 1; gate.respond("some-other-id", true) }
        assertFalse(gate.ask("purge", 1, 1))
        assertEquals((TrashConfirmGate.TIMEOUT_SECONDS / 0.25).toInt(), slices)
        // One question at a time: a second one is refused, not queued.
        var inner: Boolean? = null
        gate.sleepSlice = {
            if (inner == null) inner = gate.ask("empty", 1, 1)
            gate.respond(gate.currentQuestion!!.id, true)
        }
        assertTrue(gate.ask("purge", 1, 1))
        assertEquals(false, inner)
    }
}
