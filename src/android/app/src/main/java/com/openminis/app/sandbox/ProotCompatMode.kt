package com.openminis.app.sandbox

import android.content.Context
import com.openminis.app.sandbox.offload.OsCompat

/**
 * [FIX-261030-09] Device-wide memory of whether proot must run without its
 * seccomp fast path (`PROOT_NO_SECCOMP=1`, with `PROOT_ASSUME_NEW_SECCOMP=1`
 * on new-order kernels - see [SeccompFallbackPolicy.applyNoSeccomp]).
 *
 * ## Why device-wide and persisted
 *
 * The per-command retries in [SeccompFallbackPolicy] fix one command. The
 * HarmonyOS 7 report needs more: on that kernel EVERY command that changes
 * directory or loads a shared library fails, so rediscovering the problem on
 * each command would cost a broken result each time. Once a storm is
 * confirmed, every later proot spawn (fresh-process commands, the warm shell,
 * ShellExecutor, the interactive terminal) starts in compatibility mode, and
 * the choice survives a restart: the kernel does not change between launches.
 *
 * ## Why only after the probe, and why it can be undone
 *
 * [FIX-261030-12] The mode is a whole-process switch read once at proot
 * start, and it is slower (1.3x for an apk install, up to 30x for tiny
 * read/write loops, measured in the audit). So the text of a command's output
 * never switches it: [ProotRetryFlow] runs [SeccompFallbackPolicy.PROBE_COMMAND]
 * in both modes first and only a probe that fails on the fast path and passes
 * in compatibility mode switches ([recordConfirmed]). A probe that fails both
 * ways records [State.ineffective] so the device never flip-flops, and the
 * user can undo either from Settings ([reset]).
 *
 * ## Ineffective: this process first, permanent on the second time
 *
 * [FIX-261031-12] One probe that failed in compatibility mode used to turn the
 * mode off for good, and a later CONFIRMED probe then printed "Switched the
 * sandbox to compatibility mode" although nothing switched - on every storm,
 * since a CONFIRMED probe is no false alarm. Now an ineffective probe turns
 * the mode off for THIS process only ([ineffectiveThisProcess]: no more
 * probes, the fast path), and counts it ([State.ineffectiveCount],
 * persisted). The next process may try again; the [MAX_INEFFECTIVE]-th
 * ineffective probe makes it permanent as before. The notes only claim a
 * switch that happened ([recordConfirmed] returns whether it did).
 */
object ProotCompatMode {

    private const val PREFS = "proot_compat"
    private const val KEY_FORCED = "no_seccomp_forced"
    private const val KEY_SINCE = "no_seccomp_since"
    private const val KEY_REASON = "no_seccomp_reason"
    private const val KEY_INEFFECTIVE = "no_seccomp_ineffective"
    private const val KEY_INEFFECTIVE_COUNT = "no_seccomp_ineffective_count"

    /**
     * [FIX-261030-12] Probes after a false alarm cost two proot spawns each.
     * A user's program that keeps printing proot-looking ENOSYS lines gets
     * this many per process, then storms are only logged.
     */
    const val MAX_FALSE_ALARMS_PER_PROCESS = 2

    /**
     * [FIX-261031-12] Ineffective probes, across processes, before the mode
     * is turned off for good. The first one only turns it off for the process
     * that saw it.
     */
    const val MAX_INEFFECTIVE = 2

    /** Persisted state; transitions are pure so they can be unit tested. */
    data class State(
        val forced: Boolean = false,
        val sinceMs: Long = 0L,
        val reason: String = "",
        val ineffective: Boolean = false,
        /** [FIX-261031-12] Ineffective probes so far; [ineffective] once it reaches [MAX_INEFFECTIVE]. */
        val ineffectiveCount: Int = 0,
    ) {
        /** Whether new proot processes start in compatibility mode. */
        val useNoSeccomp: Boolean get() = forced && !ineffective

        /** Anything other than the default, i.e. what Settings offers to reset. */
        val isNonDefault: Boolean get() = forced || ineffective || ineffectiveCount > 0

        /** The probe confirmed compatibility mode fixes the storm: switch, unless already decided. */
        fun onConfirmed(nowMs: Long, why: String): State =
            if (ineffective || forced) this else copy(forced = true, sinceMs = nowMs, reason = why)

        /**
         * The probe failed in compatibility mode too. Counted; only the
         * [MAX_INEFFECTIVE]-th makes the mode permanently off (the caller
         * turns it off for its own process either way).
         */
        fun onIneffective(nowMs: Long, why: String): State {
            if (ineffective) return this
            val count = ineffectiveCount + 1
            if (count < MAX_INEFFECTIVE) return copy(ineffectiveCount = count)
            return if (forced) copy(ineffective = true, ineffectiveCount = count)
            else copy(ineffective = true, ineffectiveCount = count, sinceMs = nowMs, reason = why)
        }

        /** One line for logs and bug reports. */
        fun describe(): String = when {
            ineffective ->
                "compatibility mode (PROOT_NO_SECCOMP=1) did not fix \"$reason\" on this device; seccomp fast path"
            forced -> "compatibility mode (PROOT_NO_SECCOMP=1) since ${java.time.Instant.ofEpochMilli(sinceMs)} after \"$reason\"" +
                ineffectiveSuffix()
            else -> "seccomp fast path (default)" + ineffectiveSuffix()
        }

        private fun ineffectiveSuffix(): String =
            if (ineffectiveCount > 0) "; probe failed in compatibility mode $ineffectiveCount of $MAX_INEFFECTIVE time(s)" else ""
    }

    @Volatile
    private var state = State()

    @Volatile
    private var appContext: Context? = null

    @Volatile
    private var falseAlarms = 0

    /**
     * [FIX-261031-12] An ineffective probe was seen in this process: the fast
     * path and no more probes until the app restarts.
     */
    @Volatile
    private var ineffectiveThisProcess = false

    /** Load the persisted state. Safe to call more than once. */
    fun init(context: Context) {
        val ctx = context.applicationContext
        appContext = ctx
        state = runCatching {
            val p = ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            State(
                forced = p.getBoolean(KEY_FORCED, false),
                sinceMs = p.getLong(KEY_SINCE, 0L),
                reason = p.getString(KEY_REASON, "").orEmpty(),
                ineffective = p.getBoolean(KEY_INEFFECTIVE, false),
                ineffectiveCount = p.getInt(KEY_INEFFECTIVE_COUNT, 0),
            )
        }.getOrDefault(State())
    }

    val current: State get() = state

    /** Whether a proot process started now should run in compatibility mode. */
    val useNoSeccomp: Boolean get() = state.useNoSeccomp && !ineffectiveThisProcess

    /**
     * Whether a storm may still start a probe in this process. Never after an
     * ineffective probe - in this process, or the [MAX_INEFFECTIVE]-th anywhere -
     * since a probe could not switch anything then and would only cost two
     * proot spawns on every later storm.
     */
    val mayProbe: Boolean
        get() = falseAlarms < MAX_FALSE_ALARMS_PER_PROCESS && !ineffectiveThisProcess && !state.ineffective

    /**
     * The probe (or proot's assertion) confirmed the storm. Returns whether
     * later commands now run in compatibility mode - false when the mode is
     * off on this device or in this process, so callers must not say it
     * switched.
     */
    @Synchronized
    fun recordConfirmed(why: String): Boolean {
        update(state.onConfirmed(System.currentTimeMillis(), why))
        return useNoSeccomp
    }

    /** The probe failed in compatibility mode too. Returns the new state. */
    @Synchronized
    fun recordIneffective(why: String): State {
        ineffectiveThisProcess = true
        return update(state.onIneffective(System.currentTimeMillis(), why))
    }

    /** The probe passed on the current mode: the storm was the user's program. */
    @Synchronized
    fun recordFalseAlarm() {
        falseAlarms++
    }

    /**
     * Test hook: what a new app process sees - the persisted [state] as it is,
     * per-process counters and flags cleared.
     */
    internal fun newProcessForTest() {
        falseAlarms = 0
        ineffectiveThisProcess = false
    }

    /** Settings > Reset: back to the default fast path, forgetting both decisions. */
    @Synchronized
    fun reset(): State {
        falseAlarms = 0
        ineffectiveThisProcess = false
        return update(State())
    }

    private fun update(next: State): State {
        if (next == state) return state
        state = next
        com.openminis.app.logging.AppLogger.warning("ProotCompat", "[proot-compat] ${next.describe()}")
        appContext?.let { ctx ->
            runCatching {
                ctx.getSharedPreferences(PREFS, Context.MODE_PRIVATE).edit()
                    .putBoolean(KEY_FORCED, next.forced)
                    .putLong(KEY_SINCE, next.sinceMs)
                    .putString(KEY_REASON, next.reason)
                    .putBoolean(KEY_INEFFECTIVE, next.ineffective)
                    .putInt(KEY_INEFFECTIVE_COUNT, next.ineffectiveCount)
                    // [FIX-261031-12] commit(), not apply(): the decision must be
                    // on disk before the next proot spawn - or the process dying -
                    // can act on it. Rare (a few writes per device), so the
                    // synchronous write costs nothing that matters.
                    .commit()
            }
        }
        return next
    }

    /**
     * Note shown with a command's output when the switch happens, so the user
     * (and the model) are not left guessing at ENOSYS. English: it goes into
     * the tool result, which the model reads.
     */
    internal fun switchNote(rerun: Boolean, harmony: OsCompat.HarmonyInfo?): String {
        val where = if (harmony?.next == true) " (${harmony.label()})" else ""
        val what = if (rerun) {
            "The command was re-run once in that mode; the output above is from the re-run."
        } else {
            "The command was not re-run automatically because it may have side effects; run it again."
        }
        return "[Minis] This device's kernel compatibility layer$where does not support PRoot's seccomp " +
            "fast path (system calls such as chdir/getcwd returned \"Function not implemented\"). " +
            "Switched the sandbox to compatibility mode (PROOT_NO_SECCOMP=1) for this and later commands; " +
            "commands with many small reads and writes run slower in it. $what " +
            "It can be undone in Settings > Agent Runtime."
    }

    /**
     * [FIX-261031-11, GH #424] Note shown when proot's seccomp-path assertion
     * switched the mode (see [SeccompFallbackPolicy.isSeccompPathAssertion]).
     */
    internal fun assertionSwitchNote(rerun: Boolean): String {
        val what = if (rerun) {
            "The command was re-run once in that mode; the output above is from the re-run."
        } else {
            "The command was not re-run automatically because it may have side effects; run it again."
        }
        return "[Minis] PRoot hit an internal error on its seccomp fast path on this device " +
            "(assertion in tracee/event.c, seen when reading mounted folders). Switched the sandbox to " +
            "compatibility mode (PROOT_NO_SECCOMP=1) for this and later commands; commands with many " +
            "small reads and writes run slower in it. $what It can be undone in Settings > Agent Runtime."
    }

    /** Note shown when compatibility mode itself did not stop the ENOSYS failures. */
    internal fun ineffectiveNote(harmony: OsCompat.HarmonyInfo?): String {
        val where = if (harmony?.next == true) " on ${harmony.label()}" else ""
        return "[Minis] Commands fail with \"Function not implemented\" in PRoot compatibility mode too$where. " +
            "The host system refuses these calls itself, so the sandbox cannot work around it; " +
            "please report this with Settings > Feedback > Submit GitHub Issues."
    }

    /**
     * Lines for exportable diagnostics (bug report, feedback mail, the log
     * banner). Loads the persisted state first when [init] has not run yet.
     */
    fun diagnosticsLines(context: Context): List<String> {
        if (appContext == null) init(context)
        val h = OsCompat.harmonyInfo(context)
        return listOf(
            "HarmonyOS: ${h.label()}${if (h.next) ", NEXT" else ""}",
            "Sandbox mode: ${state.describe()}" +
                if (ineffectiveThisProcess && !state.ineffective) " (fast path in this process after an ineffective probe)" else "",
        )
    }
}
