package com.openminis.app.backup

import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * [T-android-backup-history-loader] `records()` used to read `records.json` on
 * WHATEVER thread called it, and every UI path called it directly: the backup
 * page's `refreshHistory()` (from a `LaunchedEffect` and from an `ON_RESUME`
 * observer), the history detail screen's `remember { records().firstOrNull }`,
 * `BackupRunController.start()`, and `BackupHistory.get()` itself via
 * `reconcileInterrupted()`.
 *
 * That is the reported "the app stops responding". The worst case is the one
 * the KILO repro actually produced: a run killed mid-write leaves RUNNING
 * records, and a file truncated by a write the process did not survive leaves
 * `records.json` undecodable — so the next launch takes the SLOW path (parse
 * failure, `records.json.corrupt-*` rename, then an empty history) with the UI
 * thread waiting on all of it. The lock path refuted in the earlier blackhole
 * experiment runs on the delivery thread and cannot produce an ANR; this one
 * can.
 *
 * So: on the UI thread `records()` must never touch the disk, and every write
 * that arrives before the load finishes must be applied ON TOP OF the loaded
 * records — not on top of an empty cache, which is the data-loss trap this
 * rework could have introduced.
 */
class BackupHistoryLoaderTest {

    @get:Rule val tmp = TemporaryFolder()

    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val listSer = ListSerializer(BackupHistory.Record.serializer())

    private fun record(i: Int, status: BackupHistory.Status = BackupHistory.Status.SUCCEEDED) =
        BackupHistory.Record(
            id = "r$i",
            backupId = "b$i",
            startedAt = System.currentTimeMillis() - i,
            status = status,
            log = listOf(BackupHistory.LogEntry(0L, "line $i")),
        )

    /** Runs nothing until the test says so — the load is a step we can inspect. */
    private class ManualExecutor : Executor {
        private val queued = ArrayDeque<Runnable>()
        override fun execute(command: Runnable) {
            synchronized(queued) { queued.addLast(command) }
        }

        fun pendingCount(): Int = synchronized(queued) { queued.size }

        fun runAll() {
            while (true) {
                val next = synchronized(queued) { queued.removeFirstOrNull() } ?: return
                next.run()
            }
        }
    }

    private fun seed(dir: File, vararg records: BackupHistory.Record) {
        File(dir, "records.json").writeText(json.encodeToString(listSer, records.toList()))
    }

    private fun onDisk(dir: File): List<BackupHistory.Record> =
        json.decodeFromString(listSer, File(dir, "records.json").readText())

    private fun uiThreadHistory(
        dir: File,
        loader: ManualExecutor,
        reads: AtomicInteger = AtomicInteger(),
    ): BackupHistory = BackupHistory(
        dir = dir,
        writer = Executors.newSingleThreadExecutor(),
        loader = loader,
        isMainThread = { true },
    ).also { it.loadHook = { reads.incrementAndGet() } }

    // -- 1. The UI thread never reads the file ---------------------------------

    @Test
    fun `records() on the UI thread answers the published snapshot and reads no disk`() {
        val dir = tmp.newFolder("backup-history")
        seed(dir, record(1), record(2))
        val loader = ManualExecutor()
        val reads = AtomicInteger()
        val h = uiThreadHistory(dir, loader, reads)

        // Before the load lands: empty, "not loaded", and NOT ONE byte read.
        assertEquals(emptyList<BackupHistory.Record>(), h.records())
        assertFalse(h.loaded.value)
        assertEquals("records() must not read the store on the UI thread", 0, reads.get())
        assertEquals("exactly one load scheduled", 1, loader.pendingCount())

        // Repeated calls neither re-read nor re-schedule.
        h.records()
        h.ensureLoaded()
        assertEquals(0, reads.get())
        assertEquals(1, loader.pendingCount())

        // The load runs off the UI thread and publishes.
        loader.runAll()
        assertTrue(h.loaded.value)
        assertEquals(listOf("r1", "r2"), h.recordsFlow.value.map { it.id })
        assertEquals(listOf("r1", "r2"), h.records().map { it.id })
        assertEquals("the loaded snapshot is cached, not re-read", 1, reads.get())
    }

    @Test
    fun `off the UI thread records() keeps the synchronous meaning`() {
        val dir = tmp.newFolder("backup-history")
        seed(dir, record(1))
        val reads = AtomicInteger()
        val h = BackupHistory(
            dir = dir,
            writer = Executors.newSingleThreadExecutor(),
            loader = Executor { it.run() },
            isMainThread = { false },
        )
        h.loadHook = { reads.incrementAndGet() }
        // Called from a worker thread: the caller gets the real list, and the
        // load is finished by the time it returns.
        assertEquals(listOf("r1"), h.records().map { it.id })
        assertTrue(h.loaded.value)
        assertEquals(1, reads.get())
    }

    // -- 2. A write that beats the load must not wipe the history --------------

    @Test
    fun `an upsert before the load finishes keeps the records already on disk`() {
        val dir = tmp.newFolder("backup-history")
        seed(dir, record(1), record(2))
        val loader = ManualExecutor()
        val h = uiThreadHistory(dir, loader)

        h.upsert(record(9)) // UI thread, history not read yet
        assertFalse(h.loaded.value)

        loader.runAll()
        h.flushWrites()

        assertEquals(
            "old and new must both survive",
            setOf("r1", "r2", "r9"),
            h.records().map { it.id }.toSet(),
        )
        assertEquals(
            "and the file must still hold them",
            setOf("r1", "r2", "r9"),
            onDisk(dir).map { it.id }.toSet(),
        )
    }

    @Test
    fun `a remove before the load finishes does not write an empty history`() {
        val dir = tmp.newFolder("backup-history")
        seed(dir, record(1), record(2))
        val loader = ManualExecutor()
        val h = uiThreadHistory(dir, loader)

        h.remove("r1") // UI thread, history not read yet
        loader.runAll()
        h.flushWrites()

        assertEquals("only the removed record goes", listOf("r2"), h.records().map { it.id })
        assertEquals(listOf("r2"), onDisk(dir).map { it.id })
    }

    @Test
    fun `a deferred remove of an absent id still keeps the other records`() {
        val dir = tmp.newFolder("backup-history")
        seed(dir, record(1), record(2))
        val loader = ManualExecutor()
        val h = uiThreadHistory(dir, loader)

        h.remove("nope")
        loader.runAll()
        h.flushWrites()

        assertEquals(setOf("r1", "r2"), onDisk(dir).map { it.id }.toSet())
    }

    @Test
    fun `changes queued before the load are applied in arrival order`() {
        val dir = tmp.newFolder("backup-history")
        seed(dir, record(1))
        val loader = ManualExecutor()
        val h = uiThreadHistory(dir, loader)

        // Same id twice: the later one must win. Back to back with a remove of
        // an on-disk record, so ordering cannot be satisfied by accident.
        h.upsert(record(5).copy(status = BackupHistory.Status.RUNNING))
        h.upsert(record(5).copy(status = BackupHistory.Status.SUCCEEDED))
        h.remove("r1")
        loader.runAll()
        h.flushWrites()

        val disk = onDisk(dir)
        assertEquals(1, disk.size)
        assertEquals("r5", disk.single().id)
        assertEquals(BackupHistory.Status.SUCCEEDED, disk.single().status)
    }

    // -- 3. Interrupted runs are reconciled by the load, not by the caller -----

    @Test
    fun `a RUNNING record left by a killed process is reconciled inside the load`() {
        val dir = tmp.newFolder("backup-history")
        seed(dir, record(1, BackupHistory.Status.RUNNING))
        val loader = ManualExecutor()
        val reads = AtomicInteger()
        val h = uiThreadHistory(dir, loader, reads)

        // Touching the history — what `BackupHistory.get()` does from the UI
        // thread — neither reads the file nor reconciles anything on this side.
        assertEquals(emptyList<BackupHistory.Record>(), h.records())
        assertEquals(0, reads.get())

        loader.runAll()
        val only = h.records().single()
        assertEquals(BackupHistory.Status.FAILED, only.status)
        assertEquals(BackupHistory.INTERRUPTED_MARKER, only.errorMessage)
        // The reconciled state reaches the file too, so the next launch does not
        // reconcile (or clean) the same record again.
        h.flushWrites()
        assertEquals(BackupHistory.Status.FAILED, onDisk(dir).single().status)
    }

    @Test
    fun `a record written by this process is not reconciled away by the load`() {
        val dir = tmp.newFolder("backup-history")
        // Cold start: a run begins immediately, before the load has landed.
        val loader = ManualExecutor()
        val h = uiThreadHistory(dir, loader)
        val running = record(7, BackupHistory.Status.RUNNING)
        h.upsert(running)

        loader.runAll()

        // The load's reconciliation applies to what was READ, not to what this
        // process just wrote: otherwise starting a backup would flip its own
        // record to FAILED the moment the file finished loading.
        assertEquals(BackupHistory.Status.RUNNING, h.records().single().status)
    }

    // -- 4. Loading is idempotent and never loses a concurrent writer ----------

    @Test
    fun `a writer waiting on the load does not race the load into a second read`() {
        val dir = tmp.newFolder("backup-history")
        seed(dir, record(1))
        val gate = CountDownLatch(1)
        val loaded = CountDownLatch(1)
        val reads = AtomicInteger()
        val h = BackupHistory(
            dir = dir,
            writer = Executors.newSingleThreadExecutor(),
            loader = Executors.newSingleThreadExecutor(),
        )
        h.loadHook = {
            reads.incrementAndGet()
            gate.await(10, TimeUnit.SECONDS)
        }
        h.ensureLoaded() // the UI thread asks first; the read is now in flight

        Thread {
            h.upsert(record(2)) // background writer: must wait, not read again
            loaded.countDown()
        }.apply { start() }

        gate.countDown() // let the one load finish
        assertTrue("writer returned", loaded.await(10, TimeUnit.SECONDS))
        assertEquals("exactly one read of the store", 1, reads.get())
        assertEquals(setOf("r1", "r2"), h.records().map { it.id }.toSet())
    }

    @Test
    fun `a missing store still reports loaded, with no records`() {
        val dir = tmp.newFolder("backup-history")
        val loader = ManualExecutor()
        val h = uiThreadHistory(dir, loader)
        assertEquals(emptyList<BackupHistory.Record>(), h.records()) // warms the load
        assertFalse(h.loaded.value)
        loader.runAll()
        assertTrue(h.loaded.value)
        assertEquals(emptyList<BackupHistory.Record>(), h.records())
        assertNull(dir.listFiles()?.firstOrNull { it.name == "records.json" })
    }
}
