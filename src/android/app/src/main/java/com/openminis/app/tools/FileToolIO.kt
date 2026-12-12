package com.openminis.app.tools

import com.openminis.app.logging.AppLogger
import java.io.File
import java.io.FileInputStream
import java.io.IOException
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.text.Normalizer
import java.util.Locale
import java.util.concurrent.ExecutionException
import java.util.concurrent.ExecutorService
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.SynchronousQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.locks.ReentrantLock

/**
 * [T-port-filetool-size-guard] Shared I/O plumbing for file_read / file_write /
 * file_edit, ported from iOS FileToolIO (26e6e63e9).
 *
 * - [run] does the blocking file work on a dedicated pool with a timeout. A
 *   read stuck on an unresponsive mount (FUSE / a mounted external folder)
 *   used to hold the agent loop forever, and Stop cannot interrupt a blocked
 *   FileInputStream.read. It now holds one pool thread instead, and the tool
 *   returns a timed-out result the agent can act on.
 * - [run] also turns an OutOfMemoryError into a tool error. Every catch up the
 *   stack only catches Exception, so an OOM from a huge file used to kill the
 *   app.
 * - [scanLines] streams a file once and keeps only the bytes the caller can
 *   actually return, so file_read on a multi-hundred-MB log no longer loads
 *   the whole file (File.readLines did).
 * - [FIX-261124-04] Writes and edits of one file run one at a time, in
 *   arrival order ([PathLocks]), and a file is replaced by rename instead of
 *   being truncated and refilled ([replaceContents]). Several file_edit calls
 *   of one turn run concurrently (ChatViewModel starts a batch's calls
 *   together on Dispatchers.IO and each blocks on this pool); each read the
 *   same snapshot and wrote the whole file back, so one edit survived while
 *   all reported success, and a call that read between another's truncate
 *   and write saw an empty file. Different files still run in parallel, and
 *   readers take no lock.
 */
internal object FileToolIO {
    /** Overall time allowed for one file tool's I/O (iOS FileToolIO.ioTimeout). */
    const val IO_TIMEOUT_MS = 45_000L

    /**
     * file_edit refuses files larger than this (iOS FileToolIO.maxEditBytes):
     * the edit holds the whole file plus a rewritten copy in memory. The shell
     * (sed / a script) handles larger files.
     */
    const val MAX_EDIT_BYTES = 8L * 1024 * 1024

    /**
     * [GH #453] Most pool threads at once. The pool was unbounded: a read
     * blocked in the kernel on a mount that never answers keeps its thread
     * after the 45 s timeout, and an agent retrying file tools on that mount
     * added one stuck thread per call for as long as it ran.
     *
     * [T-fileio-cap-healthy-load] The cap can also be reached by healthy
     * work: a turn runs up to 10 tool calls at once, across several chats and
     * sub agents. So a full pool is only reported as hung mounts when at least
     * half of it is held by work whose caller already timed out ([abandoned]);
     * otherwise the call waits up to [SLOT_WAIT_MS] for a thread and, if none
     * frees, says the app is busy - never that a mount stopped answering.
     */
    const val MAX_THREADS = 32

    /** How long a call waits for a pool thread while the pool is busy with live work. */
    const val SLOT_WAIT_MS = 10_000L

    /** Per pool: tasks still running although their caller gave up on them (timed out or interrupted). */
    private val abandonedByPool = java.util.WeakHashMap<ExecutorService, AtomicInteger>()

    private fun abandoned(executor: ExecutorService): AtomicInteger =
        synchronized(abandonedByPool) { abandonedByPool.getOrPut(executor) { AtomicInteger() } }

    /** Work held by hung calls fills at least half the pool: report it as a mount that is not answering. */
    internal fun poolHeldByHungWork(abandoned: Int, max: Int): Boolean = abandoned >= maxOf(1, max / 2)

    private val threadIds = AtomicInteger()

    /** Threads up to [max], none kept idle past 60 s, no queue: over the cap, submit throws. */
    internal fun newPool(max: Int): ExecutorService =
        ThreadPoolExecutor(0, max, 60L, TimeUnit.SECONDS, SynchronousQueue()) { r ->
            // [GH #453] Named for the per-name thread count (ThreadNames).
            Thread(r, com.openminis.app.diagnostics.ThreadNames.of("fileio-${threadIds.incrementAndGet()}")).apply { isDaemon = true }
        }

    private val pool = newPool(MAX_THREADS)

    fun busyMessage(operation: String, max: Int): String =
        "$operation could not start: $max earlier file operations are still blocked (a mounted folder or " +
            "storage provider is not responding). Try again later, or use the shell for this file."

    fun saturatedMessage(operation: String, max: Int): String =
        "$operation could not start: $max file operations are already running. Try again in a moment."

    /** The work did not finish within the timeout. [message] is agent-facing. */
    class TimedOut(message: String) : Exception(message)

    /** The work ran out of memory. [message] is agent-facing. */
    class OutOfMemory(message: String) : Exception(message)

    fun timedOutMessage(operation: String, timeoutMs: Long, writes: Boolean): String =
        "$operation did not finish within ${timeoutMs / 1000}s (the file may be on a mounted folder " +
            "or storage provider that is not responding)." +
            if (writes) " The write may still complete; re-read the file before retrying." else ""

    /**
     * [FIX-261124-04] The call timed out before it began: still waiting for an
     * earlier write of the same file, or still resolving the path.
     */
    fun queuedTimedOutMessage(operation: String, timeoutMs: Long): String =
        "$operation did not start within ${timeoutMs / 1000}s (an earlier write to the same file has not " +
            "finished, or the file is on a mounted folder or storage provider that is not responding). " +
            "Nothing was written."

    /**
     * Run [work] off the caller's thread and wait at most [timeoutMs].
     *
     * Throws [TimedOut] on timeout (the worker is interrupted, but a read
     * blocked in the kernel keeps its pool thread until it returns) and
     * [OutOfMemory] when the work throws OutOfMemoryError. Any other exception
     * from [work] is rethrown as is.
     *
     * [FIX-261124-04] With [lockFile], [work] runs only while it holds that
     * file's turn in [pathLocks]: the writes and edits of one file run one at
     * a time, in arrival order. Waiting counts against [timeoutMs]; a call
     * that times out while still waiting leaves the line, never runs [work],
     * and says nothing was written.
     */
    fun <T> run(
        operation: String,
        writes: Boolean = false,
        timeoutMs: Long = IO_TIMEOUT_MS,
        lockFile: File? = null,
        work: () -> T,
    ): T = runLockedOn(pool, MAX_THREADS, operation, writes, timeoutMs, lockFile, work = work)

    internal fun <T> runOn(
        executor: ExecutorService,
        max: Int,
        operation: String,
        writes: Boolean,
        timeoutMs: Long,
        work: () -> T,
    ): T = runLockedOn(executor, max, operation, writes, timeoutMs, lockFile = null, work = work)

    /** [runOn] holding [lockFile]'s turn in [locks] when it is not null. */
    internal fun <T> runLockedOn(
        executor: ExecutorService,
        max: Int,
        operation: String,
        writes: Boolean,
        timeoutMs: Long,
        lockFile: File?,
        locks: PathLocks = pathLocks,
        work: () -> T,
    ): T {
        val stuck = abandoned(executor)
        // 0 running, 1 finished, 2 abandoned by its caller (counted in [stuck]
        // until the work finally returns).
        val state = AtomicInteger(0)
        // [FIX-261124-04] 0 not begun (resolving the key or waiting for the
        // file's turn), 1 began the work, 2 the caller gave up first. One CAS
        // decides, so "nothing was written" cannot go stale.
        val phase = AtomicInteger(0)
        val body: () -> T = if (lockFile == null) work else {
            {
                // Resolved on the pool thread: realpath on a mount that stopped
                // answering blocks here, not in the agent loop.
                val key = lockKey(lockFile)
                locks.withLock(
                    key,
                    TimeUnit.MILLISECONDS.toNanos(timeoutMs + LOCK_GRACE_MS),
                    onTurn = { phase.compareAndSet(0, 1) },
                    body = work,
                )
            }
        }
        val task = java.util.concurrent.Callable<T> {
            try {
                body()
            } finally {
                if (!state.compareAndSet(0, 1)) stuck.decrementAndGet()
            }
        }
        fun abandon() {
            if (state.compareAndSet(0, 2)) stuck.incrementAndGet()
        }
        val future = submitWaiting(executor, max, stuck, operation, minOf(timeoutMs, SLOT_WAIT_MS), task)
        try {
            return future.get(timeoutMs, TimeUnit.MILLISECONDS)
        } catch (e: TimeoutException) {
            val neverStarted = lockFile != null && phase.compareAndSet(0, 2)
            future.cancel(true)
            abandon()
            AppLogger.warning("FileToolIO", "$operation timed out after ${timeoutMs}ms${if (neverStarted) " while waiting for its file" else ""}")
            throw TimedOut(
                if (neverStarted) queuedTimedOutMessage(operation, timeoutMs)
                else timedOutMessage(operation, timeoutMs, writes)
            )
        } catch (e: ExecutionException) {
            val cause = e.cause ?: e
            if (cause is OutOfMemoryError) {
                AppLogger.warning("FileToolIO", "$operation ran out of memory")
                throw OutOfMemory("$operation ran out of memory.")
            }
            if (cause is PathLocks.WaitedTooLong) throw TimedOut(queuedTimedOutMessage(operation, timeoutMs))
            throw cause
        } catch (e: InterruptedException) {
            phase.compareAndSet(0, 2)
            future.cancel(true)
            abandon()
            Thread.currentThread().interrupt()
            throw e
        }
    }

    // One writer per file [FIX-261124-04]

    /**
     * Extra wait a queued call allows itself past its caller's timeout, so
     * the caller's timeout (which knows whether anything was written) fires
     * first; the caller then interrupts the wait.
     */
    private const val LOCK_GRACE_MS = 2_000L

    /**
     * Runs the bodies of one key one at a time, in arrival order; different
     * keys run in parallel.
     *
     * A fair [ReentrantLock] per key, taken and released by the pool thread
     * that runs the body, so a body that hangs past its caller's timeout
     * still holds the file and later writes wait their own timeout instead
     * of writing over it. A timed tryLock on a fair lock queues in arrival
     * order and can be interrupted: the caller's timeout or interrupt
     * (future.cancel(true)) takes a waiter out of the line before its body
     * runs. A body holds one key and never waits for a second, so two calls
     * cannot wait on each other. A key is dropped with its last user.
     */
    internal class PathLocks {
        /** The wait for the key ran out before the body could start. */
        class WaitedTooLong : Exception("waited too long for the file")

        private class Entry {
            val lock = ReentrantLock(true)
            var users = 0
        }

        private val entries = HashMap<String, Entry>()

        /** Keys with a running or waiting body (tests: nothing leaks). */
        fun activeKeyCount(): Int = synchronized(entries) { entries.size }

        /** Bodies running or waiting on [key] (tests: arrival order). */
        fun lineLength(key: String): Int = synchronized(entries) {
            val e = entries[key] ?: return 0
            e.lock.queueLength + if (e.lock.isLocked) 1 else 0
        }

        /**
         * Wait at most [waitNanos] for [key], then run [body] unless [onTurn]
         * says the caller has given up (then nothing runs). Throws
         * [WaitedTooLong], or InterruptedException when interrupted while
         * waiting.
         */
        fun <T> withLock(key: String, waitNanos: Long, onTurn: () -> Boolean = { true }, body: () -> T): T {
            val entry = synchronized(entries) { entries.getOrPut(key) { Entry() }.also { it.users++ } }
            try {
                if (!entry.lock.tryLock(waitNanos, TimeUnit.NANOSECONDS)) throw WaitedTooLong()
                try {
                    if (!onTurn()) throw java.util.concurrent.CancellationException("the caller gave up while waiting")
                    return body()
                } finally {
                    entry.lock.unlock()
                }
            } finally {
                synchronized(entries) { if (--entry.users == 0) entries.remove(key) }
            }
        }
    }

    val pathLocks = PathLocks()

    /**
     * Run [body] holding [file]'s turn on the caller's thread, for writers
     * that do not go through [run] (memory_write). Throws [TimedOut] when the
     * turn does not come within [timeoutMs]; nothing ran then.
     */
    fun <T> withPathLock(file: File, operation: String, timeoutMs: Long = IO_TIMEOUT_MS, body: () -> T): T =
        try {
            pathLocks.withLock(lockKey(file), TimeUnit.MILLISECONDS.toNanos(timeoutMs), body = body)
        } catch (e: PathLocks.WaitedTooLong) {
            throw TimedOut(queuedTimedOutMessage(operation, timeoutMs))
        }

    /**
     * One key per host file however its path is spelled: `./`, `..`,
     * symlinks, and the Unicode form and letter case of the name. A file not
     * created yet resolves through its nearest existing ancestor. Folding
     * case also merges two names that differ only by case on a
     * case-sensitive volume; those merely take turns. Hard links to one file
     * are not recognised as the same file. Always a host path: callers pass
     * the file PRootKernel resolved, never the guest path.
     */
    fun lockKey(file: File): String {
        var existing: Path = file.absoluteFile.toPath()
        val missing = ArrayDeque<String>()
        while (true) {
            try {
                existing = existing.toRealPath()
                break
            } catch (_: IOException) {
                val parent = existing.parent ?: break
                existing.fileName?.let { missing.addFirst(it.toString()) }
                existing = parent
            }
        }
        var full = existing
        for (name in missing) full = full.resolve(name)
        return Normalizer.normalize(full.normalize().toString(), Normalizer.Form.NFC).lowercase(Locale.ROOT)
    }

    /**
     * Replace [file]'s content with [bytes] so that a reader sees the old
     * bytes or the new ones, never a truncated file: write a sibling
     * temporary file and rename it over the target. A symlink is followed
     * (the link stays a link) and the target's permission bits are kept.
     *
     * Written in place, as before, when a rename would change more than the
     * content or cannot be done: the file has other hard links (they would
     * keep the old content), it is not a regular file, it is a dangling
     * symlink, or the temporary file cannot be created or renamed (a folder
     * that allows no new files, a mounted folder or storage provider without
     * rename, another file system). Only a full disk is not retried in place:
     * that would truncate the file and then fail, where the attempt left it
     * whole.
     */
    fun replaceContents(file: File, bytes: ByteArray) {
        val path = file.absoluteFile.toPath()
        val exists = Files.exists(path)
        if (!exists && Files.isSymbolicLink(path)) {
            file.writeBytes(bytes)
            return
        }
        val target = if (exists) path.toRealPath() else path
        if (exists && (!Files.isRegularFile(target) || linkCount(target) > 1)) {
            file.writeBytes(bytes)
            return
        }
        val dir = target.parent
        if (dir == null) {
            file.writeBytes(bytes)
            return
        }
        val tmp = dir.resolve(".${target.fileName}.minis-${java.util.UUID.randomUUID().toString().take(8)}.tmp")
        try {
            // CREATE_NEW with default permissions, like a new file written in
            // place; an existing file's mode is copied over below.
            Files.newOutputStream(tmp, StandardOpenOption.CREATE_NEW, StandardOpenOption.WRITE).use { it.write(bytes) }
            if (exists) {
                runCatching { Files.setPosixFilePermissions(tmp, Files.getPosixFilePermissions(target)) }
            }
            Files.move(tmp, target, StandardCopyOption.ATOMIC_MOVE, StandardCopyOption.REPLACE_EXISTING)
        } catch (e: IOException) {
            runCatching { Files.deleteIfExists(tmp) }
            if (isNoSpace(e)) throw e
            AppLogger.info("FileToolIO", "replace by rename failed (${e.javaClass.simpleName}); writing in place")
            file.writeBytes(bytes)
        }
    }

    private fun isNoSpace(e: IOException): Boolean {
        val text = "${e.message} ${(e as? java.nio.file.FileSystemException)?.reason}"
        return text.contains("No space left", ignoreCase = true) || text.contains("ENOSPC")
    }

    /** Hard link count, 1 when it cannot be read. */
    private fun linkCount(path: Path): Int =
        try {
            (Files.getAttribute(path, "unix:nlink") as Number).toInt()
        } catch (_: Exception) {
            try {
                android.system.Os.stat(path.toString()).st_nlink.toInt()
            } catch (_: Throwable) {
                1
            }
        }

    /** Submit, waiting up to [waitMs] for a thread unless the pool is held by hung work. */
    private fun <T> submitWaiting(
        executor: ExecutorService,
        max: Int,
        stuck: AtomicInteger,
        operation: String,
        waitMs: Long,
        task: java.util.concurrent.Callable<T>,
    ): java.util.concurrent.Future<T> {
        val deadline = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(waitMs)
        while (true) {
            try {
                return executor.submit(task)
            } catch (e: RejectedExecutionException) {
                val hung = stuck.get()
                if (poolHeldByHungWork(hung, max)) {
                    AppLogger.warning("FileToolIO", "[GH453] $operation refused: $max pool threads busy, $hung held by hung calls")
                    throw TimedOut(busyMessage(operation, max))
                }
                if (System.nanoTime() >= deadline) {
                    AppLogger.warning("FileToolIO", "[GH453] $operation refused: $max pool threads busy with live work for ${waitMs}ms")
                    throw TimedOut(saturatedMessage(operation, max))
                }
                Thread.sleep(50)
            }
        }
    }

    /** What [scanLines] saw. */
    class LineWindow(
        /** Lines in the file, counted the way File.readLines splits them. */
        val totalLines: Int,
        /** How many lines the selection covers (selectedLines.size before). */
        val selectedCount: Int,
        /**
         * The selected lines joined with '\n' - in full when that fits, else a
         * prefix (head) or suffix (tail) that still holds more than
         * maxLength chars, so truncating it gives exactly what truncating the
         * full join would.
         */
        val content: String,
    )

    /**
     * Stream [file] once, splitting lines like File.readLines (\n, \r\n or a
     * lone \r; a trailing terminator does not start an empty line), and return
     * the selected lines joined with '\n'.
     *
     * - head: lines [offset-1, offset-1+lines) (to the end when [lines] is null);
     * - tail: the last [lines] lines (all lines when null).
     *
     * Only about 4 * (maxLength + 1) bytes of selected content are kept: every
     * UTF-8 byte sequence of at most 4 bytes decodes to at least one char, so
     * that many bytes always decode to more than maxLength chars. Line
     * terminator bytes (0x0A / 0x0D) never occur inside a multi-byte UTF-8
     * sequence, so lines are split on raw bytes and only the kept window is
     * decoded.
     */
    fun scanLines(file: File, tail: Boolean, offset: Int, lines: Int?, maxLength: Int): LineWindow =
        FileInputStream(file).use { scanLines(it, tail, offset, lines, maxLength) }

    fun scanLines(input: InputStream, tail: Boolean, offset: Int, lines: Int?, maxLength: Int): LineWindow {
        val cap = 4L * (maxLength.toLong().coerceAtLeast(0) + 1)
        return if (tail) scanTail(input, lines, cap) else scanHead(input, offset, lines, cap)
    }

    private inline fun forEachByte(input: InputStream, onByte: (Byte) -> Unit) {
        val buf = ByteArray(64 * 1024)
        while (true) {
            val n = input.read(buf)
            if (n < 0) break
            for (i in 0 until n) onByte(buf[i])
        }
    }

    private const val LF: Byte = 0x0A
    private const val CR: Byte = 0x0D

    private fun scanHead(input: InputStream, offset: Int, lines: Int?, cap: Long): LineWindow {
        val start = (offset.toLong() - 1).coerceAtLeast(0)
        val end = if (lines != null) start + lines else Long.MAX_VALUE
        val window = ByteSink()
        var lineIndex = 0L
        var lineOpen = false      // a byte of the current line was seen
        var lineStarted = false   // the separator for the current selected line was written
        var selected = 0L
        var prevCR = false

        fun beginSelectedLine() {
            if (!lineStarted) {
                lineStarted = true
                if (selected > 0) window.addCapped(LF, cap)
            }
        }
        fun endLine() {
            if (lineIndex in start until end) {
                beginSelectedLine()
                selected++
            }
            lineIndex++
            lineOpen = false
            lineStarted = false
        }

        forEachByte(input) { b ->
            if (prevCR && b == LF) {
                prevCR = false
                return@forEachByte
            }
            prevCR = false
            if (b == LF || b == CR) {
                endLine()
                prevCR = b == CR
                return@forEachByte
            }
            lineOpen = true
            if (lineIndex in start until end && window.size < cap) {
                beginSelectedLine()
                window.addCapped(b, cap)
            }
        }
        if (lineOpen) endLine()
        return LineWindow(lineIndex.toIntClamped(), selected.toIntClamped(), window.decode())
    }

    private fun scanTail(input: InputStream, lines: Int?, cap: Long): LineWindow {
        val keepLines = lines?.toLong() ?: Long.MAX_VALUE
        // The kept tail lines, oldest first, each holding at most its last
        // `cap` bytes. Joined size is sum(sizes) + (count - 1) separators.
        val kept = ArrayDeque<ByteArray>()
        var keptBytes = 0L
        val current = TailLine(cap)
        var totalLines = 0L
        var lineOpen = false
        var prevCR = false

        fun endLine() {
            totalLines++
            lineOpen = false
            if (keepLines <= 0) {
                current.reset()
                return
            }
            val bytes = current.take()
            kept.addLast(bytes)
            keptBytes += bytes.size
            while (kept.size > keepLines) keptBytes -= kept.removeFirst().size
            // Drop whole lines from the front while what stays still holds
            // more than `cap` bytes: takeLast(maxLength) never reaches them.
            while (kept.size > 1) {
                val joinedWithoutFirst = keptBytes - kept.first().size + (kept.size - 2)
                if (joinedWithoutFirst < cap) break
                keptBytes -= kept.removeFirst().size
            }
        }

        forEachByte(input) { b ->
            if (prevCR && b == LF) {
                prevCR = false
                return@forEachByte
            }
            prevCR = false
            if (b == LF || b == CR) {
                endLine()
                prevCR = b == CR
                return@forEachByte
            }
            lineOpen = true
            if (keepLines > 0) current.add(b)
        }
        if (lineOpen) endLine()

        // How many lines the selection covers, independent of what was dropped.
        val selected = minOf(keepLines, totalLines)
        val out = ByteSink()
        kept.forEachIndexed { i, bytes ->
            if (i > 0) out.add(LF)
            out.addAll(bytes)
        }
        return LineWindow(totalLines.toIntClamped(), selected.toIntClamped(), out.decode())
    }

    private fun Long.toIntClamped(): Int = coerceAtMost(Int.MAX_VALUE.toLong()).toInt()

    /** Growable byte buffer. */
    private class ByteSink {
        private var buf = ByteArray(256)
        var size = 0L
            private set

        fun add(b: Byte) {
            if (size.toInt() == buf.size) buf = buf.copyOf(buf.size * 2)
            buf[size.toInt()] = b
            size++
        }

        fun addCapped(b: Byte, cap: Long) {
            if (size < cap) add(b)
        }

        fun addAll(bytes: ByteArray) {
            for (b in bytes) add(b)
        }

        fun decode(): String = String(buf, 0, size.toInt(), Charsets.UTF_8)
    }

    /** The current line's bytes, keeping only the last `cap` of them. */
    private class TailLine(private val cap: Long) {
        private var buf = ByteArray(256)
        private var len = 0

        fun add(b: Byte) {
            if (len == buf.size) {
                if (len >= 2 * cap) {
                    // Keep the last `cap` bytes; amortised O(1) per byte.
                    val keep = cap.toInt()
                    System.arraycopy(buf, len - keep, buf, 0, keep)
                    len = keep
                } else {
                    buf = buf.copyOf(minOf(buf.size.toLong() * 2, 2 * cap).toInt().coerceAtLeast(buf.size + 1))
                }
            }
            buf[len++] = b
        }

        fun take(): ByteArray {
            val from = (len - cap).coerceAtLeast(0).toInt()
            val out = buf.copyOfRange(from, len)
            reset()
            return out
        }

        fun reset() {
            len = 0
            if (buf.size > 4096) buf = ByteArray(256)
        }
    }
}
