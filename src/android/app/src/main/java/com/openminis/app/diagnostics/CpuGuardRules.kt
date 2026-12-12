package com.openminis.app.diagnostics

/**
 * [FEAT-261120-01] The rules of the CPU guard (OpenMinis/OpenMinis#588).
 *
 * A tester's phone ran for three days with up to eight coroutine pool threads
 * at 100% CPU - a parser loop that never ended (FIX-261120-01) - and the app
 * said nothing: no warning, no stack, nothing a report could carry. The guard
 * is there to notice such a thread and leave evidence. It never stops, kills
 * or restarts anything.
 *
 * A false alarm costs more than a miss here (a scared user, a junk record), so
 * a thread is reported only when ALL of this holds:
 *
 * 1. It is a coroutine pool thread (`DefaultDispatcher-worker-N`: Dispatchers
 *    .Default and .IO share that pool). The UI thread, RenderThread, the GC,
 *    the app's own named threads and the sandbox's processes are not looked at.
 * 2. The SAME thread used at least [HOT_FRACTION] of a core in every one of
 *    several consecutive 30 s ticks: [STRICT_TICKS] when the app is idle,
 *    [BUSY_TICKS] when any task ran during the streak.
 * 3. In each of those ticks it moved no real amount of data ([ioClass]). Real
 *    long work on this pool - a backup, an export, an upload, a database or
 *    file scan, a download - carries megabytes in calls of kilobytes; a loop
 *    that spins carries nothing, or (FEAT-261120-03) only a little: a log
 *    line on every pass is very many calls of a few dozen bytes. A thread
 *    with such small I/O needs more ticks ([IO_TICKS]) and a stricter stack
 *    check, and is never recorded while a task runs.
 * 4. Sampled several times a second or two apart, its Java stack is RUNNABLE
 *    each time, is not sitting in one native call, and has the same call path
 *    down to one function outside the coroutine machinery. A worker whose
 *    stack changes is doing different pieces of work, however busy. With
 *    I/O the innermost application function must be the same in every sample
 *    and no sample may show the thread reading or writing data outside a
 *    logging call ([stackVerdict]).
 *
 * Pure: the device reads are in [CpuGuard].
 */
internal object CpuGuardRules {

    /** How the kernel shows `DefaultDispatcher-worker-N` (comm is 15 characters). */
    const val WORKER_COMM_PREFIX = "DefaultDispatch"

    /** Share of one core, over a whole tick, that counts as pinned. */
    const val HOT_FRACTION = 0.90

    /** Idle app: three ticks (about 90 s) in a row. A legitimate burst on this pool ends well inside one. */
    const val STRICT_TICKS = 3

    /** A task ran during the streak: ten ticks (about 5 min) in a row, and the other conditions unchanged. */
    const val BUSY_TICKS = 10

    /** With a task running, the tick at which one low-level "suspected" line is logged (no record, no stack). */
    const val SUSPECT_TICKS = 3

    /** Read + write system calls in one tick that still count as "none". */
    const val IO_QUIET_MAX = 2L

    /**
     * [FEAT-261120-03] Up to this many bytes read and written in one tick is
     * "a little": 256 KB in 30 s is under 9 KB a second - a few log lines, a
     * settings file - where the lightest real job measured on a Pixel 6 moved
     * tens of megabytes (see the report of FEAT-261120-03).
     */
    const val IO_LIGHT_MAX_BYTES = 256L * 1024

    /**
     * [FEAT-261120-03] More bytes than [IO_LIGHT_MAX_BYTES], but in calls this
     * small on average, is "chatty": a log line per pass of a loop measures 60
     * to 130 bytes a call, while file, database and network work measured 4 KB
     * a call and up. Anything in between is work.
     */
    const val IO_CHATTY_MAX_AVG_BYTES = 256L

    /** [FEAT-261120-03] Ticks in a row for a thread whose streak had light or chatty I/O (about 2.5 min), idle app. */
    const val IO_TICKS = 5

    /** Stack samples for a streak with I/O, or with unreadable counters: more looks, so a thread that reads or writes is seen doing it. */
    const val STACK_SAMPLES_IO = 6

    /** A tick much shorter or longer than 30 s (a starved timer, a suspended phone) proves nothing. */
    const val MIN_TICK_MS = 20_000L
    const val MAX_TICK_MS = 60_000L

    /** At most one record in this long. */
    const val MIN_RECORD_GAP_MS = 60 * 60_000L

    /** Stack samples compared, and the frames of each kept in the record. */
    const val STACK_SAMPLES = 3
    const val RECORD_FRAMES = 15

    /** One thread of this process, as read from /proc at a tick. */
    data class ThreadSample(
        val tid: Int,
        /** The kernel's name for it (comm). */
        val name: String,
        /** Field 22 of stat: tells a reused tid from the same thread. */
        val startTime: Long,
        /** utime + stime, in clock ticks. */
        val cpuTicks: Long,
        /** syscr + syscw of the thread's io file, or null when it cannot be read. */
        val ioSyscalls: Long?,
        /** [FEAT-261120-03] rchar + wchar of the same file (bytes asked to be read and written), or null. */
        val ioBytes: Long? = null,
    )

    /** [FEAT-261120-03] What a thread's I/O in one tick looks like. Ordered: a streak is as its worst tick. */
    enum class IoClass {
        /** No read or write to speak of. */
        QUIET,
        /** A few calls, a few kilobytes. */
        LIGHT,
        /** Very many very small calls: what a log line per pass looks like. */
        CHATTY,
        /** Real amounts in real-sized calls: work. Ends a streak. */
        WORK,
    }

    /**
     * [FEAT-261120-03] Class of one tick's I/O from its call and byte counts.
     * Null counters (unreadable) are handled by the caller, not here.
     */
    fun ioClass(calls: Long, bytes: Long): IoClass = when {
        calls <= IO_QUIET_MAX -> IoClass.QUIET
        bytes <= IO_LIGHT_MAX_BYTES -> IoClass.LIGHT
        bytes / calls <= IO_CHATTY_MAX_AVG_BYTES -> IoClass.CHATTY
        else -> IoClass.WORK
    }

    /** What the guard remembers of a thread between ticks. */
    data class Tracked(
        val startTime: Long,
        val cpuTicks: Long,
        val ioSyscalls: Long?,
        val ioBytes: Long? = null,
        /** Consecutive ticks pinned and without real I/O. */
        val hotTicks: Int = 0,
        /** [FEAT-261120-03] The most I/O any tick of the streak had (never WORK: that ends it). */
        val io: IoClass = IoClass.QUIET,
        /** Calls and bytes of the last tick, for the log line and the self-test. */
        val lastCalls: Long = 0,
        val lastBytes: Long = 0,
        /** A task ran in at least one tick of the streak. */
        val busyInStreak: Boolean = false,
        /** The io counters were unreadable in at least one tick of the streak. */
        val ioUnknownInStreak: Boolean = false,
        /** CPU share of the last tick, 0..1 (may pass 1 by rounding). */
        val lastFraction: Double = 0.0,
    )

    data class Hot(
        val tid: Int,
        val hotTicks: Int,
        val fraction: Double,
        val busyInStreak: Boolean,
        /** [FEAT-261120-03] The streak's I/O; QUIET when it had none. */
        val io: IoClass = IoClass.QUIET,
        /** The I/O counters could not be read in some tick of the streak. */
        val ioUnknown: Boolean = false,
    ) {
        /**
         * [FEAT-261120-03] A record may be written for it. With a task running
         * only a thread with NO I/O at all is ever recorded: one that reads or
         * writes a little while the agent works is left with a log note.
         */
        val recordable: Boolean get() = !busyInStreak || (io == IoClass.QUIET && !ioUnknown)

        /** The stack check has to be the strict one. */
        val strictStack: Boolean get() = io != IoClass.QUIET || ioUnknown
    }

    data class Tick(
        val tracked: Map<Int, Tracked>,
        /** Streak long enough: worth the stack check. */
        val candidates: List<Hot>,
        /** A task is running and the streak just reached [SUSPECT_TICKS]: one log line, nothing else. */
        val suspects: List<Hot>,
    )

    /**
     * Ticks a streak needs before the stack check. I/O in the streak raises the
     * idle count to [IO_TICKS]; unreadable io counters double whatever it is:
     * one condition less to lean on.
     */
    fun requiredTicks(busyInStreak: Boolean, ioUnknownInStreak: Boolean, io: IoClass = IoClass.QUIET): Int {
        val base = when {
            busyInStreak -> BUSY_TICKS
            io != IoClass.QUIET -> IO_TICKS
            else -> STRICT_TICKS
        }
        return if (ioUnknownInStreak) base * 2 else base
    }

    /**
     * One tick. [busy] is "some task is running right now" (an agent run, a
     * streaming reply, a sub agent, a scheduled run, a backup, a device command).
     */
    fun advance(
        previous: Map<Int, Tracked>,
        now: List<ThreadSample>,
        wallMs: Long,
        clockTicksPerSecond: Long,
        busy: Boolean,
    ): Tick {
        val conclusive = wallMs in MIN_TICK_MS..MAX_TICK_MS && clockTicksPerSecond > 0
        val tracked = HashMap<Int, Tracked>()
        val candidates = ArrayList<Hot>()
        val suspects = ArrayList<Hot>()
        for (sample in now) {
            if (!sample.name.startsWith(WORKER_COMM_PREFIX)) continue
            val before = previous[sample.tid]?.takeIf { it.startTime == sample.startTime }
            if (before == null || !conclusive) {
                // First sight of the thread, or a tick that proves nothing: a new baseline, no streak.
                tracked[sample.tid] = Tracked(sample.startTime, sample.cpuTicks, sample.ioSyscalls, sample.ioBytes)
                continue
            }
            val fraction = (sample.cpuTicks - before.cpuTicks).toDouble() / (clockTicksPerSecond * wallMs / 1000.0)
            // Calls and bytes both, or the I/O is unknown: a count without its
            // bytes cannot tell a log line from a megabyte.
            val ioKnown = sample.ioSyscalls != null && before.ioSyscalls != null &&
                sample.ioBytes != null && before.ioBytes != null
            val calls = if (ioKnown) sample.ioSyscalls!! - before.ioSyscalls!! else 0
            val bytes = if (ioKnown) sample.ioBytes!! - before.ioBytes!! else 0
            val tickIo = if (ioKnown) ioClass(calls, bytes) else IoClass.QUIET
            val pinned = fraction >= HOT_FRACTION && tickIo != IoClass.WORK
            val next = if (!pinned) {
                Tracked(
                    sample.startTime, sample.cpuTicks, sample.ioSyscalls, sample.ioBytes,
                    lastFraction = fraction, lastCalls = calls, lastBytes = bytes,
                )
            } else {
                Tracked(
                    sample.startTime, sample.cpuTicks, sample.ioSyscalls, sample.ioBytes,
                    hotTicks = before.hotTicks + 1,
                    io = maxOf(before.io, tickIo),
                    busyInStreak = before.busyInStreak || busy,
                    ioUnknownInStreak = before.ioUnknownInStreak || !ioKnown,
                    lastFraction = fraction, lastCalls = calls, lastBytes = bytes,
                )
            }
            tracked[sample.tid] = next
            if (next.hotTicks == 0) continue
            val hot = Hot(sample.tid, next.hotTicks, fraction, next.busyInStreak, next.io, next.ioUnknownInStreak)
            val required = requiredTicks(next.busyInStreak, next.ioUnknownInStreak, next.io)
            when {
                // Long enough, but not to be recorded (I/O while a task runs): one note, at that tick.
                next.hotTicks >= required && !hot.recordable -> if (next.hotTicks == required) suspects += hot
                next.hotTicks >= required -> candidates += hot
                next.busyInStreak && next.hotTicks == SUSPECT_TICKS -> suspects += hot
            }
        }
        return Tick(tracked, candidates.sortedBy { it.tid }, suspects.sortedBy { it.tid })
    }

    // ── the stack check ────────────────────────────────────────────────────

    data class Frame(
        val className: String,
        val method: String,
        val line: Int,
        val native: Boolean = false,
        /** The source file name as the runtime reports it ("SourceFile" in a release build), or null. */
        val file: String? = null,
    ) {
        /**
         * As a stack trace prints it - `a.B.c(File.kt:12)` - so that a release
         * build's record goes through R8's retrace with its mapping as it is.
         */
        override fun toString(): String = "$className.$method(" + when {
            native -> "Native Method"
            file != null && line >= 0 -> "$file:$line"
            file != null -> file
            line >= 0 -> "Unknown Source:$line"
            else -> "Unknown Source"
        } + ")"
    }

    /** One look at a Java thread: its frames, top first, and whether it was RUNNABLE. */
    data class StackSample(val frames: List<Frame>, val runnable: Boolean)

    enum class StackKind {
        /** Same call path into one function, every sample: spinning in place. */
        STUCK,
        /** The path changes: different pieces of work. */
        MOVING,
        /** Not RUNNABLE in some sample: waiting for a lock, a timer, another thread. */
        WAITING,
        /** Top frame native in every sample: inside one long native call (a decoder, a model, a blocking read). */
        NATIVE,
        /** [FEAT-261120-03] Strict check: seen reading or writing data (a file, a socket, a database), not a log line. */
        DATA_IO,
        /** [FEAT-261120-03] Strict check, chatty I/O: no sample shows what the many small calls are. Not enough to say. */
        IO_UNEXPLAINED,
    }

    data class StackVerdict(
        val kind: StackKind,
        val stuckIn: Frame? = null,
        /** [FEAT-261120-03] Strict check: some sample showed the function inside a logging call. */
        val loggingSeen: Boolean = false,
    )

    /** Coroutine, thread and runtime plumbing: a path that is only this says nothing about the work. */
    private val plumbing = listOf("kotlinx.coroutines.", "kotlin.coroutines.", "java.", "javax.", "kotlin.", "android.os.", "dalvik.", "libcore.", "sun.", "com.android.internal.")

    internal fun isPlumbing(frame: Frame): Boolean = plumbing.any { frame.className.startsWith(it) }

    /** [FEAT-261120-03] Writing a log line: the one kind of I/O a spinning loop is expected to do. */
    private val logging = listOf("android.util.Log", "com.openminis.app.logging.", "java.util.logging.", "timber.log.", "kotlin.io.ConsoleKt")

    internal fun isLogging(frame: Frame): Boolean = logging.any { frame.className.startsWith(it) }

    /**
     * [FEAT-261120-03] Classes through which data is read or written: files,
     * sockets, databases, archives. Wide on purpose - a frame wrongly taken
     * for I/O only makes the guard say less.
     */
    private val dataIo = listOf(
        "java.io.", "java.nio.", "java.net.", "java.util.zip.", "java.util.jar.", "javax.net.", "kotlin.io.",
        "libcore.io.", "sun.nio.", "android.system.Os", "android.os.ParcelFileDescriptor", "android.os.FileUtils",
        "android.database.", "android.content.ContentResolver", "androidx.sqlite.", "androidx.room.",
        "okio.", "okhttp3.", "com.android.org.conscrypt.", "com.android.okhttp.",
    )

    internal fun isDataIo(frame: Frame): Boolean = dataIo.any { frame.className.startsWith(it) }

    /**
     * Compare [samples] of one thread (taken a second or two apart).
     *
     * STUCK needs every sample RUNNABLE, at least one not in a native call, and
     * a common call path - read from the thread's root - that reaches a frame
     * outside the plumbing. Callers on that path must be at the same line (the
     * same call site); the last common frame may be at different lines, since
     * a loop moves inside its own function.
     *
     * [FEAT-261120-03] [strict] is for a thread whose streak had I/O (or whose
     * counters could not be read). It adds, in every sample:
     * - the innermost application function (not plumbing, not an I/O library,
     *   not logging) is the same one: a job that moves between its own
     *   functions is working;
     * - nothing above it reads or writes data unless a logging call is doing
     *   it: a thread caught in `FileInputStream.read`, a socket or a database
     *   is working.
     * [chatty] (very many very small calls) further needs at least one sample
     * that shows a logging call there: the calls have to be explained, and
     * logging is the only explanation accepted.
     */
    fun stackVerdict(samples: List<StackSample>, strict: Boolean = false, chatty: Boolean = false): StackVerdict {
        if (samples.size < 2 || samples.any { it.frames.isEmpty() }) return StackVerdict(StackKind.MOVING)
        if (samples.any { !it.runnable }) return StackVerdict(StackKind.WAITING)
        // (The logger's own native write is not "one long native call".)
        if (samples.all { it.frames.first().native && !isLogging(it.frames.first()) }) return StackVerdict(StackKind.NATIVE)
        val rooted = samples.map { it.frames.asReversed() }
        val shortest = rooted.minOf { it.size }
        var common = 0
        while (common < shortest) {
            val first = rooted[0][common]
            if (rooted.any { it[common].className != first.className || it[common].method != first.method }) break
            common++
        }
        // The deepest common frame that is real work, with every caller below it at one call site.
        var stuck: Frame? = null
        for (end in common downTo 1) {
            val frame = rooted[0][end - 1]
            if (isPlumbing(frame) || isLogging(frame) || isDataIo(frame)) continue
            val sameCallSites = (0 until end - 1).all { i -> rooted.all { it[i].line == rooted[0][i].line } }
            if (sameCallSites) { stuck = frame; break }
        }
        if (stuck == null) return StackVerdict(StackKind.MOVING)
        if (!strict) return StackVerdict(StackKind.STUCK, stuck)

        // Top first from here on. The innermost application frame of each sample.
        fun innermost(frames: List<Frame>): Int = frames.indexOfFirst { !isPlumbing(it) && !isLogging(it) && !isDataIo(it) }
        val inner = samples.map { innermost(it.frames) }
        if (inner.any { it < 0 }) return StackVerdict(StackKind.MOVING)
        val anchor = samples[0].frames[inner[0]]
        for ((i, sample) in samples.withIndex()) {
            val f = sample.frames[inner[i]]
            if (f.className != anchor.className || f.method != anchor.method) return StackVerdict(StackKind.MOVING)
        }
        var loggingSeen = false
        for ((i, sample) in samples.withIndex()) {
            // What the innermost application function was calling, innermost callee last.
            val callees = sample.frames.subList(0, inner[i])
            if (callees.any(::isLogging)) loggingSeen = true
            for ((j, frame) in callees.withIndex()) {
                if (!isDataIo(frame)) continue
                // Data I/O is fine only below a logging call (the logger writing its line).
                val underLogging = callees.subList(j + 1, callees.size).any(::isLogging)
                if (!underLogging) return StackVerdict(StackKind.DATA_IO)
            }
        }
        if (chatty && !loggingSeen) return StackVerdict(StackKind.IO_UNEXPLAINED)
        return StackVerdict(StackKind.STUCK, anchor, loggingSeen)
    }

    /** A record is due: none in the last hour (by the wall clock, so a restart does not reset it). */
    fun recordDue(nowMs: Long, lastRecordMs: Long): Boolean =
        lastRecordMs <= 0 || nowMs - lastRecordMs >= MIN_RECORD_GAP_MS || nowMs < lastRecordMs

    /** Parse one `/proc/<pid>/task/<tid>/stat` line: name, start time and CPU ticks. Null when it is not one. */
    fun parseStat(tid: Int, stat: String, ioSyscalls: Long?, ioBytes: Long? = null): ThreadSample? {
        val open = stat.indexOf('(')
        val close = stat.lastIndexOf(')')
        if (open < 0 || close <= open || close + 2 >= stat.length) return null
        val fields = stat.substring(close + 2).trim().split(' ')
        // After the name: state is field 0, utime 11, stime 12, starttime 19.
        val utime = fields.getOrNull(11)?.toLongOrNull() ?: return null
        val stime = fields.getOrNull(12)?.toLongOrNull() ?: return null
        val start = fields.getOrNull(19)?.toLongOrNull() ?: return null
        return ThreadSample(tid, stat.substring(open + 1, close), start, utime + stime, ioSyscalls, ioBytes)
    }

    /** [FEAT-261120-03] `rchar` + `wchar` of a thread's io file (bytes asked to be read and written), or null. */
    fun parseIoBytes(io: String): Long? {
        var read: Long? = null
        var write: Long? = null
        for (line in io.lineSequence()) {
            val value = line.substringAfter(':', "").trim().toLongOrNull() ?: continue
            when (line.substringBefore(':').trim()) {
                "rchar" -> read = value
                "wchar" -> write = value
            }
        }
        return if (read != null && write != null) read + write else null
    }

    /** `syscr` + `syscw` of a thread's io file, or null when it has neither. */
    fun parseIoSyscalls(io: String): Long? {
        var read: Long? = null
        var write: Long? = null
        for (line in io.lineSequence()) {
            val value = line.substringAfter(':', "").trim().toLongOrNull() ?: continue
            when (line.substringBefore(':').trim()) {
                "syscr" -> read = value
                "syscw" -> write = value
            }
        }
        return if (read != null && write != null) read + write else null
    }

    /** The record's text. Thread names, shares, class / method / line only: no chat text, no paths, no keys. */
    fun recordText(
        header: List<String>,
        busyReasons: List<String>,
        hot: List<Hot>,
        stuck: List<Triple<String, Frame, List<Frame>>>,
    ): String = buildString {
        header.forEach { appendLine(it) }
        appendLine("tasks running: " + if (busyReasons.isEmpty()) "none" else busyReasons.joinToString(", "))
        appendLine(
            "pool threads pinned: " + hot.joinToString(", ") {
                "tid ${it.tid} ${"%.0f".format(it.fraction * 100)}% for ${it.hotTicks} ticks" +
                    if (it.io == IoClass.QUIET) "" else " (I/O: ${it.io.name.lowercase()})"
            },
        )
        for ((name, frame, frames) in stuck) {
            appendLine()
            appendLine("thread \"$name\" stuck in $frame")
            frames.take(RECORD_FRAMES).forEach { appendLine("  at $it") }
        }
    }
}
