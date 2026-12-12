package com.openminis.app.fileguard

import android.content.Context
import android.content.SharedPreferences
import com.openminis.app.logging.AppLogger
import java.io.File
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit

// [FEAT-261121-07] The Trash, wired into the app: settings, where a folder is
// now (to put a file back), and when the clean-up runs. A port of iOS
// TrashRuntime.swift (FEAT-261116-11).
//
// The store (TrashStore) does the file work; FileGuardCenter decides when a
// delete is handed over. This file is the part that knows the app.
//
// Not ported: the placeholder check (Android has no files whose data is
// elsewhere) and the debug switches that fake another volume (a phone has
// one: shared storage). [FEAT-261121-08] added what phase 2 had left out:
// the progress of a long copy with Cancel, and telling the rest of the app
// that a file is back.

/** Settings > File Trash. Keys and defaults are iOS's (TrashSettings). They
 *  live in the delete guard's preferences, so one listener sees them all. */
object TrashSettings {
    const val KEY_ENABLED = "files.trash.enabled"
    const val KEY_RETENTION_DAYS = "files.trash.retentionDays"
    const val KEY_MAX_TOTAL_MB = "files.trash.maxTotalMB"
    const val KEY_MAX_ITEM_MB = "files.trash.maxItemMB"

    /** The user tapped "Don't Suggest Trash Again" in the dialog. */
    const val KEY_HIDE_SUGGESTION = "files.trash.hideSuggestion"

    const val ENABLED_DEFAULT = false
    const val RETENTION_DAYS_DEFAULT = 7
    const val MAX_TOTAL_MB_DEFAULT = 2048

    /** For files that have to be COPIED in from another volume. A move
     *  within the volume takes no extra space and has no limit. */
    const val MAX_ITEM_MB_DEFAULT = 512

    /** Kept free on the device when copying into the Trash. */
    const val RESERVE_BYTES = 1024L * 1024 * 1024

    val KEYS = setOf(KEY_ENABLED, KEY_RETENTION_DAYS, KEY_MAX_TOTAL_MB, KEY_MAX_ITEM_MB, KEY_HIDE_SUGGESTION)

    /** The dialog may offer to turn the Trash on. */
    fun suggest(prefs: SharedPreferences): Boolean = !prefs.getBoolean(KEY_HIDE_SUGGESTION, false)

    fun isEnabled(prefs: SharedPreferences): Boolean = prefs.getBoolean(KEY_ENABLED, ENABLED_DEFAULT)
    fun retentionDays(prefs: SharedPreferences): Int = maxOf(1, prefs.getInt(KEY_RETENTION_DAYS, RETENTION_DAYS_DEFAULT))

    /** 0 = no limit. */
    fun maxTotalBytes(prefs: SharedPreferences): Long =
        maxOf(prefs.getInt(KEY_MAX_TOTAL_MB, MAX_TOTAL_MB_DEFAULT), 0).toLong() * 1024 * 1024

    /** 0 = no limit. */
    fun maxItemBytes(prefs: SharedPreferences): Long =
        maxOf(prefs.getInt(KEY_MAX_ITEM_MB, MAX_ITEM_MB_DEFAULT), 0).toLong() * 1024 * 1024
}

/** A copy into the Trash that is taking a while, for the progress card. */
data class TrashCopyProgress(
    /** The batch token (one per command and folder). */
    val id: String,
    val folder: String,
    val filesDone: Int,
    val bytesDone: Long,
    /** The file being copied now. */
    val currentName: String,
    val currentBytes: Long,
    val currentSize: Long,
)

/** What one restore did, for the list and the `trash` command. */
class TrashRestoreReport(
    val guestPath: String,
    val restoredGuestPath: String?,
    val renamed: Boolean,
    /** null = restored. */
    val error: String?,
)

/** The limits a copy is held to; read from the settings for every file. */
class TrashLimits(val itemBytes: Long, val totalBytes: Long, val reserveBytes: Long, val retentionDays: Int)

class TrashRuntime(
    val store: TrashStore,
    private val limits: () -> TrashLimits,
    /** The table of folders, to find where a root is today. */
    private val configuration: () -> FileGuardConfiguration,
    /** Free bytes on the Trash's volume. */
    private val freeSpace: () -> Long,
    private val log: (String) -> Unit = {},
    private val scheduler: ScheduledExecutorService? = null,
    /** Files are back in these folders ("skills", "workspace:<sid>", ...):
     *  what the rest of the app has to learn. Called once per restore. */
    private val afterRestore: (Set<String>) -> Unit = {},
) {
    private val lock = Any()

    private class Token(val batch: String, var touched: Long)

    /** One batch per command and folder (FileGuardTrashItem.token). */
    private val batchOfToken = HashMap<String, Token>()
    private var lastSweep = 0L
    private val slots = TrashCopySlots()

    /** Commits in hand per batch: a batch is only discarded as unused when
     *  nobody is filling it. */
    private val busyBatches = HashMap<String, Int>()
    private val once = TrashCopyOnce()
    private var freeCache: Triple<Long, Long, Long>? = null // bytes, at (ms), copied since

    private val cancelledTokens = HashSet<String>()

    private class Progress(var state: TrashCopyProgress, val startedAt: Long)

    private val progress = HashMap<String, Progress>()

    /** Called on any thread when the copy to show may have changed. Only
     *  copies that have been running for more than 1.5 s are shown. */
    @Volatile var onProgressChange: (() -> Unit)? = null

    /** Device tests only (DEV_TOOLS): sleep this long at each progress
     *  report, so a copy is slow enough to watch and cancel. */
    @Volatile var debugThrottleMs = 0

    var clock: () -> Long = { System.currentTimeMillis() }

    /** Test seam: treat this host path as lying on another volume than the
     *  Trash (the build machine has one volume). */
    internal var onAnotherVolume: (String) -> Boolean = { false }

    // MARK: A delete handed over (the thread that serves the asking proot)

    fun commit(item: FileGuardTrashItem): FileGuardTrashOutcome {
        val batch = batchFor(item.token, enter = true) ?: return FileGuardTrashOutcome.Failed
        val outcome = try {
            commit(item, batch)
        } catch (t: Throwable) {
            log("not kept (${t.javaClass.simpleName}: ${t.message}): ${item.guestPath}")
            FileGuardTrashOutcome.Failed
        }
        // Nothing of this delete reached the Trash and nothing else is in the
        // batch: leave no empty directory behind.
        var retry = false
        synchronized(lock) {
            busyBatches[batch] = maxOf((busyBatches[batch] ?: 1) - 1, 0)
            val kept = outcome is FileGuardTrashOutcome.Moved || outcome is FileGuardTrashOutcome.Copied ||
                outcome == FileGuardTrashOutcome.Recorded
            if (!kept && busyBatches[batch] == 0) retry = !discardLocked(batch, item.token)
        }
        if (retry) {
            // A copy that was given up may still be letting go of its
            // ".partial" (the helper thread removes it as soon as it can):
            // look again for a moment, and once more later for a helper that
            // is stuck in a read.
            for (i in 0 until 10) {
                Thread.sleep(20)
                val gone = synchronized(lock) { (busyBatches[batch] ?: 0) != 0 || discardLocked(batch, item.token) }
                if (gone) return outcome
            }
            scheduler?.schedule({
                synchronized(lock) { if ((busyBatches[batch] ?: 0) == 0) discardLocked(batch, item.token) }
            }, 3, TimeUnit.SECONDS)
        }
        return outcome
    }

    private fun discardLocked(batch: String, token: String): Boolean {
        if (!store.discardIfUnused(batch)) return false
        busyBatches.remove(batch)
        if (batchOfToken[token]?.batch == batch) batchOfToken.remove(token)
        return true
    }

    private fun request(item: FileGuardTrashItem) = TrashMoveRequest(
        op = when (item.operation) {
            FileGuardOperation.UNLINK -> "unlink"
            FileGuardOperation.RMDIR -> "rmdir"
            FileGuardOperation.REPLACE -> "replace"
        },
        guestPath = item.guestPath, hostPath = item.hostPath, root = item.root.toString(), rel = item.relativePath,
        isDirectory = item.isDirectory, initiator = describe(item.initiator), command = item.command,
    )

    private fun commit(item: FileGuardTrashItem, batch: String): FileGuardTrashOutcome {
        val request = request(item)
        if (item.isDirectory) {
            store.recordDirectory(request, batch)
            return FileGuardTrashOutcome.Recorded
        }
        val source = TrashFs.lstat(item.hostPath) ?: return FileGuardTrashOutcome.Gone
        // A file link2symlink keeps for a hard link is not the Trash's to move.
        if (TrashStore.isLink2Symlink(item.hostPath)) {
            log("not kept (a hard link kept by link2symlink): ${item.guestPath}")
            store.markPartial(batch, "a hard-linked file")
            return FileGuardTrashOutcome.Failed
        }
        // Another volume? Known beforehand from the device numbers (to spare
        // a rename that must fail); the rename's own answer is the one that counts.
        if (!crossVolume(item.hostPath, source)) {
            try {
                store.moveIn(request, batch)
                sweepIfDue()
                return FileGuardTrashOutcome.Moved(batch)
            } catch (_: TrashError.Changed) {
                return FileGuardTrashOutcome.Gone
            } catch (_: TrashError.CannotMove) {
                // EXDEV / EPERM / ENOTSUP / EACCES: it has to be copied.
            } catch (e: TrashError) {
                log("not kept (${e.message}): ${item.guestPath}")
                return FileGuardTrashOutcome.Failed
            }
        }
        return copyIn(item, request, batch, source)
    }

    // MARK: Copying in from another volume

    private fun crossVolume(hostPath: String, source: TrashStat): Boolean {
        if (onAnotherVolume(hostPath)) return true
        store.batchesDir.mkdirs()
        val trashDev = TrashFs.lstat(store.batchesDir.path)?.dev ?: return false
        return trashDev != source.dev
    }

    /**
     * Whether the Trash could take this file now: it is not a hard link
     * kept by link2symlink and, when it has to be copied, it is not over
     * the per-file limit, fits under the size limit (after removing the
     * oldest deletions if need be) and leaves the reserve free on the
     * device. A plain file on the Trash's own volume always fits: a move
     * takes no space.
     */
    fun canTake(item: FileGuardTrashItem): Boolean {
        val source = TrashFs.lstat(item.hostPath) ?: return true // gone: nothing to refuse
        if (TrashStore.isLink2Symlink(item.hostPath)) return false
        if (!crossVolume(item.hostPath, source)) return true
        return refusal(source, keeping = null, dryRun = true) == null
    }

    /** null when the copy may go ahead, else why not. */
    private fun refusal(source: TrashStat, keeping: String?, dryRun: Boolean = false): String? {
        val l = limits()
        return store.admission(source.size, l.itemBytes, l.totalBytes, l.reserveBytes, freeBytes(), keeping, dryRun)
    }

    /** Free space on the Trash's volume, asked at most every 5 seconds or
     *  every 256 MB copied. */
    private fun freeBytes(): Long {
        val now = clock()
        synchronized(lock) {
            val c = freeCache
            if (c != null && now - c.second < 5000 && c.third < 256L * 1024 * 1024) return c.first - c.third
        }
        val bytes = freeSpace()
        synchronized(lock) { freeCache = Triple(bytes, now, 0L) }
        return bytes
    }

    private fun copyIn(item: FileGuardTrashItem, request: TrashMoveRequest, batch: String, source: TrashStat): FileGuardTrashOutcome {
        refusal(source, keeping = batch)?.let { why ->
            log("not kept ($why): ${item.guestPath}")
            store.markPartial(batch, why)
            return FileGuardTrashOutcome.Failed
        }
        val token = item.token
        val isCancelled = { synchronized(lock) { token in cancelledTokens } }
        // Cancelled earlier in this command: its later files are not copied.
        if (isCancelled()) return FileGuardTrashOutcome.Cancelled
        val giveUp = { item.shouldAbort() || isCancelled() }
        fun givenUp() = if (item.shouldAbort()) FileGuardTrashOutcome.Interrupted else FileGuardTrashOutcome.Cancelled
        // Somebody else deleting the very same file right now? Then one copy
        // is enough.
        when (once.begin(item.hostPath, giveUp = giveUp)) {
            TrashCopyOnce.Turn.GIVEN_UP -> return givenUp()
            TrashCopyOnce.Turn.ALREADY_COPIED -> return FileGuardTrashOutcome.Gone
            TrashCopyOnce.Turn.COPY -> Unit
        }
        var copiedIdentity: TrashCopyOnce.Identity? = null
        try {
            // At most two copies per source volume at a time; the others
            // wait here, and a wait ends at once when the command is stopped
            // or the user cancels.
            if (!slots.acquire(source.dev, giveUp = giveUp)) return givenUp()
            beginFile(token, guestDirectory(item.root.toString()) ?: item.root.toString(), File(item.guestPath).name, source.size)
            try {
                // The caller watches the copy in slices: short ones first, so
                // a small file costs milliseconds (an `rm -rf` of a folder of
                // small files is one copy per file), then the usual tenth of
                // a second for a large one.
                var slices = 0
                val control = TrashCopyControl(
                    isCancelled = isCancelled,
                    shouldAbort = item.shouldAbort,
                    onProgress = { bytes -> reportBytes(token, bytes) },
                    sleepSlice = { Thread.sleep(if (slices++ < 50) 2 else 100) },
                )
                val entry = store.copyIn(request, batch, control)
                copiedIdentity = TrashCopyOnce.identity(item.hostPath)
                endFile(token, entry.size)
                synchronized(lock) { freeCache = freeCache?.let { Triple(it.first, it.second, it.third + entry.size) } }
                log("copied in ${item.guestPath} (${entry.size} bytes, ${entry.copyMs ?: 0} ms)")
                sweepIfDue()
                return FileGuardTrashOutcome.Copied(batch)
            } catch (_: TrashError.Cancelled) {
                store.markPartial(batch, "cancelled")
                finishProgress(token)
                log("copy cancelled by the user: ${item.guestPath}")
                return FileGuardTrashOutcome.Cancelled
            } catch (_: TrashError.Interrupted) {
                store.markPartial(batch, "stopped")
                finishProgress(token)
                return FileGuardTrashOutcome.Interrupted
            } catch (_: TrashError.Changed) {
                finishProgress(token)
                if (TrashFs.lstat(item.hostPath) == null) return FileGuardTrashOutcome.Gone
                store.markPartial(batch, "the file kept changing")
                return FileGuardTrashOutcome.Failed
            } catch (e: TrashError) {
                store.markPartial(batch, e.message ?: "copy failed")
                finishProgress(token)
                log("copy failed (${e.message}): ${item.guestPath}")
                return FileGuardTrashOutcome.Failed
            } finally {
                slots.release(source.dev)
            }
        } finally {
            once.finish(item.hostPath, copiedIdentity)
        }
    }

    // MARK: Progress and Cancel

    /** The user tapped Cancel on the progress card. */
    fun cancelCopy(token: String) {
        // Stays set until the app quits: the token is one command in one
        // folder, and that command's later deletes are refused anyway.
        synchronized(lock) { cancelledTokens.add(token) }
        log("cancel requested for ${token.take(40)}")
    }

    private fun beginFile(token: String, folder: String, name: String, size: Long) {
        synchronized(lock) {
            val entry = progress[token] ?: Progress(TrashCopyProgress(token, folder, 0, 0, name, 0, size), clock())
            entry.state = entry.state.copy(currentName = name, currentBytes = 0, currentSize = size)
            progress[token] = entry
        }
        onProgressChange?.invoke()
    }

    private fun reportBytes(token: String, bytes: Long) {
        synchronized(lock) { progress[token]?.let { it.state = it.state.copy(currentBytes = bytes) } }
        onProgressChange?.invoke()
    }

    private fun endFile(token: String, size: Long) {
        synchronized(lock) {
            progress[token]?.let {
                it.state = it.state.copy(filesDone = it.state.filesDone + 1, bytesDone = it.state.bytesDone + size, currentBytes = 0, currentSize = 0)
            }
        }
        onProgressChange?.invoke()
        // The command's next file follows within moments, or it does not:
        // the card goes away when nothing has been copied for two seconds.
        val forget = {
            synchronized(lock) {
                val idle = progress[token]?.let { it.state.currentSize == 0L && it.state.currentBytes == 0L } ?: false
                if (idle) progress.remove(token)
            }
            onProgressChange?.invoke()
        }
        val s = scheduler
        if (s == null) forget() else s.schedule({ forget() }, 2, TimeUnit.SECONDS)
    }

    private fun finishProgress(token: String) {
        synchronized(lock) { progress.remove(token) }
        onProgressChange?.invoke()
    }

    /** The copy to show: the one that has been running longest, once it has
     *  run for more than 1.5 seconds (a small file must not flash a card). */
    val visibleProgress: TrashCopyProgress?
        get() = synchronized(lock) {
            val now = clock()
            progress.values.filter { now - it.startedAt > 1500 }.minByOrNull { it.startedAt }?.state
        }

    /** Any copy in hand, shown or not yet. */
    val isCopying: Boolean get() = synchronized(lock) { progress.isNotEmpty() }

    private fun batchFor(token: String, enter: Boolean = false): String? = synchronized(lock) {
        val now = clock()
        // A token unused for ten minutes is a finished command.
        batchOfToken.entries.removeAll { now - it.value.touched >= 600_000 }
        var hit = batchOfToken[token]
        // The command's batch can be gone again while the command still
        // runs (everything in it was restored, or it was emptied): its next
        // delete starts a new one instead of failing.
        if (hit != null && !store.hasBatch(hit.batch)) {
            batchOfToken.remove(token)
            hit = null
        }
        if (hit != null) {
            hit.touched = now
        } else {
            val created = try { store.createBatch() } catch (_: Exception) { return@synchronized null }
            hit = Token(created, now)
            batchOfToken[token] = hit
        }
        if (enter) busyBatches[hit.batch] = (busyBatches[hit.batch] ?: 0) + 1
        hit.batch
    }

    // MARK: Where a folder is now

    /** The host directory a root identity stands for today, or null when it
     *  is not there (the mount was removed, the chat deleted). */
    fun hostDirectory(root: String): String? {
        val config = configuration()
        if (root.startsWith("workspace:")) {
            val sid = root.removePrefix("workspace:")
            if (config.sessionsBase.isEmpty() || sid.isEmpty()) return null
            val dir = File(config.sessionsBase, sid)
            if (!dir.isDirectory) return null
            return File(dir, "workspace").path
        }
        return config.roots.firstOrNull { it.id.toString() == root }?.hostPath
    }

    fun guestDirectory(root: String): String? {
        if (root.startsWith("workspace:")) return "/var/minis/workspace"
        return configuration().roots.firstOrNull { it.id.toString() == root }?.guestPath
    }

    // MARK: Putting back

    /**
     * Restores one entry, or every entry of a batch (directories first, so
     * files find their parents). `toHostDirectory`: put them there instead
     * (the folder they came from is gone), keeping their relative paths.
     */
    fun restore(batchId: String, entryId: String? = null, toHostDirectory: String? = null): List<TrashRestoreReport> {
        val batch = store.batch(batchId) ?: return emptyList()
        val entries = batch.entries.filter { entryId == null || it.id == entryId }
            .sortedWith(compareBy<TrashEntry> { if (it.type == "dir") 0 else 1 }.thenBy { it.rel.length })
        val reports = ArrayList<TrashRestoreReport>()
        val restoredRoots = LinkedHashSet<String>()
        for (entry in entries) {
            val base = toHostDirectory ?: hostDirectory(entry.root)
            if (base == null) {
                reports.add(TrashRestoreReport(entry.guest, null, false, "The folder it came from is no longer there."))
                continue
            }
            val target = if (entry.rel.isEmpty()) base else "$base/${entry.rel}"
            try {
                val result = store.restoreEntry(entry, batchId, target)
                // The guest path of where it went back to.
                var guest: String? = null
                val guestBase = guestDirectory(entry.root)
                if (toHostDirectory == null && guestBase != null) {
                    val restoredRel = entry.rel.substringBeforeLast('/', "")
                    guest = guestBase + (if (restoredRel.isEmpty()) "" else "/$restoredRel") + "/" + File(result.hostPath).name
                }
                reports.add(TrashRestoreReport(entry.guest, guest, result.renamed, null))
                // "shared" also when it went under the shared folder instead.
                restoredRoots.add(if (toHostDirectory == null) entry.root else "shared")
                log("restored ${entry.guest} -> ${guest ?: result.hostPath}${if (result.renamed) " (renamed)" else ""}")
            } catch (e: TrashError.Io) {
                if (e.errno == TrashErrno.ENOSPC || e.errno == TrashErrno.EDQUOT) {
                    // Copying back found no room: it stays in the Trash.
                    reports.add(
                        TrashRestoreReport(
                            entry.guest, null, false,
                            "No space left where it came from. It is still in the Trash; restore it somewhere else (--to-shared).",
                        ),
                    )
                } else {
                    reports.add(TrashRestoreReport(entry.guest, null, false, e.message))
                }
                log("restore failed ${entry.guest}: ${e.message}")
            } catch (e: Exception) {
                reports.add(TrashRestoreReport(entry.guest, null, false, e.message ?: e.javaClass.simpleName))
                log("restore failed ${entry.guest}: ${e.message}")
            }
        }
        store.removeBatchIfEmpty(batchId)
        if (restoredRoots.isNotEmpty()) runCatching { afterRestore(restoredRoots) }
        return reports
    }

    // MARK: Cleaning

    /** At launch only: copies the app was killed in the middle of. */
    fun removeUnfinishedCopies() {
        run {
            val n = store.removePartials()
            if (n > 0) log("launch: removed $n unfinished copies")
        }
    }

    /** Runs the sweep if the last one is older than `minIntervalSeconds`
     *  (launch and "back in front" pass their own; a move-in passes the
     *  default). */
    fun sweepIfDue(minIntervalSeconds: Long = 600) {
        val now = clock()
        synchronized(lock) {
            if (lastSweep != 0L && now - lastSweep < minIntervalSeconds * 1000) return
            lastSweep = now
        }
        run {
            val l = limits()
            val r = store.sweep(l.retentionDays, l.totalBytes)
            if (r != TrashStore.SweepResult()) log("sweep: expired=${r.expired} evicted=${r.evicted} leftovers=${r.leftovers}")
        }
    }

    /** The chat is deleted: what its workspace put in the Trash goes too. */
    fun sessionDeleted(sessionId: String) {
        run {
            val n = store.purgeRoot("workspace:$sessionId")
            if (n > 0) log("chat deleted: removed $n of its workspace entries")
        }
    }

    /** On the Trash's own thread when there is one (the app), else here (a test). */
    private fun run(work: () -> Unit) {
        val s = scheduler
        if (s == null) work() else s.execute { runCatching(work) }
    }

    companion object {
        private const val TAG = "Trash"

        @Volatile private var instance: TrashRuntime? = null

        /** null before `install` (and in a unit test that does not install it). */
        val sharedOrNull: TrashRuntime? get() = instance

        fun trashRoot(context: Context): File = File(context.applicationContext.filesDir, "minis-trash")

        /** Once, at launch. */
        fun install(context: Context): TrashRuntime {
            instance?.let { return it }
            val app = context.applicationContext
            val prefs = FileGuardSettings.prefs(app)
            val store = TrashStore(trashRoot(app))
            store.exclusiveRenameCall = TrashNative::renameExclusive
            var created: TrashRuntime? = null
            // The throttle is 0 unless a DEV_TOOLS device test set it.
            store.copyCall = { source, dest, progress ->
                TrashFs.copyFile(source, dest) { bytes ->
                    val ms = created?.debugThrottleMs ?: 0
                    if (ms > 0) Thread.sleep(ms.toLong())
                    progress(bytes)
                }
            }
            val runtime = TrashRuntime(
                store = store,
                limits = {
                    TrashLimits(
                        TrashSettings.maxItemBytes(prefs), TrashSettings.maxTotalBytes(prefs),
                        TrashSettings.RESERVE_BYTES, TrashSettings.retentionDays(prefs),
                    )
                },
                configuration = { FileGuardCenter.shared.currentConfiguration },
                freeSpace = { app.filesDir.usableSpace },
                log = { AppLogger.info(TAG, it) },
                scheduler = Executors.newSingleThreadScheduledExecutor { r -> Thread(r, "minis-trash").apply { isDaemon = true } },
                afterRestore = { roots -> TrashRestoreEffects.apply(app, roots) },
            )
            created = runtime
            instance = runtime
            return runtime
        }

        fun describe(initiator: FileGuardInitiator): String = when (initiator) {
            is FileGuardInitiator.Session -> "session:" + initiator.id
            FileGuardInitiator.Terminal -> "terminal"
        }
    }
}

/**
 * [FEAT-261121-08] What the rest of the app has to learn about files that
 * are back (iOS TrashRuntime.afterRestore and its skills rescan).
 *  - skills: the skill list is kept in memory and reconciled with the disk
 *    on discrete events; a restore is one (iOS:
 *    SkillStore.rescanAndMarkChangedSkillsDirty).
 *  - any folder: the Files page and an open file preview read the disk once
 *    and re-read on SandboxFileChanges; a restore does not pass through a
 *    tool, so it is reported here. (iOS reports a restored WORKSPACE file to
 *    its sync tracker; Android has no workspace sync, and its listing is
 *    the one page for every folder, so every restore is reported.)
 */
object TrashRestoreEffects {
    /** The reload reason, as the skill repository logs it. */
    const val SKILLS_REASON = "trash_restore"

    /** Which effects a restore into [roots] has: (rescan skills, refresh listings). */
    fun effects(roots: Set<String>): Pair<Boolean, Boolean> = ("skills" in roots) to roots.isNotEmpty()

    fun apply(context: Context, roots: Set<String>) {
        val (skills, listings) = effects(roots)
        if (skills) {
            runCatching {
                (context.applicationContext as? com.openminis.app.MinisApp)?.skillRepository
                    ?.requestReload(SKILLS_REASON, force = true)
            }
        }
        if (listings) com.openminis.app.sandbox.SandboxFileChanges.filesRestored()
    }
}

/**
 * renameat2(RENAME_NOREPLACE) from the app's own native library
 * (cpp/fsops.c). From API 30 only: bionic gained renameat2 there, and on
 * older releases the app's seccomp filter is not known to let the syscall
 * through - a filtered syscall ends the process.
 */
object TrashNative {
    private val loaded: Boolean by lazy {
        try {
            System.loadLibrary("minis_fsops")
            true
        } catch (_: Throwable) {
            false
        }
    }

    @JvmStatic
    private external fun renameNoReplace(from: String, to: String): Int

    /** 0 or an errno. Falls back on TrashFs.renameExclusive where the
     *  kernel or the file system cannot do it. */
    fun renameExclusive(from: String, to: String): Int {
        if (android.os.Build.VERSION.SDK_INT >= 30 && loaded) {
            val e = try { -renameNoReplace(from, to) } catch (_: Throwable) { TrashErrno.ENOSYS }
            if (e != TrashErrno.ENOSYS && e != TrashErrno.EINVAL && e != TrashErrno.ENOTSUP) return e
        }
        return TrashFs.renameExclusive(from, to)
    }
}

// MARK: - Confirming a permanent removal asked for from the guest

/**
 * `trash empty` and `trash purge` remove files for good, so the user is
 * asked first - the assistant cannot answer for them. One question at a
 * time; the calling thread waits (in slices) for the answer or for two
 * minutes, after which it is "no".
 */
class TrashConfirmGate {
    data class Question(
        val id: String,
        /** "empty" or "purge". */
        val action: String,
        val itemCount: Int,
        val byteCount: Long,
    )

    private val lock = Any()
    private var current: Question? = null
    private var answer: Boolean? = null

    /** Called on any thread whenever the question to show changes. */
    @Volatile var onChange: ((Question?) -> Unit)? = null
    var sleepSlice: () -> Unit = { Thread.sleep(250) }

    val currentQuestion: Question? get() = synchronized(lock) { current }

    /** true: the user confirmed. false: refused, timed out, or another
     *  question was already up. */
    fun ask(action: String, itemCount: Int, byteCount: Long): Boolean {
        val question = Question(java.util.UUID.randomUUID().toString(), action, itemCount, byteCount)
        synchronized(lock) {
            if (current != null) return false
            current = question
            answer = null
        }
        onChange?.invoke(question)
        var waited = 0.0
        var result = false
        while (waited < TIMEOUT_SECONDS) {
            val a = synchronized(lock) { answer }
            if (a != null) {
                result = a
                break
            }
            sleepSlice()
            waited += 0.25
        }
        synchronized(lock) {
            current = null
            answer = null
        }
        onChange?.invoke(null)
        return result
    }

    fun respond(id: String, confirm: Boolean) {
        synchronized(lock) { if (current?.id == id) answer = confirm }
    }

    companion object {
        const val TIMEOUT_SECONDS = 120.0
        val shared = TrashConfirmGate()
    }
}
