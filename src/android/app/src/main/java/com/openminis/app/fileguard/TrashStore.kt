package com.openminis.app.fileguard

import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.channels.FileChannel
import java.nio.file.AccessDeniedException
import java.nio.file.AtomicMoveNotSupportedException
import java.nio.file.FileAlreadyExistsException
import java.nio.file.FileVisitResult
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.NoSuchFileException
import java.nio.file.Path
import java.nio.file.Paths
import java.nio.file.SimpleFileVisitor
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.nio.file.attribute.BasicFileAttributes
import java.nio.file.attribute.FileTime
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import kotlin.random.Random

// [FEAT-261121-07] The Trash: where files the assistant deletes in a
// protected folder go instead of being deleted, once the user has turned it
// on and allowed the delete. A port of iOS TrashStore.swift (FEAT-261116-11,
// P2 and P2b), kept in the same order so the two can be read side by side.
//
// This file is the store only - directories, manifests, moving in, putting
// back, removing for good. It knows nothing of proot, the dialog or the
// settings (TrashRuntime wires those), and nothing of Android: plain java.nio,
// so it is tested as shipped on the build machine (TrashStoreTest).
//
// On disk, under one root the guest cannot see (filesDir/minis-trash):
//
//   <root>/v1/batches/<yyyyMMdd'T'HHmmss'Z'>-<4 hex>/
//       manifest.jsonl     one JSON object per line, appended; a line is
//                          written only AFTER its file is safely inside
//       files/000001 ...   the files themselves, by number
//
// A batch is what one command removed in one folder. A file is moved in with
// rename(2) - same volume, O(1), no copy; a move that rename cannot do
// (another volume: an external folder on shared storage) is refused by
// `moveIn` and done by `copyIn`, which leaves the original for the caller to
// delete. Nothing here ever deletes the original.
//
// Rules: every path acted on is checked before and after (it exists, it is
// the same inode, it arrived); a manifest line that cannot be written puts
// the file back; a restore never replaces anything; cleaning removes a batch
// by renaming it aside first, so a crash leaves nothing half-listed.

/** The errno values the store tells apart (Linux numbering). */
object TrashErrno {
    const val EPERM = 1
    const val ENOENT = 2
    const val EIO = 5
    const val EACCES = 13
    const val EEXIST = 17
    const val EXDEV = 18
    const val EINVAL = 22
    const val ENOSPC = 28
    const val EROFS = 30
    const val ENOSYS = 38
    const val ENOTSUP = 95
    const val EDQUOT = 122
    const val ECANCELED = 125

    /** java.nio and java.io say which error it was only in words. */
    fun of(e: Throwable): Int {
        when (e) {
            is AtomicMoveNotSupportedException -> return EXDEV
            is NoSuchFileException -> return ENOENT
            is FileAlreadyExistsException -> return EEXIST
            is AccessDeniedException -> return EACCES
        }
        val text = ((e as? java.nio.file.FileSystemException)?.reason ?: e.message ?: "").lowercase(Locale.US)
        return when {
            "no space left" in text || "enospc" in text -> ENOSPC
            "quota" in text -> EDQUOT
            "cross-device" in text || "exdev" in text -> EXDEV
            "operation not permitted" in text || "eperm" in text -> EPERM
            "permission denied" in text || "eacces" in text -> EACCES
            "read-only file system" in text || "erofs" in text -> EROFS
            "file exists" in text || "eexist" in text -> EEXIST
            "not supported" in text || "enotsup" in text -> ENOTSUP
            "no such file" in text || "enoent" in text -> ENOENT
            else -> EIO
        }
    }
}

data class TrashEntry(
    /** "000001": also the file's name under files/ (no file for a directory). */
    val id: String,
    /** "unlink" | "rmdir" | "replace" */
    val op: String,
    /** "file" | "dir" | "symlink" */
    val type: String,
    /** What the guest called it. */
    val guest: String,
    /** Where it was on the host when it was removed (for display; a restore
     *  goes by `root` + `rel`, which survive the folder moving). */
    val host: String,
    /** The folder's identity: "shared", "memory", "workspace:<sid>", "mount:<id>". */
    val root: String,
    /** The path below that folder. */
    val rel: String,
    val size: Long,
    /** Seconds since 1970. */
    val mtime: Double,
    val deletedAt: Double,
    /** "session:<sid>" | "terminal" */
    val initiator: String,
    /** The command's id, when it was one the app started. */
    val command: String? = null,
    /** It came from another volume: it was COPIED in (and the original then
     *  deleted), so putting it back is a copy as well. */
    val xvol: Boolean? = null,
    /** What was compared before the copy was accepted ("size+mtime"). */
    val verified: String? = null,
    /** How long the copy took, in milliseconds. */
    val copyMs: Int? = null,
) {
    /** The keys are iOS's (a Codable TrashEntry), so a manifest reads the same. */
    fun toJson(): JSONObject {
        val o = JSONObject()
            .put("id", id).put("op", op).put("type", type).put("guest", guest).put("host", host)
            .put("root", root).put("rel", rel).put("size", size).put("mtime", mtime)
            .put("deletedAt", deletedAt).put("initiator", initiator)
        command?.let { o.put("command", it) }
        xvol?.let { o.put("xvol", it) }
        verified?.let { o.put("verified", it) }
        copyMs?.let { o.put("copyMs", it) }
        return o
    }

    companion object {
        fun fromJson(o: JSONObject): TrashEntry? {
            val id = o.optString("id", "")
            if (id.isEmpty() || !o.has("root") || !o.has("rel")) return null
            return TrashEntry(
                id = id,
                op = o.optString("op", "unlink"),
                type = o.optString("type", "file"),
                guest = o.optString("guest", ""),
                host = o.optString("host", ""),
                root = o.optString("root", ""),
                rel = o.optString("rel", ""),
                size = o.optLong("size", 0),
                mtime = o.optDouble("mtime", 0.0),
                deletedAt = o.optDouble("deletedAt", 0.0),
                initiator = o.optString("initiator", "unknown"),
                command = if (o.has("command") && !o.isNull("command")) o.optString("command") else null,
                xvol = if (o.has("xvol") && !o.isNull("xvol")) o.optBoolean("xvol") else null,
                verified = if (o.has("verified") && !o.isNull("verified")) o.optString("verified") else null,
                copyMs = if (o.has("copyMs") && !o.isNull("copyMs")) o.optInt("copyMs") else null,
            )
        }
    }
}

data class TrashBatch(
    val id: String,
    /** Entries still in the trash (restored and purged ones are gone). */
    val entries: List<TrashEntry>,
    /** Files under files/ that no manifest line accounts for (a crash between
     *  the move and the line, or a damaged manifest). */
    val orphans: List<String>,
    val deletedAt: Double,
    val size: Long,
    /** The command behind this batch did not get all of its deletes into the
     *  Trash (out of room, a failed copy): the reason. */
    val partialReason: String? = null,
) {
    val isEmpty: Boolean get() = entries.isEmpty() && orphans.isEmpty()

    /** Something a person would look for: a file. (A batch can consist of
     *  noted directories alone - an `rmdir` with nothing else - which is kept
     *  for a restore of the whole deletion but is not shown on its own.) */
    val hasFiles: Boolean get() = entries.any { it.type != "dir" } || orphans.isNotEmpty()

    /** How many files a person would count in it. */
    val fileCount: Int get() = entries.count { it.type != "dir" } + orphans.size
}

sealed class TrashError(message: String) : Exception(message) {
    /** rename(2) refused because the file is on another volume (or the
     *  provider does not let it leave): not kept, the caller decides. */
    class CannotMove(val errno: Int) : TrashError("cannot move (errno $errno)")

    /** The path is not what it was a moment ago (gone, or another file). */
    object Changed : TrashError("the file changed")
    class Io(val errno: Int) : TrashError("I/O error (errno $errno)")
    object NoSuchEntry : TrashError("no such entry")

    /** The folder the entry came from is not there to restore into. */
    object RootUnavailable : TrashError("the folder is not available")

    // A copy from another volume:
    /** The user cancelled it. */
    object Cancelled : TrashError("cancelled")

    /** The command that was deleting has ended, or its proot is gone. */
    object Interrupted : TrashError("interrupted")

    /** No byte arrived for too long (a share that is gone). */
    object Stalled : TrashError("the copy stalled")
}

/** What lstat says about a path. */
class TrashStat(
    val dev: Long,
    val ino: Long,
    val size: Long,
    val mtimeNanos: Long,
    val isSymlink: Boolean,
    val isRegular: Boolean,
    val isDirectory: Boolean,
) {
    val mtimeSeconds: Double get() = (mtimeNanos / 1_000_000_000L).toDouble()
    fun sameFile(other: TrashStat): Boolean = dev == other.dev && ino == other.ino
}

/** The file-system calls of the store, on java.nio (the same on the phone
 *  and on the machine the tests run on). Each returns 0 or an errno. */
object TrashFs {
    fun lstat(path: String): TrashStat? {
        val p = Paths.get(path)
        return try {
            val a = Files.readAttributes(p, "unix:dev,ino,size,lastModifiedTime,isSymbolicLink,isRegularFile,isDirectory", LinkOption.NOFOLLOW_LINKS)
            TrashStat(
                dev = (a["dev"] as Number).toLong(),
                ino = (a["ino"] as Number).toLong(),
                size = (a["size"] as Number).toLong(),
                mtimeNanos = (a["lastModifiedTime"] as FileTime).to(TimeUnit.NANOSECONDS),
                isSymlink = a["isSymbolicLink"] as Boolean,
                isRegular = a["isRegularFile"] as Boolean,
                isDirectory = a["isDirectory"] as Boolean,
            )
        } catch (_: IOException) {
            null
        } catch (_: RuntimeException) {
            // No "unix" view here: the basic one, with the file key standing
            // in for the device and inode numbers.
            try {
                val a = Files.readAttributes(p, BasicFileAttributes::class.java, LinkOption.NOFOLLOW_LINKS)
                val key = a.fileKey()?.toString().orEmpty()
                TrashStat(
                    dev = key.substringBefore(',').hashCode().toLong(),
                    ino = key.hashCode().toLong(),
                    size = a.size(),
                    mtimeNanos = a.lastModifiedTime().to(TimeUnit.NANOSECONDS),
                    isSymlink = a.isSymbolicLink,
                    isRegular = a.isRegularFile,
                    isDirectory = a.isDirectory,
                )
            } catch (_: Exception) {
                null
            }
        }
    }

    /** rename(2): atomic, never a copy; another volume is EXDEV. */
    fun rename(from: String, to: String): Int = try {
        Files.move(Paths.get(from), Paths.get(to), StandardCopyOption.ATOMIC_MOVE)
        0
    } catch (e: Exception) {
        TrashErrno.of(e)
    }

    /** One write(2) of a whole line to a file opened O_APPEND, then fsync:
     *  lines of concurrent writers never interleave. */
    fun append(file: File, data: ByteArray): Boolean = try {
        FileOutputStream(file, true).use { out ->
            out.write(data)
            out.fd.sync()
        }
        true
    } catch (_: Exception) {
        false
    }

    /**
     * Copies one file: data, modification time and permissions; a symbolic
     * link as a link, never followed; an existing destination is an error.
     * The data is on disk when this returns 0. `progress` is given the bytes
     * so far and returns false to stop. May block.
     */
    fun copyFile(source: String, dest: String, progress: (Long) -> Boolean): Int {
        val from = Paths.get(source)
        val to = Paths.get(dest)
        val st = lstat(source) ?: return TrashErrno.ENOENT
        try {
            if (st.isSymlink) {
                Files.createSymbolicLink(to, Files.readSymbolicLink(from))
                return 0
            }
            if (!st.isRegular) return TrashErrno.EINVAL
            var total = 0L
            FileChannel.open(from, StandardOpenOption.READ).use { input ->
                FileChannel.open(to, StandardOpenOption.WRITE, StandardOpenOption.CREATE_NEW).use { output ->
                    val buffer = java.nio.ByteBuffer.allocate(256 * 1024)
                    while (true) {
                        buffer.clear()
                        val n = input.read(buffer)
                        if (n < 0) break
                        buffer.flip()
                        while (buffer.hasRemaining()) output.write(buffer)
                        total += n
                        if (!progress(total)) return TrashErrno.ECANCELED
                    }
                    output.force(true)
                }
            }
            // Best effort: a file system that keeps neither (shared storage
            // keeps no permissions) is not a failed copy.
            runCatching { Files.setLastModifiedTime(to, FileTime.from(st.mtimeNanos, TimeUnit.NANOSECONDS)) }
            runCatching { Files.setPosixFilePermissions(to, Files.getPosixFilePermissions(from, LinkOption.NOFOLLOW_LINKS)) }
            return 0
        } catch (e: Exception) {
            return TrashErrno.of(e)
        }
    }

    /**
     * A rename that fails with EEXIST instead of replacing, without
     * renameat2 (TrashNative has that one, and falls back on this).
     * link(2) refuses an existing name; where hard links are not allowed
     * (an app's own data directory) the name is claimed with an exclusive
     * create - which never replaces either - and the rename then lands on
     * that empty file of our own.
     */
    fun renameExclusive(from: String, to: String): Int {
        val source = Paths.get(from)
        val target = Paths.get(to)
        try {
            Files.createLink(target, source)
            runCatching { Files.delete(source) }
            return 0
        } catch (_: FileAlreadyExistsException) {
            return TrashErrno.EEXIST
        } catch (_: NoSuchFileException) {
            return TrashErrno.ENOENT
        } catch (_: Exception) {
            // Hard links are not to be had here: claim the name instead.
        }
        try {
            Files.createFile(target)
        } catch (e: Exception) {
            return TrashErrno.of(e)
        }
        val claimed = lstat(to)
        val e = if (claimed == null) TrashErrno.EIO else rename(from, to)
        if (e != 0) {
            // Take our own empty file away again - and only that.
            val now = lstat(to)
            if (claimed != null && now != null && now.sameFile(claimed) && now.size == 0L) runCatching { Files.delete(target) }
        }
        return e
    }

    /** Removes a directory tree without ever following a link: a symbolic
     *  link kept in the Trash can point at a folder of the user's. */
    fun deleteTree(dir: File): Boolean = try {
        Files.walkFileTree(dir.toPath(), object : SimpleFileVisitor<Path>() {
            override fun visitFile(file: Path, attrs: BasicFileAttributes): FileVisitResult {
                Files.delete(file)
                return FileVisitResult.CONTINUE
            }

            override fun postVisitDirectory(d: Path, exc: IOException?): FileVisitResult {
                Files.delete(d)
                return FileVisitResult.CONTINUE
            }
        })
        true
    } catch (_: Exception) {
        false
    }

    fun unlink(path: String): Boolean = try { Files.deleteIfExists(Paths.get(path)) } catch (_: Exception) { false }

    fun isDirectory(file: File): Boolean = Files.isDirectory(file.toPath(), LinkOption.NOFOLLOW_LINKS)
}

/**
 * One copy per file: when two commands delete the same file at the same
 * time, the second waits for the first's copy and then does not copy again
 * (the kernel lets exactly one of them delete it).
 */
class TrashCopyOnce {
    data class Identity(val dev: Long, val ino: Long, val size: Long, val mtime: Long)
    private class Done(val identity: Identity, val at: Double)

    private val lock = Any()
    private val running = HashSet<String>()
    private val copied = HashMap<String, Done>()
    var uptime: () -> Double = { System.nanoTime() / 1e9 }

    enum class Turn { COPY, ALREADY_COPIED, GIVEN_UP }

    /** Waits for any copy of `path` in hand. COPY: it is this caller's to
     *  copy, and `finish` must be called. ALREADY_COPIED: the very same file
     *  (inode, size, time) was copied a moment ago. */
    fun begin(path: String, giveUp: () -> Boolean, sleepSlice: () -> Unit = { Thread.sleep(50) }): Turn {
        while (true) {
            if (giveUp()) return Turn.GIVEN_UP
            synchronized(lock) {
                if (path !in running) {
                    val now = uptime()
                    copied.entries.removeAll { now - it.value.at >= 30 }
                    val done = copied[path]
                    if (done != null && done.identity == identity(path)) return Turn.ALREADY_COPIED
                    running.add(path)
                    return Turn.COPY
                }
            }
            sleepSlice()
        }
    }

    /** `identity`: what was copied (null when the copy did not succeed). */
    fun finish(path: String, identity: Identity?) {
        synchronized(lock) {
            running.remove(path)
            if (identity != null) copied[path] = Done(identity, uptime())
        }
    }

    companion object {
        fun identity(path: String): Identity? =
            TrashFs.lstat(path)?.let { Identity(it.dev, it.ino, it.size, it.mtimeNanos / 1_000_000_000L) }
    }
}

/** At most `limit` copies per source volume at a time; the others wait, and
 *  a wait can be given up. */
class TrashCopySlots(val limit: Int = 2) {
    private val lock = Any()
    private val running = HashMap<Long, Int>()

    /** Waits for a slot. False when `giveUp` said so first (nothing is held then). */
    fun acquire(volume: Long, giveUp: () -> Boolean, sleepSlice: () -> Unit = { Thread.sleep(100) }): Boolean {
        while (true) {
            if (giveUp()) return false
            synchronized(lock) {
                val n = running[volume] ?: 0
                if (n < limit) {
                    running[volume] = n + 1
                    return true
                }
            }
            sleepSlice()
        }
    }

    fun release(volume: Long) {
        synchronized(lock) { running[volume] = maxOf((running[volume] ?: 1) - 1, 0) }
    }

    val busy: Boolean get() = synchronized(lock) { running.values.any { it > 0 } }
}

/** How a copy from another volume is steered while it runs. All lambdas are
 *  called on the thread that asked for the copy. */
class TrashCopyControl(
    /** The user cancelled. */
    val isCancelled: () -> Boolean = { false },
    /** The deleting command is over, or its proot is gone. */
    val shouldAbort: () -> Boolean = { false },
    /** Bytes of the current file copied so far. */
    val onProgress: (Long) -> Unit = {},
    /** With no byte arriving for this long the copy is given up. */
    val stallSeconds: Double = 60.0,
    val uptime: () -> Double = { System.nanoTime() / 1e9 },
    val sleepSlice: () -> Unit = { Thread.sleep(100) },
)

/** What is needed to move one thing in. */
class TrashMoveRequest(
    val op: String,
    val guestPath: String,
    val hostPath: String,
    val root: String,
    val rel: String,
    val isDirectory: Boolean,
    val initiator: String,
    val command: String? = null,
)

data class TrashRestoreResult(
    val hostPath: String,
    /** The original name was taken, so it went back under another one. */
    val renamed: Boolean,
)

class TrashStore(val root: File) {
    private val lock = Any()
    private val counters = HashMap<String, Int>()

    /** Seconds since 1970. */
    var now: () -> Double = { System.currentTimeMillis() / 1000.0 }

    // Test seams: the calls that touch the file system for a move.
    var renameCall: (String, String) -> Int = TrashFs::rename
    var appendCall: (File, ByteArray) -> Boolean = TrashFs::append

    /** Copies one file (see TrashFs.copyFile). Returns 0 or an errno. */
    var copyCall: (String, String, (Long) -> Boolean) -> Int = TrashFs::copyFile

    /** The rename a restore uses: fails with EEXIST instead of replacing. */
    var exclusiveRenameCall: (String, String) -> Int = TrashFs::renameExclusive

    val batchesDir: File get() = File(root, "v1/batches")

    private fun batchDir(id: String) = File(batchesDir, id)
    private fun filesDir(id: String) = File(batchesDir, "$id/files")

    // MARK: Batches

    /** A new, empty batch. The name carries the time and four random hex
     *  digits; mkdir fails on a name that exists, so two callers can never
     *  share one. */
    fun createBatch(): String {
        batchesDir.mkdirs()
        val stamp = stamp(now())
        var last = TrashErrno.EEXIST
        repeat(16) {
            val id = stamp + "-" + String.format(Locale.US, "%04x", Random.nextInt(0, 0x10000))
            val dir = batchDir(id)
            try {
                Files.createDirectory(dir.toPath())
            } catch (_: FileAlreadyExistsException) {
                return@repeat
            } catch (e: Exception) {
                throw TrashError.Io(TrashErrno.of(e))
            }
            try {
                Files.createDirectory(File(dir, "files").toPath())
            } catch (e: Exception) {
                last = TrashErrno.of(e)
                runCatching { Files.delete(dir.toPath()) }
                throw TrashError.Io(last)
            }
            return id
        }
        throw TrashError.Io(last)
    }

    /** The batch's directory is there (it may hold nothing yet). */
    fun hasBatch(id: String): Boolean = TrashFs.isDirectory(filesDir(id))

    private fun nextID(batch: String): String = synchronized(lock) {
        var n = counters[batch] ?: 0
        if (n == 0) {
            // A batch from an earlier launch: continue after what is there.
            val files = filesDir(batch).list() ?: emptyArray()
            n = maxOf(
                files.mapNotNull { it.toIntOrNull() }.maxOrNull() ?: 0,
                loadLines(batch).mapNotNull { it.id.toIntOrNull() }.maxOrNull() ?: 0,
            )
        }
        n += 1
        counters[batch] = n
        String.format(Locale.US, "%06d", n)
    }

    // MARK: Moving in

    /** Moves `hostPath` into the batch and records it. Throws - and leaves
     *  the original exactly where it was - when it cannot. */
    fun moveIn(request: TrashMoveRequest, batch: String): TrashEntry {
        val before = TrashFs.lstat(request.hostPath) ?: throw TrashError.Changed
        val id = nextID(batch)
        val dest = File(filesDir(batch), id).path
        val entry = TrashEntry(
            id = id, op = request.op, type = if (before.isSymlink) "symlink" else "file",
            guest = request.guestPath, host = request.hostPath, root = request.root, rel = request.rel,
            size = before.size, mtime = before.mtimeSeconds, deletedAt = now(),
            initiator = request.initiator, command = request.command,
        )
        val e = renameCall(request.hostPath, dest)
        if (e != 0) {
            if (e == TrashErrno.EXDEV || e == TrashErrno.EPERM || e == TrashErrno.ENOTSUP || e == TrashErrno.EACCES) {
                throw TrashError.CannotMove(e)
            }
            throw TrashError.Io(e)
        }
        // It must have arrived, and be the file that was asked about.
        val after = TrashFs.lstat(dest)
        if (after == null || !after.sameFile(before)) {
            // Not what was expected: put back whatever arrived, keep nothing.
            if (after != null) renameCall(dest, request.hostPath)
            throw TrashError.Changed
        }
        // The line comes after the file. If it cannot be written the file
        // goes back: an unlisted file in the trash is a silently lost one.
        if (!appendLine(entry, batch)) {
            renameCall(dest, request.hostPath)
            throw TrashError.Io(TrashErrno.EIO)
        }
        return entry
    }

    /** Records an empty directory that is about to be removed (it is not
     *  moved: there is nothing in it), so a restore can make it again. */
    fun recordDirectory(request: TrashMoveRequest, batch: String): TrashEntry? {
        val entry = TrashEntry(
            id = nextID(batch), op = request.op, type = "dir", guest = request.guestPath, host = request.hostPath,
            root = request.root, rel = request.rel, size = 0, mtime = 0.0, deletedAt = now(),
            initiator = request.initiator, command = request.command,
        )
        return if (appendLine(entry, batch)) entry else null
    }

    // MARK: Copying in (another volume)

    /**
     * Copies `hostPath` into the batch and records it; the ORIGINAL IS LEFT
     * IN PLACE (the caller deletes it once this has returned). The copy goes
     * to "<id>.partial" and is renamed to "<id>" only when it is complete
     * and the original did not change meanwhile (size and modification time
     * before and after; one retry). Whatever goes wrong - cancelled, the
     * command stopped, stalled, no space - nothing is left in the Trash and
     * nothing is listed.
     */
    fun copyIn(request: TrashMoveRequest, batch: String, control: TrashCopyControl = TrashCopyControl()): TrashEntry {
        var before = TrashFs.lstat(request.hostPath) ?: throw TrashError.Changed
        val id = nextID(batch)
        val partial = File(filesDir(batch), "$id.partial").path
        val dest = File(filesDir(batch), id).path
        val started = control.uptime()
        var attempt = 0
        while (true) {
            attempt += 1
            runCopy(request.hostPath, partial, control)
            val copied = TrashFs.lstat(partial)
            if (copied == null || (before.isRegular && copied.size != before.size)) {
                TrashFs.unlink(partial)
                throw TrashError.Io(TrashErrno.EIO)
            }
            // Was somebody writing to the original while it was read?
            val after = TrashFs.lstat(request.hostPath)
            if (after == null) {
                TrashFs.unlink(partial)
                throw TrashError.Changed
            }
            if (after.size == before.size && after.mtimeNanos == before.mtimeNanos) break
            TrashFs.unlink(partial)
            if (attempt >= 2) throw TrashError.Changed
            before = after
        }
        if (renameCall(partial, dest) != 0) {
            TrashFs.unlink(partial)
            throw TrashError.Io(TrashErrno.EIO)
        }
        val entry = TrashEntry(
            id = id, op = request.op, type = if (before.isSymlink) "symlink" else "file",
            guest = request.guestPath, host = request.hostPath, root = request.root, rel = request.rel,
            size = before.size, mtime = before.mtimeSeconds, deletedAt = now(),
            initiator = request.initiator, command = request.command,
            xvol = true, verified = "size+mtime", copyMs = ((control.uptime() - started) * 1000).toInt(),
        )
        if (!appendLine(entry, batch)) {
            TrashFs.unlink(dest)
            throw TrashError.Io(TrashErrno.EIO)
        }
        return entry
    }

    /**
     * One copy, on a helper thread, watched from the calling thread: a read
     * that hangs (a share whose network is gone) cannot be interrupted, but
     * the caller can stop waiting for it. The helper removes whatever it
     * wrote if the caller has given up on it.
     */
    private fun runCopy(source: String, partial: String, control: TrashCopyControl) {
        class Box {
            var bytes = 0L
            var finished: Int? = null
            var stop = false
            var abandoned = false
        }
        val box = Box()
        val copy = copyCall
        thread(name = "trash-copy", isDaemon = true) {
            val result = try {
                copy(source, partial) { bytes ->
                    synchronized(box) {
                        box.bytes = bytes
                        !box.stop
                    }
                }
            } catch (_: Throwable) {
                TrashErrno.EIO
            }
            val abandoned = synchronized(box) {
                box.finished = result
                box.abandoned
            }
            if (abandoned || result != 0) TrashFs.unlink(partial)
        }
        var lastBytes = -1L
        var lastProgressAt = control.uptime()
        fun giveUp(error: TrashError): TrashError {
            val done = synchronized(box) {
                box.stop = true
                box.abandoned = true
                box.finished != null
            }
            if (done) TrashFs.unlink(partial)
            return error
        }
        while (true) {
            val finished: Int?
            val bytes: Long
            synchronized(box) {
                finished = box.finished
                bytes = box.bytes
            }
            if (finished != null) {
                if (finished != 0) {
                    TrashFs.unlink(partial)
                    // The helper was told to stop: say why.
                    if (control.shouldAbort()) throw TrashError.Interrupted
                    if (control.isCancelled()) throw TrashError.Cancelled
                    throw TrashError.Io(finished)
                }
                return
            }
            if (control.shouldAbort()) throw giveUp(TrashError.Interrupted)
            if (control.isCancelled()) throw giveUp(TrashError.Cancelled)
            val now = control.uptime()
            if (bytes != lastBytes) {
                lastBytes = bytes
                lastProgressAt = now
                control.onProgress(maxOf(bytes, 0))
            } else if (now - lastProgressAt >= control.stallSeconds) {
                throw giveUp(TrashError.Stalled)
            }
            control.sleepSlice()
        }
    }

    /**
     * Whether a copy of `size` bytes may come in: null, or why not. The
     * limits are strict for copies - with the Trash over its size limit the
     * oldest deletions are removed first (never `keeping`, the batch being
     * filled), and a file that still does not fit is refused, as is one over
     * the per-file limit or one that would leave less than `reserve` free.
     * A limit of 0 is no limit. With `dryRun` nothing is removed: the answer
     * is what it WOULD be (asked before the user has allowed anything).
     */
    fun admission(
        size: Long,
        itemLimit: Long,
        totalLimit: Long,
        reserve: Long,
        free: Long,
        keeping: String?,
        dryRun: Boolean = false,
    ): String? {
        if (itemLimit > 0 && size > itemLimit) return "larger than the largest file the Trash copies"
        if (totalLimit > 0) {
            if (size > totalLimit) return "over the Trash's size limit"
            val all = ArrayList(batches()) // newest first
            var used = all.sumOf { it.size }
            while (used + size > totalLimit) {
                val oldest = all.lastOrNull() ?: break
                if (oldest.id == keeping) break
                if (!dryRun && !purgeBatch(oldest.id)) break
                used -= oldest.size
                all.removeAt(all.size - 1)
            }
            if (used + size > totalLimit) return "over the Trash's size limit"
        }
        if (size + reserve > free) return "not enough free space on this device"
        return null
    }

    /** Says on the batch that its command did not get everything into the
     *  Trash, and why ("no room", "copy failed"...). */
    fun markPartial(batch: String, reason: String) {
        appendCall(manifestFile(batch), (JSONObject().put("partial", reason).toString() + "\n").toByteArray(Charsets.UTF_8))
    }

    // MARK: Reading

    private fun manifestFile(batch: String) = File(batchesDir, "$batch/manifest.jsonl")

    private fun appendLine(entry: TrashEntry, batch: String): Boolean =
        appendCall(manifestFile(batch), (JSONObject().put("entry", entry.toJson()).toString() + "\n").toByteArray(Charsets.UTF_8))

    private fun appendGone(id: String, batch: String): Boolean =
        appendCall(manifestFile(batch), (JSONObject().put("gone", id).toString() + "\n").toByteArray(Charsets.UTF_8))

    /** Every line of the manifest that parses (a write cut short by a crash
     *  is skipped). */
    private fun lines(batch: String): List<JSONObject> {
        val text = try { manifestFile(batch).readText(Charsets.UTF_8) } catch (_: Exception) { return emptyList() }
        return text.split("\n").filter { it.isNotBlank() }.mapNotNull { runCatching { JSONObject(it) }.getOrNull() }
    }

    /** A manifest, read once: the entries still in the batch, and the last
     *  "did not finish" mark. */
    private class Manifest(val entries: List<TrashEntry>, val partialReason: String?)

    private fun loadManifest(batch: String): Manifest {
        val entries = ArrayList<TrashEntry>()
        val gone = HashSet<String>()
        var partial: String? = null
        for (line in lines(batch)) {
            if (line.has("gone") && !line.isNull("gone")) gone.add(line.optString("gone"))
            if (line.has("partial") && !line.isNull("partial")) partial = line.optString("partial")
            line.optJSONObject("entry")?.let { o -> TrashEntry.fromJson(o)?.let { entries.add(it) } }
        }
        return Manifest(entries.filter { it.id !in gone }, partial)
    }

    /** The entries of a batch that are still in it. */
    private fun loadLines(batch: String): List<TrashEntry> = loadManifest(batch).entries

    fun batch(id: String): TrashBatch? {
        val dir = batchDir(id)
        if (!TrashFs.isDirectory(dir)) return null
        val files = filesDir(id)
        // A ".partial" is a copy that never finished: not an entry, not an
        // orphan - just something the next launch removes.
        val present = (files.list() ?: emptyArray()).filter { !it.endsWith(".partial") }.toSet()
        // An entry whose file is not there (removed behind our back) is not listed.
        val manifest = loadManifest(id)
        val entries = manifest.entries.filter { it.type == "dir" || it.id in present }
        val listed = entries.map { it.id }.toSet()
        val orphans = (present - listed).sorted()
        var size = entries.sumOf { it.size }
        var newest = entries.maxOfOrNull { it.deletedAt } ?: 0.0
        for (name in orphans) {
            val st = TrashFs.lstat(File(files, name).path) ?: continue
            size += st.size
            newest = maxOf(newest, st.mtimeSeconds)
        }
        if (newest == 0.0) newest = TrashFs.lstat(dir.path)?.mtimeSeconds ?: 0.0
        return TrashBatch(id, entries, orphans, newest, size, manifest.partialReason)
    }

    /** Every batch, newest first. Names that are not batches (a ".purging-"
     *  directory left by a crash) are not listed. */
    fun batches(): List<TrashBatch> =
        (batchesDir.list() ?: emptyArray()).filter { !it.startsWith(".") }.mapNotNull { batch(it) }
            .sortedWith(compareByDescending<TrashBatch> { it.deletedAt }.thenByDescending { it.id })

    fun totalSize(): Long = batches().sumOf { it.size }

    // MARK: Putting back

    /**
     * Puts one entry back at `target` (a host path). Never replaces: when
     * the name is taken the entry goes back beside it under another name.
     * Creates missing parent directories.
     */
    fun restore(entryId: String, batch: String, target: String): TrashRestoreResult {
        val entry = batch(batch)?.entries?.firstOrNull { it.id == entryId } ?: throw TrashError.NoSuchEntry
        val result = restoreEntry(entry, batch, target)
        removeBatchIfEmpty(batch)
        return result
    }

    /**
     * The same for an entry the caller has just read from `batch(id)` - a
     * whole deletion is put back from one reading of its manifest, not one
     * per file (1,500 files took minutes that way on the first device run).
     * The caller ends with `removeBatchIfEmpty`. An entry that has left the
     * Trash meanwhile is "no such entry".
     */
    fun restoreEntry(entry: TrashEntry, batch: String, target: String): TrashRestoreResult {
        val entryId = entry.id
        val parent = File(target).parent ?: throw TrashError.RootUnavailable
        try {
            Files.createDirectories(Paths.get(parent))
        } catch (_: Exception) {
            throw TrashError.RootUnavailable
        }
        if (entry.type == "dir") {
            try {
                Files.createDirectory(Paths.get(target))
            } catch (_: FileAlreadyExistsException) {
                // Already there: nothing to make.
            } catch (e: Exception) {
                throw TrashError.Io(TrashErrno.of(e))
            }
            appendGone(entryId, batch)
            return TrashRestoreResult(target, renamed = false)
        }
        val source = File(filesDir(batch), entryId).path
        if (TrashFs.lstat(source) == null) throw TrashError.NoSuchEntry
        var candidate = target
        var attempt = 0
        // To another volume the file is copied to a temporary name in the
        // target's own directory first, then renamed into place - so the
        // name appears complete or not at all, and still never replaces.
        var staged: String? = null
        try {
            while (true) {
                val e = exclusiveRenameCall(staged ?: source, candidate)
                if (e == 0) break
                if (e == TrashErrno.EXDEV && staged == null) {
                    val temp = "$parent/.minis-restore-$entryId-" + Random.nextInt().toUInt().toString(16)
                    val c = copyCall(source, temp) { true }
                    if (c != 0) {
                        TrashFs.unlink(temp)
                        // No space, over a quota, a share that is gone: it stays in the Trash.
                        throw TrashError.Io(c)
                    }
                    staged = temp
                    continue
                }
                if (e != TrashErrno.EEXIST || attempt >= 50) {
                    throw if (e == TrashErrno.EXDEV) TrashError.CannotMove(e) else TrashError.Io(e)
                }
                attempt += 1
                candidate = alternativeName(target, attempt, now())
            }
            if (staged != null) {
                staged = null          // it is the restored file now
                TrashFs.unlink(source) // and the Trash's copy can go
            }
        } finally {
            staged?.let { TrashFs.unlink(it) }
        }
        // The file is back; the line follows. (If the line fails the entry is
        // simply no longer listed: its file is not in files/ any more.)
        appendGone(entryId, batch)
        return TrashRestoreResult(candidate, renamed = candidate != target)
    }

    // MARK: Removing for good

    /** Removes one entry for good. */
    fun purgeEntry(entryId: String, batch: String) {
        if (batch(batch)?.entries?.any { it.id == entryId } != true) throw TrashError.NoSuchEntry
        val path = File(filesDir(batch), entryId).toPath()
        try {
            Files.deleteIfExists(path)
        } catch (e: Exception) {
            throw TrashError.Io(TrashErrno.of(e))
        }
        appendGone(entryId, batch)
        removeBatchIfEmpty(batch)
    }

    /** Removes a whole batch for good: renamed aside first, so that a crash
     *  in the middle leaves a directory the next sweep finishes, not a batch
     *  that lists files it no longer has. */
    fun purgeBatch(id: String): Boolean {
        val dir = batchDir(id)
        val aside = File(batchesDir, ".purging-$id-" + Random.nextInt().toUInt().toString(16))
        if (TrashFs.rename(dir.path, aside.path) != 0) return false
        synchronized(lock) { counters.remove(id) }
        return TrashFs.deleteTree(aside)
    }

    /** Removes the batch's directory once nothing is left in it. */
    fun removeBatchIfEmpty(id: String) {
        val b = batch(id) ?: return
        if (b.isEmpty) purgeBatch(id)
    }

    /** Removes a batch that holds nothing - no entry, no file, no copy under
     *  way - so that a delete which did not reach the Trash (refused,
     *  failed) leaves no empty directory behind. True when the batch is
     *  gone. The caller makes sure nobody is about to fill it. */
    fun discardIfUnused(id: String): Boolean {
        if (!(filesDir(id).list() ?: emptyArray()).isEmpty()) return false
        val b = batch(id)
        if (b != null && b.entries.isNotEmpty()) return false
        return purgeBatch(id)
    }

    fun empty(): Int {
        var n = 0
        for (b in batches()) if (purgeBatch(b.id)) n += 1
        finishInterruptedPurges()
        return n
    }

    /** Removes every entry that came from `root` ("workspace:<sid>" when its
     *  chat is deleted). Batches that become empty go too. */
    fun purgeRoot(root: String): Int {
        var n = 0
        for (b in batches()) {
            var touched = false
            for (entry in b.entries) {
                if (entry.root != root) continue
                val removed = try { Files.deleteIfExists(File(filesDir(b.id), entry.id).toPath()); true } catch (_: Exception) { false }
                if (!removed) continue
                appendGone(entry.id, b.id)
                touched = true
                n += 1
            }
            if (touched) removeBatchIfEmpty(b.id)
        }
        return n
    }

    data class SweepResult(var expired: Int = 0, var evicted: Int = 0, var leftovers: Int = 0)

    /** The periodic clean-up: batches older than the retention, then the
     *  oldest batches while the total is over the limit (0 = no limit), and
     *  whatever an interrupted purge or an empty batch left behind. */
    fun sweep(retentionDays: Int, maxTotalBytes: Long): SweepResult {
        val result = SweepResult()
        result.leftovers = finishInterruptedPurges()
        val nowTime = now()
        val remaining = ArrayList<TrashBatch>()
        for (b in batches()) {
            // A batch dated in the future (the clock went back) is treated
            // as deleted now, not kept for ever.
            val age = maxOf(0.0, nowTime - minOf(b.deletedAt, nowTime))
            if (b.isEmpty || age >= maxOf(retentionDays, 0) * 86400.0) {
                if (purgeBatch(b.id)) {
                    if (b.isEmpty) result.leftovers += 1 else result.expired += 1
                }
            } else {
                remaining.add(b)
            }
        }
        if (maxTotalBytes > 0) {
            var total = remaining.sumOf { it.size }
            // Oldest first; the newest batch is never evicted for size (it is
            // what the user has just been told is in the trash).
            for (b in remaining.asReversed().dropLast(1)) {
                if (total <= maxTotalBytes) break
                if (purgeBatch(b.id)) {
                    total -= b.size
                    result.evicted += 1
                }
            }
        }
        return result
    }

    private fun finishInterruptedPurges(): Int {
        var n = 0
        for (name in batchesDir.list() ?: emptyArray()) {
            if (name.startsWith(".purging-") && TrashFs.deleteTree(File(batchesDir, name))) n += 1
        }
        return n
    }

    /** Copies that never finished (the app was killed in the middle). Only
     *  safe when no copy is running: at launch - never from a sweep that can
     *  run beside a copy. */
    fun removePartials(): Int {
        var n = 0
        for (name in batchesDir.list() ?: emptyArray()) {
            if (name.startsWith(".")) continue
            val files = filesDir(name)
            var removed = false
            for (file in files.list() ?: emptyArray()) {
                if (file.endsWith(".partial") && TrashFs.unlink(File(files, file).path)) {
                    n += 1
                    removed = true
                }
            }
            // The batch held nothing but that unfinished copy: it goes too.
            if (removed) discardIfUnused(name)
        }
        return n
    }

    companion object {
        fun stamp(seconds: Double): String {
            val f = SimpleDateFormat("yyyyMMdd'T'HHmmss'Z'", Locale.US)
            f.timeZone = TimeZone.getTimeZone("UTC")
            return f.format(Date((seconds * 1000).toLong()))
        }

        /** "plan.md" -> "plan (restored 11-16 14.30).md", then "... 2).md". */
        fun alternativeName(path: String, attempt: Int, seconds: Double, zone: TimeZone = TimeZone.getDefault()): String {
            val slash = path.lastIndexOf('/')
            val dir = if (slash >= 0) path.substring(0, slash) else ""
            val name = path.substring(slash + 1)
            // ".bashrc" has no extension; neither has "name.".
            val dot = name.lastIndexOf('.')
            val hasExt = dot > 0 && dot < name.length - 1
            val f = SimpleDateFormat("MM-dd HH.mm", Locale.US)
            f.timeZone = zone
            val suffix = " (restored " + f.format(Date((seconds * 1000).toLong())) + (if (attempt > 1) " $attempt" else "") + ")"
            val newName = if (hasExt) name.substring(0, dot) + suffix + name.substring(dot) else name + suffix
            return if (slash >= 0) "$dir/$newName" else newName
        }

        /**
         * A file link2symlink keeps for a hard link: the name the guest sees
         * is a symbolic link to ".l2s.<name><n>", which leads to the data and
         * to a count of the names that share it. Moving one of these away
         * behind proot's back would leave that count wrong and the data
         * unreachable or never freed, so the Trash does not take them.
         */
        fun isLink2Symlink(hostPath: String): Boolean {
            if (isL2sName(File(hostPath).name)) return true
            val st = TrashFs.lstat(hostPath) ?: return false
            if (!st.isSymlink) return false
            val target = try { Files.readSymbolicLink(Paths.get(hostPath)).toString() } catch (_: Exception) { return false }
            return isL2sName(target.substringAfterLast('/'))
        }

        /** ".l2s." in this build of proot; ".proot.l2s." in the other one
         *  its source knows (link2symlink.c, PREFIX). */
        private fun isL2sName(name: String): Boolean = name.startsWith(".l2s.") || name.startsWith(".proot.l2s.")
    }
}
