package com.openminis.app.diagnostics

import android.content.Context
import android.content.pm.ApplicationInfo
import android.os.Build
import android.os.Process
import android.os.SystemClock
import android.system.Os
import android.system.OsConstants
import com.openminis.app.logging.AppLogger
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * [FEAT-261120-01] The CPU guard's device side: see [CpuGuardRules] for what
 * it looks for and why (OpenMinis/OpenMinis#588).
 *
 * Called from JankDiag's own 30 s tick, on its background thread: one pass
 * reads the stat and io files of this process's coroutine pool threads (a few
 * dozen small reads). Stacks are taken only when a streak is long enough, and
 * a record is written at most once an hour.
 *
 * It detects and records. It never stops a thread or a task, never restarts
 * the process, and shows nothing on screen: the Logs page mentions an unread
 * record at its top.
 */
object CpuGuard {
    private const val TAG = "CpuGuard"
    private const val PREFS = "cpu_guard"
    private const val KEY_LAST_RECORD_MS = "last_record_ms"
    private const val KEY_UNREAD = "unread_file"

    /** Record files in the log directory: `cpu-guard-<stamp>.log`. */
    const val FILE_PREFIX = "cpu-guard-"
    private const val KEEP_RECORDS = 5
    private const val MAX_RECORD_BYTES = 16 * 1024

    /** Between the stack samples of one check. */
    private const val STACK_GAP_MS = 2_000L
    private const val STACK_GAP_IO_MS = 1_000L

    /** How the pool's threads are named on the Java side. */
    private const val WORKER_JAVA_PREFIX = "DefaultDispatcher-worker"

    private var tracked: Map<Int, CpuGuardRules.Tracked> = emptyMap()
    private var lastTickAt = 0L
    private var lastWorkingNoteAt = 0L
    private val clockTicksPerSecond: Long by lazy {
        runCatching { Os.sysconf(OsConstants._SC_CLK_TCK) }.getOrNull()?.takeIf { it > 0 } ?: 100L
    }

    /** JankDiag's background thread, once per 30 s, foreground or not. Never throws. */
    fun onTick(context: Context) {
        try {
            val now = SystemClock.elapsedRealtime()
            val wall = if (lastTickAt == 0L) 0L else now - lastTickAt
            lastTickAt = now
            val busy = busyReasons()
            val tick = CpuGuardRules.advance(tracked, readPoolThreads(), wall, clockTicksPerSecond, busy.isNotEmpty())
            tracked = tick.tracked
            for (s in tick.suspects) {
                // A task is running: a note for whoever reads the log, nothing more.
                AppLogger.info(
                    TAG,
                    "[CpuGuard] suspected: pool thread tid=${s.tid} at ${percent(s.fraction)} for ${s.hotTicks} ticks, " +
                        "I/O ${if (s.ioUnknown) "unknown" else s.io.name.lowercase()}, " +
                        "tasks running: ${busy.joinToString(",")} - not recorded",
                )
            }
            if (tick.candidates.isNotEmpty()) check(context, tick.candidates, busy)
        } catch (t: Throwable) {
            AppLogger.warning(TAG, "[CpuGuard] tick failed: ${t.javaClass.simpleName}")
        }
    }

    /**
     * What is running right now that may keep a pool thread busy for a long
     * time, by name. Empty = the app is idle as far as its own tasks go.
     */
    internal fun busyReasons(): List<String> {
        val reasons = ArrayList<String>()
        fun add(name: String, on: () -> Boolean) {
            if (runCatching(on).getOrDefault(false)) reasons += name
        }
        val activity = com.openminis.app.service.SessionActivityTracker
        // An agent run or a streaming reply (the model, its tools, the shell in the sandbox).
        add("chat") { activity.activeSessions.value.isNotEmpty() || activity.processingSessions.value.isNotEmpty() }
        add("waiting") { activity.waitingSessions.value.isNotEmpty() }
        add("scheduled") { activity.scheduledSessions.value.isNotEmpty() }
        add("subAgent") { com.openminis.app.agent.jobs.AgentJobRegistry.jobs.value.values.any { it.isActive } }
        add("backup") { com.openminis.app.backup.BackupRunController.isRunning.value }
        // A device command a sandbox process is waiting on.
        add("offload") { com.openminis.app.sandbox.NativeOffloadServer.inFlightCount() > 0 }
        return reasons
    }

    /** For the debug self-test: pool threads seen at the last tick, and each one's current streak. */
    internal fun streaks(): Map<Int, Int> = tracked.mapValues { it.value.hotTicks }

    /** [FEAT-261120-03] For the self-test and for measuring: the last tick of every pool thread that used over 30% of a core. */
    internal fun lastTick(): List<String> = tracked.entries.filter { it.value.lastFraction >= 0.30 }.sortedBy { it.key }.map { (tid, t) ->
        "tid=$tid cpu=${percent(t.lastFraction)} calls=${t.lastCalls} bytes=${t.lastBytes} " +
            "avg=${if (t.lastCalls > 0) t.lastBytes / t.lastCalls else 0} streak=${t.hotTicks} io=${t.io.name.lowercase()}"
    }

    private fun readPoolThreads(): List<CpuGuardRules.ThreadSample> {
        val tasks = File("/proc/self/task").list() ?: return emptyList()
        val out = ArrayList<CpuGuardRules.ThreadSample>()
        for (name in tasks) {
            val tid = name.toIntOrNull() ?: continue
            val stat = runCatching { File("/proc/self/task/$tid/stat").readText() }.getOrNull() ?: continue
            // The name check first: only pool threads get the second read.
            if (!stat.substringAfter('(', "").startsWith(CpuGuardRules.WORKER_COMM_PREFIX)) continue
            val io = runCatching { File("/proc/self/task/$tid/io").readText() }.getOrNull()
            CpuGuardRules.parseStat(
                tid, stat, io?.let(CpuGuardRules::parseIoSyscalls), io?.let(CpuGuardRules::parseIoBytes),
            )?.let(out::add)
        }
        return out
    }

    /** A streak is long enough: look at the Java stacks, and record only what is stuck in place. */
    private fun check(context: Context, hot: List<CpuGuardRules.Hot>, busy: List<String>) {
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        if (!CpuGuardRules.recordDue(System.currentTimeMillis(), prefs.getLong(KEY_LAST_RECORD_MS, 0L))) return
        // [FEAT-261120-03] A streak with I/O gets the strict check and more
        // looks. Pinned kernel threads cannot be matched to Java threads, so
        // the strictest need among the candidates applies to all of them.
        val strict = hot.any { it.strictStack }
        val chatty = hot.all { it.io == CpuGuardRules.IoClass.CHATTY }
        val mixedChatty = !chatty && hot.any { it.io == CpuGuardRules.IoClass.CHATTY }
        val rounds = if (strict) CpuGuardRules.STACK_SAMPLES_IO else CpuGuardRules.STACK_SAMPLES
        val gap = if (strict) STACK_GAP_IO_MS else STACK_GAP_MS
        val samples = HashMap<Thread, ArrayList<CpuGuardRules.StackSample>>()
        repeat(rounds) { round ->
            if (round > 0) Thread.sleep(gap)
            for ((thread, frames) in Thread.getAllStackTraces()) {
                if (!thread.name.startsWith(WORKER_JAVA_PREFIX)) continue
                samples.getOrPut(thread) { ArrayList() } += CpuGuardRules.StackSample(
                    frames.map { CpuGuardRules.Frame(it.className, it.methodName, it.lineNumber, it.isNativeMethod, it.fileName) },
                    thread.state == Thread.State.RUNNABLE,
                )
            }
        }
        val stuck = samples.entries
            .filter { it.value.size == rounds }
            .mapNotNull { (thread, looks) ->
                val verdict = CpuGuardRules.stackVerdict(looks, strict = strict, chatty = chatty)
                if (verdict.kind != CpuGuardRules.StackKind.STUCK || verdict.stuckIn == null) null
                // Quiet and chatty candidates together: which thread is which
                // is not known, so one seen logging is left out.
                else if (mixedChatty && verdict.loggingSeen) null
                else Triple(thread.name, verdict.stuckIn, looks.last().frames)
            }
            .sortedBy { it.first }
            // No more stuck threads than pinned ones were measured.
            .take(hot.size.coerceAtMost(4))
        if (stuck.isEmpty()) {
            // Once per ten minutes: the streak may go on for a long time.
            val nowUp = SystemClock.elapsedRealtime()
            if (lastWorkingNoteAt != 0L && nowUp - lastWorkingNoteAt < 10 * 60_000L) return
            lastWorkingNoteAt = nowUp
            AppLogger.info(
                TAG,
                "[CpuGuard] pool thread(s) ${hot.joinToString(",") { "tid=${it.tid}" }} pinned for ${hot.maxOf { it.hotTicks }} ticks, " +
                    "but no stack is stuck in one place - working, not recorded",
            )
            return
        }
        val text = CpuGuardRules.recordText(header(context), busy, hot, stuck)
        AppLogger.warning(
            TAG,
            "[CpuGuard] thread(s) stuck at high CPU: " +
                stuck.joinToString("; ") { "${it.first} in ${it.second}" } +
                " | pinned ${hot.joinToString(",") { "tid=${it.tid} ${percent(it.fraction)} x${it.hotTicks} io=${it.io.name.lowercase()}" }}" +
                " | tasks running: ${if (busy.isEmpty()) "none" else busy.joinToString(",")}" +
                " | top frames: " + stuck.first().third.take(CpuGuardRules.RECORD_FRAMES).joinToString(" < "),
        )
        val file = writeRecord(context, text)
        prefs.edit().putLong(KEY_LAST_RECORD_MS, System.currentTimeMillis())
            .apply { if (file != null) putString(KEY_UNREAD, file.name) }
            .apply()
    }

    private fun header(context: Context): List<String> {
        val info = runCatching { context.packageManager.getPackageInfo(context.packageName, 0) }.getOrNull()
        val code = if (Build.VERSION.SDK_INT >= 28) info?.longVersionCode else @Suppress("DEPRECATION") info?.versionCode?.toLong()
        val debuggable = (context.applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE) != 0
        val uptimeS = (SystemClock.elapsedRealtime() - Process.getStartElapsedRealtime()) / 1000
        return listOf(
            "CPU guard record - a thread of the app stayed at high CPU in one place. Nothing was stopped.",
            "time: ${SimpleDateFormat("yyyy-MM-dd HH:mm:ss Z", Locale.US).format(Date())}",
            // A release build's frames are obfuscated: this is what picks the mapping file.
            "version: ${info?.versionName} ($code) build: ${if (debuggable) "debuggable" else "release"} commit: ${com.openminis.app.AppBuildInfo.commit(context)}",
            "android: ${Build.VERSION.RELEASE} (API ${Build.VERSION.SDK_INT}) process uptime: ${uptimeS}s",
        )
    }

    private fun logDir(context: Context) = File(context.filesDir, "logs")

    private fun writeRecord(context: Context, text: String): File? = runCatching {
        val dir = logDir(context).apply { mkdirs() }
        val stamp = SimpleDateFormat("yyyy-MM-dd_HH-mm-ss", Locale.US).format(Date())
        val file = File(dir, "$FILE_PREFIX$stamp.log")
        file.writeText(if (text.length > MAX_RECORD_BYTES) text.take(MAX_RECORD_BYTES) + "\n(cut)\n" else text)
        dir.listFiles { f -> f.name.startsWith(FILE_PREFIX) && f.extension == "log" }
            ?.sortedByDescending { it.name }?.drop(KEEP_RECORDS)?.forEach { it.delete() }
        file
    }.onFailure { AppLogger.warning(TAG, "[CpuGuard] could not write the record: ${it.javaClass.simpleName}") }.getOrNull()

    /** The record the user has not been told about yet, if it still exists. */
    fun unreadRecord(context: Context): String? {
        val name = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).getString(KEY_UNREAD, null) ?: return null
        return name.takeIf { File(logDir(context), it).isFile }
    }

    /** For the debug self-test only: forget when the last record was written, so the next check may write one. */
    internal fun forgetLastRecordForSelfTest(context: Context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().remove(KEY_LAST_RECORD_MS).apply()
    }

    fun markRead(context: Context) {
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit().remove(KEY_UNREAD).apply()
    }

    private fun percent(fraction: Double) = "%.0f%%".format(fraction * 100)
}
