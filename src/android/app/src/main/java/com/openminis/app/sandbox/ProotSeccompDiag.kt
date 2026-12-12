package com.openminis.app.sandbox

import android.content.Context
import java.io.File
import java.io.RandomAccessFile

/**
 * [FIX-261030-14] proot's seccomp evidence lines (deps/proot tracee/diag.c,
 * proot 5e59871): whether its seccomp filter was enabled, disabled by
 * PROOT_NO_SECCOMP, or could not be installed, and whether the host trapped a
 * syscall proot voided while the fast path was off.
 *
 * ## Why a file
 *
 * In release builds proot's stderr is merged into the command's stdout
 * (FreshProcessShell, PersistentShell, ShellExecutor), so anything proot
 * printed there would land in the agent's command output. proot writes these
 * lines to [MINIS_PROOT_DIAG_FILE] instead; this object injects the path,
 * reads what was added after each command, logs it and keeps a summary for
 * the [Env] banner, the bug report and Settings. Only where stderr is already
 * a separate pipe (DEV_TOOLS builds of FreshProcessShell and PersistentShell)
 * is the stderr mirror switched on, and [StderrDrain] routes its
 * `[proot_diag] ` prefix to the log.
 */
object ProotSeccompDiag {

    const val FILE_ENV = "MINIS_PROOT_DIAG_FILE"
    const val STDERR_ENV = "MINIS_PROOT_DIAG_STDERR"

    /** Prefix proot puts on the stderr mirror; see [StderrDrain.isProotDebugLine]. */
    const val STDERR_PREFIX = "[proot_diag] "

    private const val TAG = "ProotSeccomp"
    private const val PREFS = "proot_seccomp_diag"
    private const val KEY_STATUS = "status"
    private const val KEY_TRAP = "avoider_trap_seen"

    /** Cut the file back once it is this large; every proot start appends a line. */
    private const val MAX_FILE_BYTES = 64 * 1024L

    // ---- parsing (pure) ------------------------------------------------------

    /** One state of proot's seccomp acceleration. */
    sealed class Status {
        abstract val text: String

        object Enabled : Status() { override val text = "enabled" }
        object DisabledByEnv : Status() { override val text = "disabled by PROOT_NO_SECCOMP" }
        object Unknown : Status() { override val text = "unknown" }

        /** @property errno null for "built without seccomp filter support". */
        data class Unavailable(val errno: Int?, val reason: String) : Status() {
            override val text: String get() = if (errno != null) "unavailable ($errno $reason)" else "unavailable ($reason)"
        }
    }

    /** What one line says. */
    sealed class Event {
        data class StatusLine(val status: Status) : Event()
        object AvoiderTrap : Event()
    }

    private val UNAVAILABLE_ERRNO = Regex("""^proot: seccomp acceleration unavailable \((\d+) (.+)\)$""")
    private val UNAVAILABLE_OTHER = Regex("""^proot: seccomp acceleration unavailable \((.+)\)$""")

    /** Parse one line written by proot; null for anything else. */
    fun parseLine(raw: String): Event? {
        val line = raw.trim().removePrefix(STDERR_PREFIX)
        when (line) {
            "proot: seccomp acceleration enabled (mode 2)" -> return Event.StatusLine(Status.Enabled)
            "proot: seccomp acceleration disabled by PROOT_NO_SECCOMP" -> return Event.StatusLine(Status.DisabledByEnv)
        }
        UNAVAILABLE_ERRNO.matchEntire(line)?.let {
            return Event.StatusLine(Status.Unavailable(it.groupValues[1].toInt(), it.groupValues[2]))
        }
        UNAVAILABLE_OTHER.matchEntire(line)?.let {
            return Event.StatusLine(Status.Unavailable(null, it.groupValues[1]))
        }
        if (line.startsWith("proot: trapped syscall -1 (SYSCALL_AVOIDER) with seccomp acceleration off")) {
            return Event.AvoiderTrap
        }
        return null
    }

    /**
     * The current state: the LAST status line, in line order (FIX-261031-12).
     *
     * Every proot start writes one status line, and different starts may say
     * different things - compatibility mode starts proot with PROOT_NO_SECCOMP
     * after earlier starts reported enabled or unavailable. This used to keep
     * every kind and rank them (unavailable > enabled > disabled), so once a
     * device had switched to compatibility mode the banner, the bug report and
     * Settings still showed the old "unavailable" or "enabled" for as long as
     * that line was remembered: they described a past start, not the proot
     * that runs now. The last line is the one that does. Unknown lines are
     * ignored and change nothing; the syscall -1 trap is sticky, as before.
     */
    data class Summary(
        val last: Status? = null,
        val avoiderTrapSeen: Boolean = false,
    ) {
        val primary: Status
            get() = last ?: Status.Unknown

        fun with(event: Event): Summary = when (event) {
            Event.AvoiderTrap -> copy(avoiderTrapSeen = true)
            is Event.StatusLine -> if (event.status == Status.Unknown) this else copy(last = event.status)
        }

        /** The [Env] banner's line, e.g. `proot seccomp: enabled | syscall -1 trap: not seen`. */
        fun bannerLine(): String =
            "proot seccomp: ${primary.text} | syscall -1 trap: ${if (avoiderTrapSeen) "seen" else "not seen"}"

        /** The bug report / feedback value. */
        fun reportValue(): String = primary.text + if (avoiderTrapSeen) ", syscall -1 trap seen" else ""
    }

    /** Fold [lines] into [start]; unknown lines are ignored, repeats change nothing. */
    fun summarize(lines: Sequence<String>, start: Summary = Summary()): Summary =
        lines.mapNotNull(::parseLine).fold(start) { acc, e -> acc.with(e) }

    // ---- device side ---------------------------------------------------------

    @Volatile
    private var appContext: Context? = null

    @Volatile
    private var summary = Summary()

    private var readOffset = 0L

    /** The file proot appends to. */
    fun file(context: Context): File = File(context.filesDir, "diagnostics/proot-seccomp.log")

    /** Load the last known summary. Safe to call more than once. */
    fun init(context: Context) {
        val ctx = context.applicationContext
        if (appContext != null) return
        appContext = ctx
        runCatching { file(ctx).parentFile?.mkdirs() }
        summary = runCatching {
            val p = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val stored = p.getString(KEY_STATUS, null)
            val start = Summary(avoiderTrapSeen = p.getBoolean(KEY_TRAP, false))
            if (stored == null) start else summarize(sequenceOf(stored), start)
        }.getOrDefault(Summary())
        collect()
    }

    val current: Summary get() = summary

    /**
     * Put the diagnostics variables into a proot spawn's environment.
     * [stderrSeparated]: whether this spawn reads proot's stderr on its own
     * pipe through [StderrDrain]; only then may the mirror be on.
     */
    fun applyEnv(env: MutableMap<String, String>, stderrSeparated: Boolean) {
        val ctx = appContext ?: return
        env[FILE_ENV] = file(ctx).absolutePath
        if (stderrSeparated && com.openminis.app.BuildConfig.DEV_TOOLS) env[STDERR_ENV] = "1"
    }

    /**
     * Read what proot appended since the last call, log each new line and
     * update the summary. Cheap when nothing changed (one stat).
     */
    @Synchronized
    fun collect() {
        val ctx = appContext ?: return
        val f = file(ctx)
        val length = runCatching { f.length() }.getOrDefault(0L)
        if (length < readOffset) readOffset = 0L // cut back by us or someone else
        if (length == readOffset) return
        val text = runCatching {
            RandomAccessFile(f, "r").use { raf ->
                raf.seek(readOffset)
                val buf = ByteArray((length - readOffset).toInt())
                raf.readFully(buf)
                String(buf, Charsets.UTF_8)
            }
        }.getOrNull() ?: return
        // Only whole lines; a line still being written is read next time.
        val end = text.lastIndexOf('\n')
        if (end < 0) return
        readOffset += text.substring(0, end + 1).toByteArray(Charsets.UTF_8).size
        val lines = text.substring(0, end).lineSequence().filter { it.isNotBlank() }.toList()
        lines.forEach { com.openminis.app.logging.AppLogger.info(TAG, it) }
        val next = summarize(lines.asSequence(), summary)
        if (next != summary) {
            summary = next
            persist(ctx, next)
        }
        if (readOffset >= MAX_FILE_BYTES) {
            runCatching { f.writeText("") }
            readOffset = 0L
        }
    }

    private fun persist(ctx: Context, s: Summary) {
        // The status as proot's own line, so init() parses it back the same way.
        val line = when (val p = s.primary) {
            Status.Enabled -> "proot: seccomp acceleration enabled (mode 2)"
            Status.DisabledByEnv -> "proot: seccomp acceleration disabled by PROOT_NO_SECCOMP"
            is Status.Unavailable -> "proot: seccomp acceleration ${p.text}"
            Status.Unknown -> null
        }
        runCatching {
            ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                .putString(KEY_STATUS, line)
                .putBoolean(KEY_TRAP, s.avoiderTrapSeen)
                .apply()
        }
    }
}
