package com.openminis.app.backup

import android.content.Context
import com.openminis.app.logging.AppLogger
import kotlinx.serialization.Serializable
import kotlinx.serialization.builtins.ListSerializer
import kotlinx.serialization.json.Json
import java.io.File
import java.io.FileOutputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * [T-android-backup-history] Persistent record of backup runs. The Android peer
 * of `src/ios/Agent/Backup/BackupHistory.swift`.
 *
 * ## Why this exists
 *
 * The screen used to show a transient "Backup ready" card: it reflected only
 * the LAST run, held nothing once the user navigated away, and — the part that
 * actually mattered — never said which destinations the package reached. A
 * delivery that failed to one server out of three surfaced as a single red
 * line of text and then vanished, so "did last night's backup actually land on
 * the NAS?" was unanswerable.
 *
 * A record is written when a run starts and updated as it progresses, so an
 * interrupted run still leaves evidence rather than disappearing.
 *
 * ## Storage
 *
 * One JSON file in filesDir (NOT cacheDir — the system may evict the cache, and
 * a history that silently empties itself is worse than none). Records older
 * than [RETENTION_MS] are pruned on load: a heavy week can't push out a record
 * the user still cares about, and an idle month leaves nothing stale behind.
 * Same 30-day window as iOS.
 *
 * Readers only ever see the in-memory list; the file is replaced atomically
 * (temp file + rename, like iOS `.atomic`) on a background writer.
 */
class BackupHistory internal constructor(
    /** `filesDir/backup-history`; a parameter so JVM tests can use a temp dir. */
    private val dir: File,
    /** Where the file is written — off the caller's thread and off the cache lock. */
    private val writer: Executor = WRITER,
    /**
     * [T-android-backup-history-loader] Where the file is READ. A thread of its
     * own, not [writer]: a load must never queue behind a write, which is the
     * one thing that can sit in the disk for seconds.
     */
    private val loader: Executor = LOADER,
    /** [T-android-backup-log-sanitize] Applied once to each record's log on first load. */
    private val sanitize: (List<LogEntry>) -> List<LogEntry> = BackupLogRules::sanitize,
    /**
     * [T-android-backup-history-loader] "Is the caller the UI thread?" — a
     * seam. JVM unit tests have no Looper, and the answer there has to be "no,
     * reading the file on this thread is fine" so they keep their synchronous
     * meaning.
     */
    private val isMainThread: () -> Boolean = IS_UI_THREAD,
) {

    /**
     * Terminal state of a run.
     *
     * [COMPLETED_WITH_ISSUES] is the one that carries its weight: a run that
     * produced a package but couldn't reach a destination, or skipped files at
     * the size cap. Collapsing it into either "succeeded" or "failed" is what
     * made partial delivery invisible before.
     */
    @Serializable
    enum class Status { RUNNING, SUCCEEDED, COMPLETED_WITH_ISSUES, FAILED }

    /** One line of run progress, kept so a finished run can be inspected. */
    @Serializable
    data class LogEntry(
        val at: Long,
        val message: String,
        /** Rendered as a problem (destination failure, skipped file). */
        val isProblem: Boolean = false,
        /**
         * [T-android-backup-progress-log] A live progress line ("Saving to X…
         * 42%") that the NEXT line replaces instead of following — iOS
         * `LogEntry.isTransient`. See [BackupLogRules.append].
         *
         * Defaulted, so records written before this field existed decode with
         * `false` (kotlinx fills a missing key from the default).
         */
        val isTransient: Boolean = false,
    )

    /** Per-destination delivery outcome — the thing the old UI never showed. */
    @Serializable
    data class DestinationOutcome(
        val name: String,
        val succeeded: Boolean,
        val detail: String? = null,
        /**
         * Backend tag (`smb`, `webdav`, `sftp`, `s3`, …) and the folder the
         * package was written to, so a row can say WHERE the backup went
         * rather than only which saved destination was picked. The saved name
         * alone ("HomeLab") does not tell someone opening a months-old record
         * how to find the file by hand.
         *
         * Both optional: records written before these existed decode with null
         * and render exactly as they did before.
         */
        val kind: String? = null,
        val path: String? = null,
    )

    /** A file left out of the package, with the reason. */
    @Serializable
    data class SkippedEntry(
        val path: String,
        val size: Long,
        val reason: String? = null,
    ) {
        val fileName: String get() = path.substringAfterLast('/')
    }

    @Serializable
    data class Record(
        val id: String = UUID.randomUUID().toString(),
        val backupId: String,
        val startedAt: Long,
        val finishedAt: Long? = null,
        val status: Status,
        val categories: List<String> = emptyList(),
        val encrypted: Boolean = false,
        val totalBytes: Long = 0,
        val skippedFiles: Int = 0,
        val skippedEntries: List<SkippedEntry> = emptyList(),
        val packageName: String? = null,
        val destinations: List<DestinationOutcome> = emptyList(),
        val log: List<LogEntry> = emptyList(),
        val errorMessage: String? = null,
    ) {
        val durationMillis: Long? get() = finishedAt?.let { it - startedAt }
        val hasProblems: Boolean
            get() = destinations.any { !it.succeeded } || skippedFiles > 0
    }

    // MARK: - Storage

    private val storeFile: File
        get() = File(dir.apply { mkdirs() }, STORE_NAME)

    /** Guards everything below. Never held across a disk operation. */
    private val lock = Any()

    /**
     * The published history, or null until a load has run. Guarded by [lock].
     */
    private var cache: List<Record>? = null

    /**
     * [T-android-backup-history-atomic] Bumped under [lock] with every change to
     * [cache]; the writer records the version it put on disk, so an older
     * snapshot can never land after a newer one.
     */
    private var version = 0L
    private val writeLock = Any()
    private var writtenVersion = 0L
    private val writeQueued = AtomicBoolean(false)

    /**
     * [T-android-backup-history-loader] Changes that arrived BEFORE the first
     * load finished, in arrival order. Guarded by [lock].
     *
     * They are replayed on top of the records read from disk instead of being
     * applied to the empty pre-load cache — applying them to that would write a
     * list holding only the one changed record and drop the entire history.
     */
    private val pending = ArrayList<(List<Record>) -> List<Record>>()

    /** One load per instance, however many threads ask for it. */
    private val loadScheduled = AtomicBoolean(false)
    private val loadFinished = CountDownLatch(1)

    /** Set while [runLoad] runs, so a re-entrant caller can't queue behind itself. */
    @Volatile
    private var loaderThread: Thread? = null

    /** Test seam: runs at the top of [load], i.e. only when the disk is about to be read. */
    @Volatile
    internal var loadHook: (() -> Unit)? = null

    /** Test seam: runs inside the disk step, under [writeLock] only. */
    @Volatile
    internal var writeHook: (() -> Unit)? = null

    /**
     * [T-android-backup-history-loader] The history as the UI may render it:
     * a StateFlow instead of a call that blocks the caller on the disk. Empty
     * until the first load lands — which is what [loaded] is for.
     */
    private val _recordsFlow = MutableStateFlow<List<Record>>(emptyList())
    val recordsFlow: StateFlow<List<Record>> = _recordsFlow.asStateFlow()

    private val _loaded = MutableStateFlow(false)

    /** False until the file has actually been read; the flow is empty until then. */
    val loaded: StateFlow<Boolean> = _loaded.asStateFlow()

    // [T-android-backup-history-loader] MAIN-THREAD PATH - START
    //
    // Everything between these two markers is reachable from a Compose
    // composition or a click handler. NOTHING here may open the store file:
    // `BackupHistoryLoaderGuardTest` reads this file and fails if it does.

    /**
     * The history, never at the cost of the caller's thread.
     *
     * Off the UI thread this keeps the old meaning: read the file if it has not
     * been read yet, and answer with the real list. ON the UI thread it never
     * touches the disk — it schedules the one load and answers with the
     * snapshot published so far (empty until [loaded] turns true).
     *
     * That distinction is the fix for the reported hang. This used to read,
     * decode, sanitize and possibly rename `records.json` on whatever thread
     * called it — and every UI path called it directly. A run killed mid-write
     * leaves RUNNING records and, once, a truncated file, which is the slow
     * path: parse failure, a `records.json.corrupt-*` rename, then an empty
     * history. On the UI thread that is "the app is not responding".
     */
    fun records(): List<Record> {
        snapshot()?.let { return it }
        if (isMainThread()) {
            ensureLoaded()
            return _recordsFlow.value
        }
        loadNow()
        return snapshot() ?: _recordsFlow.value
    }

    /** The published history, or null before the first load. Cheap, no IO. */
    private fun snapshot(): List<Record>? = synchronized(lock) { cache }

    /**
     * Start the one background load, if it has not run yet. Returns immediately;
     * safe to call from the UI thread on every screen entry.
     */
    fun ensureLoaded() {
        if (snapshot() != null) return
        if (!loadScheduled.compareAndSet(false, true)) return
        runCatching { loader.execute { runLoad() } }.onFailure {
            loadScheduled.set(false)
            AppLogger.error(TAG, "[Backup] history load not scheduled: ${it.message}")
        }
    }

    /**
     * Apply [op] to the loaded history right now. Returns null when the load has
     * not finished — the caller then decides how to wait (off the UI thread) or
     * defer (on it).
     */
    private fun applyNow(op: (List<Record>) -> List<Record>): List<Record>? {
        val next = synchronized(lock) {
            val cur = cache ?: return null
            op(cur).also {
                cache = it
                version++
            }
        }
        _recordsFlow.value = next
        enqueueWrite()
        return next
    }

    /**
     * Queue [op] behind the load and show it immediately on top of whatever is
     * published. The load applies it again to the real records — every op is a
     * function of the list it is given and idempotent (upsert by id, remove by
     * id, rename by name, clear), so the double application is harmless and the
     * published result converges on the loaded list.
     */
    private fun deferUntilLoaded(op: (List<Record>) -> List<Record>) {
        val queued = synchronized(lock) {
            if (cache != null) false else {
                pending.add(op)
                true
            }
        }
        if (!queued) {
            applyNow(op)
            return
        }
        _recordsFlow.value = op(_recordsFlow.value)
        ensureLoaded()
    }

    // [T-android-backup-history-loader] MAIN-THREAD PATH - END

    /**
     * Block until a load has run. Off the UI thread only — the callers are the
     * writer path, `Dispatchers.IO` work and the unit tests.
     */
    private fun loadNow() {
        if (snapshot() != null) return
        if (Thread.currentThread() === loaderThread) {
            runLoad() // re-entrant: never wait for a thread that is this one
            return
        }
        ensureLoaded()
        loadFinished.await(LOAD_TIMEOUT_SECONDS, TimeUnit.SECONDS)
    }

    /**
     * The load: read once, prune, sanitize, reconcile interrupted runs, then
     * replay whatever was queued while the file was being read.
     *
     * Runs on [loader] (or on a caller that is already off the UI thread), and
     * takes [lock] only to publish — never around the file itself, so a reader
     * on the UI thread is never parked behind it.
     */
    private fun runLoad() {
        loaderThread = Thread.currentThread()
        try {
            if (snapshot() != null) return
            val (raw, onDisk) = load()
            val cutoff = System.currentTimeMillis() - RETENTION_MS
            val kept = onDisk.filter { it.startedAt >= cutoff }.sortedByDescending { it.startedAt }
            val cleaned = clean(kept)
            if (cleaned !== kept && raw != null) keepBackup(raw)
            // A record still RUNNING in the file was left by a process that is
            // no longer running: this instance has not written anything yet.
            // Reconciled here, on the load, rather than from `get()` on the
            // caller's (UI) thread as before.
            val reconciled = reconcileInterrupted(cleaned)
            // Anything the load changed — a sanitized log, an expired record, a
            // reconciled run, a change that was queued behind it — has to reach
            // the file, or the next launch reads the old one and cleans again.
            val cleanedChanged = cleaned !== kept || kept.size != onDisk.size
            val reconciledChanged = reconciled !== cleaned
            var needsWrite = cleanedChanged || reconciledChanged

            val result = synchronized(lock) {
                needsWrite = needsWrite || pending.isNotEmpty()
                pending.fold(reconciled) { acc, op -> op(acc) }.also {
                    pending.clear()
                    cache = it
                    if (needsWrite) version++
                }
            }
            _recordsFlow.value = result
            _loaded.value = true
            if (needsWrite) enqueueWrite()
        } catch (t: Throwable) {
            // Unreachable in practice: load() already answers "no history" for
            // every failure it can see. Never leave the cache null forever --
            // that would park every later reader and defer every later write.
            AppLogger.error(TAG, "[Backup] history load failed: ${t.message}")
            synchronized(lock) { if (cache == null) cache = emptyList() }
            _recordsFlow.value = synchronized(lock) { cache ?: emptyList() }
            _loaded.value = true
        } finally {
            loaderThread = null
            loadFinished.countDown()
        }
    }

    /**
     * [T-android-backup-log-sanitize] Records written before progress lines
     * replaced each other can hold tens of thousands of log lines (16,827 in
     * the KILO repro), and the detail screen froze on them for as long as the
     * record was kept. Only `log` changes. Returns [records] itself when
     * nothing changed — or when cleaning failed, which must never cost the
     * history.
     */
    private fun clean(records: List<Record>): List<Record> = runCatching {
        var changed = false
        val out = records.map { r ->
            val log = sanitize(r.log)
            if (log == r.log) r else { changed = true; r.copy(log = log) }
        }
        if (changed) out else records
    }.getOrElse {
        AppLogger.error(TAG, "[Backup] history log cleanup failed, kept as is: ${it.message}")
        records
    }

    /**
     * The file as it was before cleanup, as `records.json.bak` (the latest
     * only). Queued on [writer] ahead of the rewrite, so it lands first.
     */
    private fun keepBackup(raw: String) {
        runCatching {
            writer.execute {
                runCatching {
                    val tmp = File(dir, "$STORE_NAME.bak.tmp")
                    tmp.writeText(raw)
                    Files.move(
                        tmp.toPath(), File(dir, "$STORE_NAME.bak").toPath(),
                        StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING,
                    )
                    AppLogger.info(TAG, "[Backup] history log cleaned; original kept as $STORE_NAME.bak")
                }.onFailure { AppLogger.error(TAG, "[Backup] history .bak write failed: ${it.message}") }
            }
        }.onFailure { AppLogger.error(TAG, "[Backup] history .bak not scheduled: ${it.message}") }
    }

    /**
     * Read the file once. A file that does not decode — truncated by a write
     * the process did not survive, say — is renamed aside rather than
     * silently treated as "no history", so what it held can still be looked
     * at; the history then starts empty.
     */
    private fun load(): Pair<String?, List<Record>> {
        runCatching { loadHook?.invoke() }
        val f = storeFile
        if (!f.exists()) return null to emptyList()
        val text = runCatching { f.readText() }.getOrElse {
            AppLogger.error(TAG, "[Backup] history read failed: ${it.message}")
            return null to emptyList()
        }
        return text to runCatching { JSON.decodeFromString(RECORD_LIST, text) }.getOrElse { e ->
            val aside = File(dir, "$STORE_NAME.corrupt-${System.currentTimeMillis()}")
            val moved = f.renameTo(aside)
            AppLogger.error(
                TAG,
                "[Backup] history file does not decode (${e.javaClass.simpleName}, ${text.length} chars); " +
                    "kept as ${aside.name} (moved=$moved), starting empty",
            )
            emptyList()
        }
    }

    /**
     * Swap the cache and queue the write. No disk work happens here — that was
     * the other half of the problem: serializing and writing used to happen
     * under the lock every reader took.
     */
    private fun persist(list: List<Record>) {
        synchronized(lock) {
            cache = list
            version++
        }
        _recordsFlow.value = list
        enqueueWrite()
    }

    /** Queue one coalesced write on [writer]. Never blocks the caller. */
    private fun enqueueWrite() {
        if (writeQueued.compareAndSet(false, true)) {
            runCatching { writer.execute { writeLatest() } }.onFailure {
                writeQueued.set(false)
                AppLogger.error(TAG, "[Backup] history write not scheduled: ${it.message}")
            }
        }
    }

    /**
     * Write whatever the cache holds NOW, if it is newer than the file: to a
     * temp file in the same directory, synced, then renamed over the store,
     * so a reader — or the next launch after a crash — sees the old file or
     * the new one, never half of one. A failure is logged only: history is a
     * convenience and must never fail a backup.
     */
    private fun writeLatest() = synchronized(writeLock) {
        // Cleared before the snapshot is taken: a change after this point
        // queues another pass, so it cannot be missed.
        writeQueued.set(false)
        val (snapshot, v) = synchronized(lock) { cache to version }
        if (snapshot == null || v <= writtenVersion) return@synchronized
        runCatching {
            writeHook?.invoke()
            val bytes = JSON.encodeToString(RECORD_LIST, snapshot).toByteArray(Charsets.UTF_8)
            val tmp = File(dir.apply { mkdirs() }, "$STORE_NAME.tmp")
            FileOutputStream(tmp).use { out ->
                out.write(bytes)
                out.fd.sync()
            }
            Files.move(
                tmp.toPath(), storeFile.toPath(),
                StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING,
            )
            writtenVersion = v
        }.onFailure { AppLogger.error(TAG, "[Backup] history write failed: ${it.message}") }
    }

    /** Load (if needed) and write the latest state now, on the calling thread (tests). */
    internal fun flushWrites() {
        if (snapshot() == null) loadNow()
        writeLatest()
    }

    // MARK: - Mutation

    /**
     * [T-android-backup-history-loader] Apply a change to the history.
     *
     * The read-modify-write is atomic under [lock], so concurrent writers cannot
     * lose each other's records. When the file has not been read yet the change
     * is NOT applied to the empty pre-load cache — that is the data-loss trap
     * this whole rework had to avoid: `upsert` would have persisted a list
     * holding one record and `remove` an empty one, overwriting the history.
     * Off the UI thread the load is done first; on it, the change waits.
     */
    private fun mutate(op: (List<Record>) -> List<Record>) {
        if (applyNow(op) != null) return
        if (isMainThread()) {
            deferUntilLoaded(op)
            return
        }
        loadNow()
        if (applyNow(op) != null) return
        // The load could not produce a history at all: keep the change queued
        // rather than writing a list built on nothing.
        deferUntilLoaded(op)
    }

    /** Insert a record, or replace the one carrying the same id. */
    fun upsert(record: Record) = mutate { cur ->
        val list = cur.toMutableList()
        val i = list.indexOfFirst { it.id == record.id }
        if (i >= 0) list[i] = record else list.add(0, record)
        list.sortedByDescending { it.startedAt }
    }

    fun remove(id: String) = mutate { cur -> cur.filterNot { it.id == id } }

    /**
     * [T-android-backup-dest-edit] Follow a destination rename into the
     * records. An outcome is matched back to its destination BY NAME — the
     * "open destination" link and "delete with files" both look it up that way
     * — so without this every record written before the rename would report
     * the destination as removed while it is still configured under a new name.
     */
    fun renameDestination(from: String, to: String) = mutate { cur ->
        if (cur.none { r -> r.destinations.any { it.name == from } }) cur
        else cur.map { r ->
            if (r.destinations.none { it.name == from }) r
            else r.copy(destinations = r.destinations.map { if (it.name == from) it.copy(name = to) else it })
        }
    }

    fun clear() = mutate { emptyList() }

    /**
     * Mark any record still flagged RUNNING as failed. Pure: called by the load,
     * on whatever thread it runs on, and returns [records] itself when there is
     * nothing to reconcile.
     *
     * A run that was killed — process death, a crash, the user swiping the app
     * away — leaves its record RUNNING forever, which would render as a
     * perpetual spinner in the list. This used to be called from
     * `get()` on the caller's thread — the UI thread — which was one of the
     * paths that made opening the backup screen read the whole file.
     */
    private fun reconcileInterrupted(records: List<Record>): List<Record> {
        if (records.none { it.status == Status.RUNNING }) return records
        return records.map {
            if (it.status != Status.RUNNING) it
            else it.copy(
                status = Status.FAILED,
                finishedAt = it.finishedAt ?: System.currentTimeMillis(),
                errorMessage = it.errorMessage ?: INTERRUPTED_MARKER,
            )
        }
    }

    companion object {
        private const val TAG = "Backup"

        /** 30 days, matching iOS `BackupHistory.retention`. */
        const val RETENTION_MS: Long = 30L * 24 * 60 * 60 * 1000

        /**
         * Recorded as the error for a run that never reported a terminal state.
         * Not localized on purpose: it is a stored marker, and the UI maps it to
         * a translated string at render time.
         */
        const val INTERRUPTED_MARKER = "interrupted"

        private const val STORE_NAME = "records.json"

        /** One writer thread for the process: writes are coalesced, never parallel. */
        private val WRITER: Executor = Executors.newSingleThreadExecutor { r ->
            Thread(r, "BackupHistoryWriter").apply { isDaemon = true }
        }

        /**
         * [T-android-backup-history-loader] One reader thread for the process.
         * Separate from [WRITER] on purpose: the load happens behind a
         * "reader never waits for the disk" guarantee, which only holds if the
         * read cannot be stuck behind a write.
         */
        private val LOADER: Executor = Executors.newSingleThreadExecutor { r ->
            Thread(r, "BackupHistoryLoader").apply { isDaemon = true }
        }

        /** A stuck load must not park a `Dispatchers.IO` caller forever. */
        private const val LOAD_TIMEOUT_SECONDS = 30L

        /**
         * The real answer to "is this the UI thread?".
         *
         * `Looper.getMainLooper()` throws or answers null under a plain JVM
         * test; both are read as "not the UI thread", which keeps `records()`
         * synchronous there. Deliberately NOT `myLooper() === getMainLooper()`:
         * with both null (the test case) that is `true`, which would make the
         * tests take the deferred path.
         */
        private val IS_UI_THREAD: () -> Boolean = {
            val main = runCatching { android.os.Looper.getMainLooper() }.getOrNull()
            main != null && runCatching { android.os.Looper.myLooper() === main }.getOrDefault(false)
        }

        private val JSON = Json { ignoreUnknownKeys = true; encodeDefaults = true }
        private val RECORD_LIST = ListSerializer(Record.serializer())

        @Volatile
        private var instance: BackupHistory? = null

        fun get(context: Context): BackupHistory =
            instance ?: synchronized(this) {
                instance ?: BackupHistory(File(context.applicationContext.filesDir, "backup-history"))
                    .also {
                        // [T-android-backup-history-loader] Warming the history
                        // now only QUEUES the read. This used to be
                        // `reconcileInterrupted()` -> `records()` -> readText +
                        // decode, on whichever thread first touched the history
                        // — the UI thread, on the backup screen and on the
                        // history detail screen.
                        it.ensureLoaded()
                        instance = it
                    }
            }
    }
}
