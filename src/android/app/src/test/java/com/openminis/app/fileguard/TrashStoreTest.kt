package com.openminis.app.fileguard

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Paths
import java.nio.file.attribute.FileTime
import java.nio.file.attribute.PosixFilePermissions
import java.util.Collections
import java.util.TimeZone
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import kotlin.concurrent.thread

/**
 * [FEAT-261121-07] The Trash's store (TrashStore.kt, as shipped) on real
 * directories: batches, the manifest, moving in, putting back (name taken,
 * parent gone, never replacing), removing for good, retention and size
 * limits, damage, many threads at once, and copying from another volume.
 * Ported from iOS TrashStoreTests.swift (FEAT-261116-11), scenario by
 * scenario; what Android does not have (guest mode and owner, extended
 * attributes, placeholders) is left out, and the link2symlink check is new.
 */
class TrashStoreTest {
    @get:Rule val tmp = TemporaryFolder()

    private lateinit var base: String
    private var clock = 1_800_000_000.0
    private var savedZone: TimeZone? = null

    @Before fun setUp() {
        base = tmp.root.canonicalPath
        savedZone = TimeZone.getDefault()
        TimeZone.setDefault(TimeZone.getTimeZone("UTC"))
    }

    @After fun tearDown() {
        TimeZone.setDefault(savedZone)
    }

    private fun write(rel: String, text: String): String {
        val f = File(base, rel)
        f.parentFile!!.mkdirs()
        f.writeText(text)
        return f.path
    }

    private fun read(path: String): String? = try { File(path).readText() } catch (_: Exception) { null }
    private fun exists(path: String) = Files.exists(Paths.get(path), LinkOption.NOFOLLOW_LINKS)

    private fun newStore(name: String = "store"): TrashStore {
        val s = TrashStore(File(base, name))
        s.now = { clock }
        return s
    }

    private fun req(
        host: String,
        guest: String = "/var/minis/shared/x",
        root: String = "shared",
        rel: String = "x",
        op: String = "unlink",
        dir: Boolean = false,
    ) = TrashMoveRequest(op, guest, host, root, rel, dir, initiator = "session:S1", command = "CMD-1")

    private fun filesIn(store: TrashStore, batch: String): List<String> =
        (File(store.batchesDir, "$batch/files").list() ?: emptyArray()).sorted()

    private inline fun <reified T : TrashError> expect(block: () -> Unit): T {
        try {
            block()
        } catch (e: TrashError) {
            if (e is T) return e
            throw AssertionError("expected ${T::class.simpleName}, got $e")
        }
        fail("expected ${T::class.simpleName}, nothing was thrown")
        throw IllegalStateException()
    }

    // MARK: Batches and moving in

    @Test fun `a batch is a directory named by time and four hex digits`() {
        val store = newStore()
        val b = store.createBatch()
        assertTrue(b, b.startsWith("20270115T080000Z-") && b.length == "20270115T080000Z-".length + 4)
        assertTrue(File(store.batchesDir, "$b/files").isDirectory)
        // A hundred made in the same second all get their own directory.
        assertEquals(100, (0 until 100).map { store.createBatch() }.toSet().size)
    }

    @Test fun `moving in takes the file out of its place and records what puts it back`() {
        val store = newStore()
        val b = store.createBatch()
        val f1 = write("src/a.txt", "alpha")
        val e1 = store.moveIn(req(f1, guest = "/var/minis/shared/a.txt", rel = "a.txt"), b)
        assertFalse(exists(f1))
        assertEquals("000001", e1.id)
        assertEquals("alpha", read(store.batchesDir.path + "/$b/files/000001"))
        assertEquals("shared", e1.root)
        assertEquals("a.txt", e1.rel)
        assertEquals("/var/minis/shared/a.txt", e1.guest)
        assertEquals(f1, e1.host)
        assertEquals(5L, e1.size)
        assertEquals("session:S1", e1.initiator)
        assertEquals("CMD-1", e1.command)
        assertEquals("file", e1.type)
        assertEquals(1_800_000_000.0, e1.deletedAt, 0.0)
        // Two files of the same name never collide: each has its own number.
        val f2 = write("src/a.txt", "second with the same name")
        assertEquals("000002", store.moveIn(req(f2, rel = "a.txt"), b).id)
        assertEquals(2, store.batch(b)!!.entries.size)
        // What is read back is what was written.
        assertEquals(e1, store.batch(b)!!.entries[0])
    }

    @Test fun `a symbolic link is moved as a link and an empty directory is only recorded`() {
        val store = newStore()
        val b = store.createBatch()
        val link = "$base/src/lnk"
        File(base, "src").mkdirs()
        Files.createSymbolicLink(Paths.get(link), Paths.get("$base/src/target-that-does-not-exist"))
        val e = store.moveIn(req(link, rel = "lnk"), b)
        assertEquals("symlink", e.type)
        assertFalse(exists(link))
        assertTrue(Files.isSymbolicLink(Paths.get(store.batchesDir.path + "/$b/files/${e.id}")))
        val d = store.recordDirectory(req("$base/src/emptydir", guest = "/var/minis/shared/emptydir", rel = "emptydir", op = "rmdir", dir = true), b)
        assertEquals("dir", d?.type)
        assertTrue(store.batch(b)!!.entries.any { it.type == "dir" && it.rel == "emptydir" })
        // A path that is not there cannot be moved in: nothing recorded.
        val n = store.batch(b)!!.entries.size
        expect<TrashError.Changed> { store.moveIn(req("$base/src/nothere"), b) }
        assertEquals(n, store.batch(b)!!.entries.size)
    }

    // MARK: Failures leave the original where it was

    @Test fun `a move that cannot be made leaves the file untouched and records nothing`() {
        val store = newStore()
        val b = store.createBatch()
        val fx = write("src/x.txt", "x")
        store.renameCall = { _, _ -> TrashErrno.EXDEV }
        assertEquals(TrashErrno.EXDEV, expect<TrashError.CannotMove> { store.moveIn(req(fx), b) }.errno)
        assertEquals("x", read(fx))
        assertEquals(0, store.batch(b)!!.entries.size)
        for (e in listOf(TrashErrno.EPERM, TrashErrno.EACCES, TrashErrno.ENOTSUP)) {
            store.renameCall = { _, _ -> e }
            assertEquals(e, expect<TrashError.CannotMove> { store.moveIn(req(fx), b) }.errno)
        }
        store.renameCall = { _, _ -> TrashErrno.ENOSPC }
        assertEquals(TrashErrno.ENOSPC, expect<TrashError.Io> { store.moveIn(req(fx), b) }.errno)
        assertEquals("x", read(fx))
    }

    @Test fun `a manifest line that cannot be written puts the file back`() {
        val store = newStore()
        val b = store.createBatch()
        val fx = write("src/x.txt", "x")
        store.appendCall = { _, _ -> false }
        expect<TrashError.Io> { store.moveIn(req(fx), b) }
        assertEquals("x", read(fx))
        assertTrue(filesIn(store, b).isEmpty())
    }

    @Test fun `a file swapped between the check and the move is put back and nothing is kept`() {
        val store = newStore()
        val b = store.createBatch()
        val fx = write("src/x.txt", "x")
        store.renameCall = { from, to ->
            // Somebody swaps the file between the check and the move.
            if (from.endsWith("/x.txt") && !to.endsWith("/x.txt")) {
                File(from).delete()
                File(from).writeText("other")
            }
            TrashFs.rename(from, to)
        }
        expect<TrashError.Changed> { store.moveIn(req(fx), b) }
        assertEquals("other", read(fx))
        assertTrue(filesIn(store, b).isEmpty())
    }

    // MARK: Listing, damage

    @Test fun `a damaged manifest still lists what it can`() {
        val store = newStore()
        val b = store.createBatch()
        store.moveIn(req(write("src/a", "alpha"), rel = "a"), b)
        store.moveIn(req(write("src/b", "be"), rel = "b"), b)
        assertEquals(7L, store.batch(b)!!.size)
        val manifest = File(store.batchesDir, "$b/manifest.jsonl")
        // A last line cut short by a crash is skipped; the rest still lists.
        manifest.appendText("{\"entry\":{\"id\":\"0000")
        assertEquals(2, store.batch(b)!!.entries.size)
        manifest.appendText("\n")
        // A file no line accounts for is an orphan of its batch.
        File(store.batchesDir, "$b/files/000099").writeText("stray")
        assertEquals(listOf("000099"), store.batch(b)!!.orphans)
        assertEquals(12L, store.batch(b)!!.size)
        // An entry whose file vanished from the trash is no longer listed.
        File(store.batchesDir, "$b/files/000002").delete()
        assertFalse(store.batch(b)!!.entries.any { it.id == "000002" })
        // A batch with no manifest at all still lists, empty.
        val b2 = store.createBatch()
        assertTrue(store.batch(b2)!!.isEmpty)
        // A restarted app continues a batch's numbering after what is there.
        val again = newStore()
        assertEquals("000100", again.moveIn(req(write("src/later.txt", "later"), rel = "later.txt"), b).id)
    }

    // MARK: Putting back

    @Test fun `restore puts the file back and removes the emptied batch`() {
        val store = newStore("restore")
        val b = store.createBatch()
        val orig = write("home/docs/plan.md", "the plan")
        val e = store.moveIn(req(orig, guest = "/var/minis/shared/docs/plan.md", rel = "docs/plan.md"), b)
        assertEquals(TrashRestoreResult(orig, renamed = false), store.restore(e.id, b, orig))
        assertEquals("the plan", read(orig))
        assertNull(store.batch(b))
        assertFalse(exists(store.batchesDir.path + "/$b"))
    }

    @Test fun `restore never replaces - a taken name gets a new one beside it`() {
        val store = newStore("restore")
        val orig = write("home/docs/plan.md", "the plan")
        val b2 = store.createBatch()
        val e2 = store.moveIn(req(orig, rel = "docs/plan.md"), b2)
        write("home/docs/plan.md", "a NEW file took the name")
        val r2 = store.restore(e2.id, b2, orig)
        assertEquals("a NEW file took the name", read(orig))
        assertTrue(r2.renamed)
        assertEquals("$base/home/docs/plan (restored 01-15 08.00).md", r2.hostPath)
        assertEquals("the plan", read(r2.hostPath))
        // That name taken too: the next one.
        val b3 = store.createBatch()
        val e3 = store.moveIn(req(orig, rel = "docs/plan.md"), b3)
        write("home/docs/plan.md", "third")
        assertEquals("$base/home/docs/plan (restored 01-15 08.00 2).md", store.restore(e3.id, b3, orig).hostPath)
    }

    @Test fun `alternative names keep the extension and work without one`() {
        val utc = TimeZone.getTimeZone("UTC")
        assertEquals("/a/notes (restored 01-15 08.00)", TrashStore.alternativeName("/a/notes", 1, clock, utc))
        assertEquals("/a/.env (restored 01-15 08.00)", TrashStore.alternativeName("/a/.env", 1, clock, utc))
        assertEquals("/a/x.tar (restored 01-15 08.00 3).gz", TrashStore.alternativeName("/a/x.tar.gz", 3, clock, utc))
    }

    @Test fun `restore makes missing parents again, goes elsewhere, and remakes a recorded directory`() {
        val store = newStore("restore")
        val deep = write("home/gone/deeper/file.txt", "deep")
        val b4 = store.createBatch()
        val e4 = store.moveIn(req(deep, rel = "gone/deeper/file.txt"), b4)
        File(base, "home/gone").deleteRecursively()
        assertEquals(deep, store.restore(e4.id, b4, deep).hostPath)
        assertEquals("deep", read(deep))
        val b5 = store.createBatch()
        val e5 = store.moveIn(req(deep, rel = "gone/deeper/file.txt"), b5)
        val elsewhere = "$base/another/place/file.txt"
        assertEquals(elsewhere, store.restore(e5.id, b5, elsewhere).hostPath)
        assertEquals("deep", read(elsewhere))
        val b6 = store.createBatch()
        val d = store.recordDirectory(req("$base/home/emptied", rel = "emptied", op = "rmdir", dir = true), b6)!!
        store.restore(d.id, b6, "$base/home/emptied")
        assertTrue(File(base, "home/emptied").isDirectory)
        // Twice, or a wrong id: no such entry.
        expect<TrashError.NoSuchEntry> { store.restore(e5.id, b5, elsewhere) }
    }

    @Test fun `a whole deletion is put back from one reading of its manifest`() {
        val store = newStore("restore")
        val b = store.createBatch()
        for (i in 1..40) store.moveIn(req(write("home/many/f$i", "data$i"), rel = "many/f$i"), b)
        val entries = store.batch(b)!!.entries
        var reads = 0
        val manifest = File(store.batchesDir, "$b/manifest.jsonl")
        for (entry in entries) {
            val before = manifest.length()
            store.restoreEntry(entry, b, "$base/home/many/${File(entry.rel).name}")
            // One line more per file; the batch itself is still there.
            assertTrue(manifest.length() > before)
            reads += 1
        }
        assertEquals(40, reads)
        assertTrue(store.hasBatch(b))
        assertTrue(store.batch(b)!!.isEmpty)
        // An entry that has left the Trash meanwhile is "no such entry".
        expect<TrashError.NoSuchEntry> { store.restoreEntry(entries[0], b, "$base/home/many/again") }
        store.removeBatchIfEmpty(b)
        assertFalse(store.hasBatch(b))
        assertEquals("data7", read("$base/home/many/f7"))
    }

    @Test fun `exclusive rename refuses an existing name and keeps the source`() {
        val a = write("ex/a", "a")
        val b = write("ex/b", "b")
        assertEquals(TrashErrno.EEXIST, TrashFs.renameExclusive(a, b))
        assertEquals("a", read(a))
        assertEquals("b", read(b))
        assertEquals(0, TrashFs.renameExclusive(a, "$base/ex/c"))
        assertEquals("a", read("$base/ex/c"))
        assertFalse(exists(a))
    }

    // MARK: Removing for good, retention, size

    private fun batchWith(store: TrashStore, name: String, bytes: Int, root: String = "shared"): String {
        val b = store.createBatch()
        store.moveIn(req(write("p/$name", "x".repeat(bytes)), root = root, rel = name), b)
        return b
    }

    @Test fun `the sweep removes what is past its time, then the oldest over the size limit`() {
        val store = newStore("purge")
        val old = batchWith(store, "old", 100)
        clock += 3 * 86400
        val mid = batchWith(store, "mid", 200)
        clock += 3 * 86400
        val new = batchWith(store, "new", 300)
        assertEquals(listOf(new, mid, old), store.batches().map { it.id })
        assertEquals(600L, store.totalSize())
        clock += 2 * 86400 // old is 8 days, mid 5, new 2
        var sw = store.sweep(7, 0)
        assertEquals(1, sw.expired)
        assertEquals(listOf(new, mid), store.batches().map { it.id })
        assertFalse(exists(store.batchesDir.path + "/$old"))
        assertTrue(store.batchesDir.list()!!.none { it.startsWith(".purging-") })
        sw = store.sweep(7, 400)
        assertEquals(1, sw.evicted)
        assertEquals(listOf(new), store.batches().map { it.id })
        // The newest batch is never evicted for size, even alone over the limit.
        sw = store.sweep(7, 10)
        assertEquals(0, sw.evicted)
        assertEquals(1, store.batches().size)
        // The clock went back: nothing is removed early.
        clock -= 30 * 86400
        assertEquals(0, store.sweep(7, 0).expired)
        assertEquals(1, store.batches().size)
        clock += 30 * 86400
        // What an interrupted purge left, and an empty batch, are cleaned up.
        File(store.batchesDir, ".purging-leftover/files").mkdirs()
        val emptyBatch = store.createBatch()
        sw = store.sweep(7, 0)
        assertEquals(2, sw.leftovers)
        assertFalse(exists(store.batchesDir.path + "/.purging-leftover"))
        assertNull(store.batch(emptyBatch))
        // Retention 0 removes everything at the next sweep.
        assertEquals(1, store.sweep(0, 0).expired)
        assertTrue(store.batches().isEmpty())
    }

    @Test fun `a deleted chat takes its workspace entries along and nothing else`() {
        val store = newStore("purge")
        val ws1 = batchWith(store, "w1", 10, root = "workspace:S1")
        val shared = batchWith(store, "s1", 10)
        val mixed = store.createBatch()
        store.moveIn(req(write("p/m1", "1"), root = "workspace:S1", rel = "m1"), mixed)
        store.moveIn(req(write("p/m2", "2"), root = "mount:M", rel = "m2"), mixed)
        assertEquals(2, store.purgeRoot("workspace:S1"))
        assertNull(store.batch(ws1))
        assertEquals(1, store.batch(shared)!!.entries.size)
        assertEquals(listOf("mount:M"), store.batch(mixed)!!.entries.map { it.root })
        // One entry removed for good; again: no such entry.
        val pe = store.batch(shared)!!.entries[0]
        store.purgeEntry(pe.id, shared)
        assertNull(store.batch(shared))
        expect<TrashError.NoSuchEntry> { store.purgeEntry(pe.id, shared) }
        assertEquals(1, store.empty())
        assertTrue(store.batches().isEmpty())
        assertTrue(store.batchesDir.list()!!.isEmpty())
    }

    @Test fun `removing a batch never follows a link kept in it`() {
        val store = newStore("purge")
        val precious = write("precious/keep.txt", "the user's")
        val link = "$base/p/dirlink"
        File(base, "p").mkdirs()
        Files.createSymbolicLink(Paths.get(link), Paths.get("$base/precious"))
        val b = store.createBatch()
        store.moveIn(req(link, rel = "dirlink"), b)
        assertTrue(store.purgeBatch(b))
        assertEquals("the user's", read(precious))
    }

    // MARK: Many at once

    @Test fun `many threads move in and restore at once`() {
        val store = newStore("many")
        val b = store.createBatch()
        val paths = (0 until 200).map { write("c/f$it", "data$it") }
        val pool = Executors.newFixedThreadPool(8)
        val ids = Collections.synchronizedList(ArrayList<String>())
        var latch = CountDownLatch(paths.size)
        for (p in paths) pool.execute {
            runCatching { ids.add(store.moveIn(req(p, rel = File(p).name), b).id) }
            latch.countDown()
        }
        assertTrue(latch.await(30, TimeUnit.SECONDS))
        assertEquals(200, ids.toSet().size)
        assertEquals(200, store.batch(b)!!.entries.size)
        assertTrue(store.batch(b)!!.orphans.isEmpty())
        assertTrue(store.batch(b)!!.entries.all { read(store.batchesDir.path + "/$b/files/${it.id}") == "data" + it.rel.drop(1) })
        // Eight threads delete the same file: exactly one puts it in the trash.
        val race = write("c/race", "one file")
        val won = AtomicInteger()
        val lost = AtomicInteger()
        latch = CountDownLatch(8)
        repeat(8) {
            pool.execute {
                try { store.moveIn(req(race, rel = "race"), b); won.incrementAndGet() } catch (_: Exception) { lost.incrementAndGet() }
                latch.countDown()
            }
        }
        assertTrue(latch.await(30, TimeUnit.SECONDS))
        assertEquals(1, won.get())
        assertEquals(7, lost.get())
        assertEquals(1, store.batch(b)!!.entries.count { it.rel == "race" })
        // 50 restores while 50 more files are moved in.
        val targets = store.batch(b)!!.entries.take(50)
        val restored = AtomicInteger()
        latch = CountDownLatch(100)
        for (e in targets) {
            pool.execute {
                runCatching { store.restore(e.id, b, "$base/back/${e.id}-${e.rel}"); restored.incrementAndGet() }
                latch.countDown()
            }
            pool.execute {
                runCatching { store.moveIn(req(write("c/extra-${e.id}", "e"), rel = "extra"), b) }
                latch.countDown()
            }
        }
        assertTrue(latch.await(30, TimeUnit.SECONDS))
        pool.shutdown()
        assertEquals(50, restored.get())
        assertEquals(201 - 50 + 50, store.batch(b)!!.entries.size)
        assertTrue(store.batch(b)!!.orphans.isEmpty())
    }

    // MARK: Copying in from another volume

    private fun fastControl(
        isCancelled: () -> Boolean = { false },
        shouldAbort: () -> Boolean = { false },
        onProgress: (Long) -> Unit = {},
    ) = TrashCopyControl(isCancelled, shouldAbort, onProgress, sleepSlice = { Thread.sleep(1) })

    @Test fun `a copy leaves the original in place and keeps time and permissions`() {
        val store = newStore("copy")
        val b = store.createBatch()
        val src = write("usb/doc.txt", "from another volume")
        Files.setPosixFilePermissions(Paths.get(src), PosixFilePermissions.fromString("rw-r-----"))
        Files.setLastModifiedTime(Paths.get(src), FileTime.from(1_700_000_000, TimeUnit.SECONDS))
        val e = store.copyIn(req(src, guest = "/var/minis/mounts/USB/doc.txt", root = "mount:U", rel = "doc.txt"), b, fastControl())
        val kept = store.batchesDir.path + "/$b/files/${e.id}"
        assertEquals("from another volume", read(src))
        assertEquals("from another volume", read(kept))
        assertEquals(listOf(e.id), filesIn(store, b))
        assertEquals(1_700_000_000L, Files.getLastModifiedTime(Paths.get(kept)).to(TimeUnit.SECONDS))
        assertEquals("rw-r-----", PosixFilePermissions.toString(Files.getPosixFilePermissions(Paths.get(kept))))
        // Its entry says it came from another volume and what was verified.
        assertEquals(true, e.xvol)
        assertEquals("size+mtime", e.verified)
        assertNotNull(e.copyMs)
        assertEquals(true, store.batch(b)!!.entries.first().xvol)
        // A symbolic link is copied as a link with the same target.
        val link = "$base/usb/alink"
        Files.createSymbolicLink(Paths.get(link), Paths.get("/nonexistent/target"))
        val le = store.copyIn(req(link, root = "mount:U", rel = "alink"), b, fastControl())
        assertEquals("symlink", le.type)
        assertEquals("/nonexistent/target", Files.readSymbolicLink(Paths.get(store.batchesDir.path + "/$b/files/${le.id}")).toString())
    }

    /** A slow copy: reports 1 KB at a time, forever unless told to stop. */
    private fun slowCopy(stall: Boolean = false): (String, String, (Long) -> Boolean) -> Int = { _, dst, progress ->
        File(dst).writeText("partial")
        var n = 0L
        var result = -1
        while (result < 0) {
            Thread.sleep(3)
            if (!stall) n += 1024
            if (!progress(n)) result = TrashErrno.ECANCELED
        }
        result
    }

    private fun noPartials(store: TrashStore, batch: String): Boolean {
        Thread.sleep(40) // the helper thread removes what it wrote
        return filesIn(store, batch).none { it.endsWith(".partial") }
    }

    @Test fun `a copy that is cancelled, stopped or stalled leaves nothing behind`() {
        val store = newStore("copy")
        val b = store.createBatch()
        val big = write("usb/big.bin", "x".repeat(4096))
        store.copyCall = slowCopy()
        var cancel = false
        val seen = ArrayList<Long>()
        expect<TrashError.Cancelled> {
            store.copyIn(req(big, root = "mount:U", rel = "big.bin"), b, fastControl(isCancelled = { cancel }, onProgress = { seen.add(it); if (it >= 3072) cancel = true }))
        }
        assertEquals(4096, read(big)!!.length)
        assertTrue(noPartials(store, b))
        assertFalse(store.batch(b)!!.entries.any { it.rel == "big.bin" })
        assertTrue(seen.size >= 3 && seen == seen.sorted() && seen.last() >= 3072)
        // The deleting command is stopped in the middle.
        var killed = false
        thread { Thread.sleep(30); killed = true }
        expect<TrashError.Interrupted> { store.copyIn(req(big, root = "mount:U", rel = "big.bin"), b, fastControl(shouldAbort = { killed })) }
        assertEquals(4096, read(big)!!.length)
        assertTrue(noPartials(store, b))
        // No byte for 60 seconds: the caller stops waiting.
        var fake = 0.0
        store.copyCall = slowCopy(stall = true)
        expect<TrashError.Stalled> {
            store.copyIn(
                req(big, root = "mount:U", rel = "big.bin"), b,
                TrashCopyControl(stallSeconds = 60.0, uptime = { fake }, sleepSlice = { fake += 1; Thread.sleep(1) }),
            )
        }
        assertTrue(fake >= 60 && fake < 70)
        assertEquals(4096, read(big)!!.length)
        assertTrue(noPartials(store, b))
        // Slow is not stalled: a copy that keeps producing bytes runs on.
        fake = 0.0
        store.copyCall = { src, dst, progress ->
            File(src).copyTo(File(dst))
            for (i in 1..6) { Thread.sleep(40); progress(i.toLong()) }
            0
        }
        store.copyIn(
            req(big, root = "mount:U", rel = "big-slow.bin"), b,
            TrashCopyControl(stallSeconds = 60.0, uptime = { fake }, sleepSlice = { fake += 2; Thread.sleep(4) }),
        )
        assertTrue(fake > 60)
    }

    @Test fun `a copy that fails or races a writer keeps nothing it should not`() {
        val store = newStore("copy")
        val b = store.createBatch()
        val big = write("usb/big.bin", "x".repeat(4096))
        // No space on the device.
        store.copyCall = { _, _, _ -> TrashErrno.ENOSPC }
        assertEquals(TrashErrno.ENOSPC, expect<TrashError.Io> { store.copyIn(req(big, root = "mount:U", rel = "big.bin"), b, fastControl()) }.errno)
        assertEquals(4096, read(big)!!.length)
        assertTrue(noPartials(store, b))
        // The original was written to during the first copy: copied once more.
        var copies = 0
        store.copyCall = { src, dst, progress ->
            copies += 1
            val r = TrashFs.copyFile(src, dst, progress)
            if (copies == 1) File(src).appendText("more")
            r
        }
        val changing = write("usb/changing.txt", "v1")
        val che = store.copyIn(req(changing, root = "mount:U", rel = "changing.txt"), b, fastControl())
        assertEquals(2, copies)
        assertEquals("v1more", read(store.batchesDir.path + "/$b/files/${che.id}"))
        assertEquals(6L, che.size)
        // It keeps changing: given up after the second copy.
        copies = 0
        store.copyCall = { src, dst, progress ->
            copies += 1
            val r = TrashFs.copyFile(src, dst, progress)
            File(src).appendText("x")
            r
        }
        val busy = write("usb/busy.txt", "b")
        expect<TrashError.Changed> { store.copyIn(req(busy, root = "mount:U", rel = "busy.txt"), b, fastControl()) }
        assertEquals(2, copies)
        assertEquals("bxx", read(busy))
        assertTrue(noPartials(store, b))
        // The manifest line cannot be written after a copy: the copy is removed.
        store.copyCall = TrashFs::copyFile
        store.appendCall = { _, _ -> false }
        val noline = write("usb/noline.txt", "n")
        val n = filesIn(store, b).size
        expect<TrashError.Io> { store.copyIn(req(noline, root = "mount:U", rel = "noline.txt"), b, fastControl()) }
        assertEquals("n", read(noline))
        assertEquals(n, filesIn(store, b).size)
    }

    @Test fun `leftovers of a killed app and partial batches`() {
        val store = newStore("copy")
        val b = store.createBatch()
        store.moveIn(req(write("usb/k", "k"), rel = "k"), b)
        File(store.batchesDir, "$b/files/000777.partial").writeText("half")
        // Neither an entry nor an orphan, and not counted.
        assertTrue(store.batch(b)!!.orphans.isEmpty())
        assertEquals(1L, store.batch(b)!!.size)
        // An ordinary sweep does not touch it (a copy may be running).
        store.sweep(7, 0)
        assertTrue("000777.partial" in filesIn(store, b))
        assertEquals(1, store.removePartials())
        assertFalse("000777.partial" in filesIn(store, b))
        store.markPartial(b, "no room")
        assertEquals("no room", store.batch(b)!!.partialReason)
    }

    @Test fun `restore across volumes copies beside the target and still never replaces`() {
        val store = newStore("copy")
        val xb = store.createBatch()
        val xsrc = write("usb/back.txt", "going back")
        val xe = store.copyIn(req(xsrc, root = "mount:U", rel = "back.txt"), xb, fastControl())
        File(xsrc).delete()
        // The volume boundary: a rename out of the Trash's own directory answers EXDEV.
        val staging = ArrayList<String>()
        store.exclusiveRenameCall = { from, to ->
            if (from.startsWith(store.batchesDir.path)) TrashErrno.EXDEV else { staging.add(from); TrashFs.renameExclusive(from, to) }
        }
        val target = "$base/usb/back.txt"
        assertEquals(target, store.restore(xe.id, xb, target).hostPath)
        assertEquals("going back", read(target))
        assertNull(store.batch(xb))
        assertEquals(1, staging.size)
        assertTrue(staging[0].startsWith("$base/usb/.minis-restore-"))
        assertTrue(File(base, "usb").list()!!.none { it.startsWith(".minis-restore-") })
        // The name is taken: it lands beside it under another name.
        val xb2 = store.createBatch()
        val xsrc2 = write("usb/taken.txt", "the trashed one")
        val xe2 = store.copyIn(req(xsrc2, root = "mount:U", rel = "taken.txt"), xb2, fastControl())
        write("usb/taken.txt", "a new file")
        val r = store.restore(xe2.id, xb2, "$base/usb/taken.txt")
        assertTrue(r.renamed)
        assertEquals("a new file", read("$base/usb/taken.txt"))
        assertEquals("the trashed one", read(r.hostPath))
        // The target volume is full: the entry STAYS in the Trash, no half file is left.
        val xb3 = store.createBatch()
        val xsrc3 = write("usb/full.txt", "stays in the trash")
        val xe3 = store.copyIn(req(xsrc3, root = "mount:U", rel = "full.txt"), xb3, fastControl())
        File(xsrc3).delete()
        store.copyCall = { _, dst, _ -> File(dst).writeText("half"); TrashErrno.ENOSPC }
        assertEquals(TrashErrno.ENOSPC, expect<TrashError.Io> { store.restore(xe3.id, xb3, "$base/usb/full.txt") }.errno)
        assertEquals(1, store.batch(xb3)!!.entries.size)
        assertFalse(exists("$base/usb/full.txt"))
        assertTrue(File(base, "usb").list()!!.none { it.startsWith(".minis-restore-") })
    }

    // MARK: Room for a copy

    @Test fun `the limits are strict for copies and the oldest deletions go first`() {
        val store = newStore("admit")
        fun batchOf(name: String, bytes: Int): String {
            val b = store.createBatch()
            store.moveIn(req(write("adm/$name", "a".repeat(bytes)), rel = name), b)
            clock += 60
            return b
        }
        val oldB = batchOf("old", 400)
        val midB = batchOf("mid", 400)
        val newB = batchOf("new", 100)
        val gb = 1L shl 30
        assertNull(store.admission(50, 0, 1000, gb, 5 * gb, newB))
        assertEquals(3, store.batches().size)
        // Over the per-file limit: refused whatever room there is; 0 is no limit.
        assertNotNull(store.admission(600, 512, 0, 0, 5 * gb, null))
        assertNull(store.admission(600, 0, 0, 0, 5 * gb, null))
        // It would leave less than the reserve free on the device.
        assertEquals("not enough free space on this device", store.admission(100, 0, 0, gb, gb + 99, null))
        assertNull(store.admission(100, 0, 0, gb, gb + 100, null))
        // A dry run says it would fit once the oldest goes, and removes NOTHING.
        assertNull(store.admission(300, 0, 1000, 0, gb, null, dryRun = true))
        assertEquals(3, store.batches().size)
        // For real: the oldest deletion is removed to make room.
        assertNull(store.admission(300, 0, 1000, 0, gb, newB))
        assertNull(store.batch(oldB))
        assertNotNull(store.batch(midB))
        assertNotNull(store.batch(newB))
        // Larger than the whole limit: refused, and nothing is thrown away for it.
        assertNotNull(store.admission(1001, 0, 1000, 0, gb, newB))
        assertEquals(2, store.batches().size)
        // The batch being filled is never removed to make room for its own next file.
        assertEquals("over the Trash's size limit", store.admission(950, 0, 1000, 0, gb, newB))
        assertNotNull(store.batch(newB))
        assertNull(store.batch(midB))
    }

    @Test fun `two copies per volume and the rest wait`() {
        val slots = TrashCopySlots()
        assertTrue(slots.acquire(7, { false }) && slots.acquire(7, { false }) && slots.acquire(8, { false }))
        var thirdStarted = false
        val thirdDone = CountDownLatch(1)
        thread {
            if (slots.acquire(7, { false }, sleepSlice = { Thread.sleep(1) })) thirdStarted = true
            thirdDone.countDown()
        }
        Thread.sleep(40)
        assertFalse(thirdStarted)
        slots.release(7)
        assertTrue(thirdDone.await(2, TimeUnit.SECONDS))
        assertTrue(thirdStarted)
        // A wait can be given up: no slot is held afterwards.
        var polls = 0
        assertFalse(slots.acquire(7, { polls += 1; polls > 3 }, sleepSlice = { Thread.sleep(1) }))
        slots.release(7)
        slots.release(7)
        assertFalse(slots.acquire(7, { true }))
        assertTrue(slots.acquire(7, { false }))
    }

    // MARK: A delete that did not reach the Trash leaves no empty batch

    @Test fun `an unused batch is discarded and one that holds something is not`() {
        val store = newStore("unused")
        val ub = store.createBatch()
        store.markPartial(ub, "stalled")
        assertTrue(store.discardIfUnused(ub))
        assertFalse(exists(store.batchesDir.path + "/$ub"))
        val ub2 = store.createBatch()
        File(store.batchesDir, "$ub2/files/000001.partial").writeText("x")
        assertFalse(store.discardIfUnused(ub2))
        File(store.batchesDir, "$ub2/files/000001.partial").delete()
        store.moveIn(req(write("un/keep.txt", "k"), rel = "keep.txt"), ub2)
        store.markPartial(ub2, "no room")
        assertFalse(store.discardIfUnused(ub2))
        assertEquals(1, store.batch(ub2)!!.entries.size)
        // The launch clean-up removes an unfinished copy AND the batch that held nothing else.
        val ub3 = store.createBatch()
        File(store.batchesDir, "$ub3/files/000001.partial").writeText("half")
        File(store.batchesDir, "$ub2/files/000009.partial").writeText("half")
        assertEquals(2, store.removePartials())
        assertFalse(exists(store.batchesDir.path + "/$ub3"))
        assertEquals(1, store.batch(ub2)!!.entries.size)
    }

    // MARK: The same file deleted by two commands at once is copied once

    @Test fun `the same file deleted twice at once is copied once`() {
        val once = TrashCopyOnce()
        var onceClock = 100.0
        once.uptime = { onceClock }
        val twice = write("usb/twice.txt", "same file")
        assertEquals(TrashCopyOnce.Turn.COPY, once.begin(twice, { false }))
        var secondTurn: TrashCopyOnce.Turn? = null
        val secondDone = CountDownLatch(1)
        thread {
            secondTurn = once.begin(twice, { false }, sleepSlice = { Thread.sleep(1) })
            secondDone.countDown()
        }
        Thread.sleep(30)
        assertNull(secondTurn)
        once.finish(twice, TrashCopyOnce.identity(twice))
        assertTrue(secondDone.await(2, TimeUnit.SECONDS))
        assertEquals(TrashCopyOnce.Turn.ALREADY_COPIED, secondTurn)
        // A different file under that name is copied like any other.
        write("usb/twice.txt", "a different file under the same name")
        assertEquals(TrashCopyOnce.Turn.COPY, once.begin(twice, { false }))
        once.finish(twice, null)
        // A copy that failed leaves no mark: the next one copies.
        assertEquals(TrashCopyOnce.Turn.COPY, once.begin(twice, { false }))
        once.finish(twice, TrashCopyOnce.identity(twice))
        // The mark is forgotten after half a minute.
        onceClock += 31
        assertEquals(TrashCopyOnce.Turn.COPY, once.begin(twice, { false }))
        // Waiting for another's copy can be given up.
        assertEquals(TrashCopyOnce.Turn.GIVEN_UP, once.begin(twice, { true }))
        once.finish(twice, null)
    }

    // MARK: Hard links kept by link2symlink (Android only)

    @Test fun `files link2symlink keeps for a hard link are told apart`() {
        File(base, "l2s").mkdirs()
        val data = write("l2s/.l2s.report.txt0001.0002", "shared data")
        val middle = "$base/l2s/.l2s.report.txt0001"
        Files.createSymbolicLink(Paths.get(middle), Paths.get(data))
        val name = "$base/l2s/report.txt"
        Files.createSymbolicLink(Paths.get(name), Paths.get(middle))
        // The name the guest sees, and proot's own files behind it.
        assertTrue(TrashStore.isLink2Symlink(name))
        assertTrue(TrashStore.isLink2Symlink(middle))
        assertTrue(TrashStore.isLink2Symlink(data))
        // The other spelling proot's source knows.
        val other = "$base/l2s/other.txt"
        Files.createSymbolicLink(Paths.get(other), Paths.get(write("l2s/.proot.l2s.other.txt0001", "o")))
        assertTrue(TrashStore.isLink2Symlink(other))
        // An ordinary file, an ordinary link, and nothing at all are not.
        val plain = write("l2s/plain.txt", "p")
        val link = "$base/l2s/link"
        Files.createSymbolicLink(Paths.get(link), Paths.get(plain))
        assertFalse(TrashStore.isLink2Symlink(plain))
        assertFalse(TrashStore.isLink2Symlink(link))
        assertFalse(TrashStore.isLink2Symlink("$base/l2s/none"))
    }
}
