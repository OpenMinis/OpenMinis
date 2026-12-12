package com.openminis.app.sandbox

/**
 * [T-android-seccomp-selfheal / GH#186] Decide when a proot child's death looks
 * like the host kernel's seccomp fast path miscompiling our syscall filter,
 * and should be retried once with `PROOT_NO_SECCOMP=1`.
 *
 * ## Why this exists
 *
 * GH#186: on one reporter's ARM64 device, `/bin/true` and `uname` run fine
 * inside the Alpine rootfs but `apk --version` dies instantly with SIGBUS and
 * `apk update` with SIGSEGV. We could not reproduce it: on a Pixel 6 the very
 * same bytes (rootfs binaries verified byte-identical to the shipped tarball)
 * with the very same argv run `apk update` to completion. So the fault is not
 * in what we ship — it is in how the host kernel handles proot's
 * ptrace+seccomp interaction, which is exactly the class of bug proot itself
 * documents a workaround for: `PROOT_NO_SECCOMP=1` (see
 * deps/proot/src/tracee/event.c:97 and deps/proot/src/cli/cli.c:140, and
 * upstream's "Add PR_epoll_wait SIGSYS handler" for a kernel that mis-fires the
 * same way).
 *
 * The symptom distribution is the tell: `apk` is the **only dynamically linked
 * program** in the minirootfs — `/bin/true` and `uname` are busybox symlinks.
 * That points at the dynamic-loading/mmap path under ptrace, not at file
 * content, and it means any dynamically linked guest binary can be hit, not
 * just apk. Hence this is applied at the sandbox launch layer rather than
 * special-cased for apk.
 *
 * ## Why gate on "early" rather than retrying every signal death
 *
 * A retry is only safe when the crash cannot have had side effects the user
 * would not want repeated. A guest program that runs for a while and *then*
 * segfaults may already have written files, mutated the rootfs, or sent
 * network traffic; re-running it could double those effects, and its crash is
 * far more likely to be a genuine bug in that program than a host-kernel
 * quirk. The GH#186 signature is the opposite: death is effectively immediate,
 * during dynamic linking, before `main()` can do anything observable.
 *
 * So the trigger is deliberately narrow — **fatal signal AND died early AND
 * produced no output**. Normal non-zero exits (a failing build, `grep` finding
 * nothing, a user's own buggy program) never qualify, which is the safety
 * boundary the fix requires: this must not silently re-run arbitrary user
 * commands.
 */
object SeccompFallbackPolicy {

    /** Env var proot reads to skip installing its seccomp filter. */
    const val NO_SECCOMP_ENV = "PROOT_NO_SECCOMP"
    const val NO_SECCOMP_VALUE = "1"

    /**
     * [FIX-261030-12] Env var that tells proot the host checks seccomp AFTER
     * the ptrace syscall-entry stop (Linux >= 4.8). Without the seccomp fast
     * path proot never learns that order (deps/proot/src/tracee/event.c:552
     * only runs on a PTRACE_EVENT_SECCOMP), so `seccomp_after_ptrace_enter`
     * stays false (event.c:379). Every syscall proot voids (chdir, getcwd,
     * the fake_netlink and native_offload replies) then reaches the APP's
     * seccomp filter as syscall -1, which Android traps with SIGSYS; proot
     * does not suppress that SIGSYS (event.c:503, :658) and its SIGSYS
     * handler answers -ENOSYS (tracee/seccomp.c:561). Reproduced under a
     * trap-unknown filter: PROOT_NO_SECCOMP=1 alone -> "can't cd to /tmp:
     * Function not implemented"; adding this variable -> cd, pwd, ip addr,
     * link2symlink and -0 all work. So it always travels with [NO_SECCOMP_ENV].
     */
    const val ASSUME_NEW_SECCOMP_ENV = "PROOT_ASSUME_NEW_SECCOMP"

    /**
     * Whether a kernel checks seccomp after the ptrace entry stop. Linux 4.8
     * moved it there; a HongMeng kernel counts as new because the HarmonyOS
     * report's own ENOSYS on voided syscalls only happens with that order.
     * Unparsable releases count as new: every kernel Android 10+ ships is.
     */
    fun kernelHasNewSeccompOrder(osRelease: String?, hongMengKernel: Boolean): Boolean {
        if (hongMengKernel) return true
        val m = Regex("""^(\d+)\.(\d+)""").find(osRelease?.trim().orEmpty()) ?: return true
        val major = m.groupValues[1].toInt()
        val minor = m.groupValues[2].toInt()
        return major > 4 || (major == 4 && minor >= 8)
    }

    /**
     * The variables a proot started without its seccomp fast path needs:
     * [NO_SECCOMP_ENV], plus [ASSUME_NEW_SECCOMP_ENV] on a new-order kernel.
     * Every spawn site sets these through [applyNoSeccomp] rather than the
     * first variable alone.
     */
    fun noSeccompEnv(newSeccompOrder: Boolean): Map<String, String> =
        if (newSeccompOrder) {
            mapOf(NO_SECCOMP_ENV to NO_SECCOMP_VALUE, ASSUME_NEW_SECCOMP_ENV to "1")
        } else {
            mapOf(NO_SECCOMP_ENV to NO_SECCOMP_VALUE)
        }

    /** This device's [kernelHasNewSeccompOrder], read once. */
    private val deviceNewSeccompOrder: Boolean by lazy {
        val hongMeng = runCatching { java.io.File("/proc/version").readText() }.getOrNull()
            ?.contains("HongMeng", ignoreCase = true) == true
        kernelHasNewSeccompOrder(System.getProperty("os.version"), hongMeng)
    }

    /** Put [noSeccompEnv] for this device into a spawn's environment. */
    fun applyNoSeccomp(env: MutableMap<String, String>) {
        env.putAll(noSeccompEnv(deviceNewSeccompOrder))
    }

    /**
     * Upper bound on "died during startup". Generous on purpose: a cold
     * dynamic link of apk pulling in libcrypto/libssl on a slow device is
     * still far under a second, while any program that ran long enough to do
     * real work is well past it. Raising this trades safety (re-running a
     * command that had side effects) for coverage, so it stays conservative.
     */
    const val EARLY_DEATH_MS = 1_500L

    /**
     * Shell/waitpid convention: a process killed by signal N reports 128+N.
     *
     * - 135 = 128+7  SIGBUS  — the reported `apk --version` failure
     * - 139 = 128+11 SIGSEGV — the reported `apk update` / `apk add` failure
     * - 132 = 128+4  SIGILL  — same family: a mis-mapped/mis-restarted text
     *   segment lands on garbage instructions just as easily as on a bad
     *   address, so it is treated identically.
     * - 159 = 128+31 SIGSYS  — the seccomp filter itself killing the child.
     *   This is the most direct evidence of the suspected cause.
     *
     * Deliberately NOT included: SIGKILL (137) and SIGTERM (143), which are
     * how *we* stop a shell (timeouts, cancellation, [ShellExecutor.destroyCurrent],
     * Android low-memory kills). Retrying those would fight the caller's own
     * cancellation and re-run work the user just aborted. SIGABRT (134) is also
     * excluded: that is a program calling abort() on itself — a real bug in the
     * guest program, not a syscall-translation failure.
     */
    val RETRYABLE_EXIT_CODES = setOf(132, 135, 139, 159)

    /**
     * True when [exitCode] indicates death by one of the [RETRYABLE_EXIT_CODES]
     * signals, the process lived less than [EARLY_DEATH_MS], and it emitted no
     * output.
     *
     * The no-output condition matters as much as the timing: a program that
     * already printed something has begun executing its own logic, so its
     * crash is attributable to the program rather than to the loader. It also
     * keeps the retry from duplicating any output the caller already surfaced.
     *
     * @param exitCode process exit status, or null if it could not be observed
     *   (never retryable — we cannot tell what happened).
     * @param durationMs wall-clock time from spawn to exit.
     * @param producedOutput whether the child wrote anything to stdout/stderr.
     * @param alreadyRetried set once a retry has been spent, so this can only
     *   fire once per command (no retry loops).
     */
    fun shouldRetryWithoutSeccomp(
        exitCode: Int?,
        durationMs: Long,
        producedOutput: Boolean,
        alreadyRetried: Boolean,
    ): Boolean {
        if (alreadyRetried) return false
        if (producedOutput) return false
        if (exitCode == null || exitCode !in RETRYABLE_EXIT_CODES) return false
        return durationMs < EARLY_DEATH_MS
    }

    /** Human-readable signal name for diagnostics; null when not a tracked code. */
    fun signalName(exitCode: Int?): String? = when (exitCode) {
        132 -> "SIGILL"
        135 -> "SIGBUS"
        139 -> "SIGSEGV"
        159 -> "SIGSYS"
        else -> null
    }

    /**
     * One-line diagnostic emitted when the fallback fires. Greppable on
     * purpose: when a GH#186 reporter sends a log back, the presence of
     * `[proot-retry]` is what confirms this path was taken, and the absence of
     * it rules the seccomp hypothesis out rather than leaving it open.
     */
    fun retryLogLine(exitCode: Int?, durationMs: Long, what: String): String {
        val sig = signalName(exitCode) ?: "signal"
        return "[proot-retry] detected early $sig (exit=$exitCode) after ${durationMs}ms " +
            "in $what — retrying once with $NO_SECCOMP_ENV=$NO_SECCOMP_VALUE (GH#186)"
    }

    // ---- [FIX-261030-09] ENOSYS storm ---------------------------------------
    //
    // HarmonyOS 7 / HongMeng kernel report: every chdir() and getcwd() in the
    // sandbox returned ENOSYS, apk failed with "Error loading shared library
    // libssl.so.3: Function not implemented", and commands crashed with
    // SIGSEGV - while static busybox cat/ls/mkdir worked. Nothing above fires
    // for that: the commands print an error and exit normally, they are not
    // killed instantly and silently.
    //
    // Why chdir/getcwd ENOSYS points at proot's seccomp path: proot emulates
    // both entirely. At syscall entry it replaces the syscall number with
    // SYSCALL_AVOIDER (-1 on arm64), which the kernel answers with -ENOSYS,
    // and only at syscall EXIT does it overwrite that result with 0 or the
    // path length (deps/proot/src/syscall/enter.c PR_getcwd / PR_chdir,
    // syscall/exit.c PR_getcwd / PR_chdir). Both are FILTER_SYSEXIT entries
    // of the seccomp filter (syscall/seccomp.c proot_sysnums), so under the
    // seccomp fast path proot only sees that exit if the kernel delivers the
    // syscall-exit stop after PTRACE_EVENT_SECCOMP (tracee/event.c, the
    // ENABLED branch). A real Linux kernel never returns ENOSYS for chdir; the
    // raw -ENOSYS of a voided syscall reaching the guest means that exit was
    // lost, and once proot's enter/exit parity is off, later syscalls get the
    // wrong stage's handling - voided ones fail with ENOSYS, others get a
    // stale result such as a getcwd length in place of an mmap address, which
    // is the SIGSEGV. PROOT_NO_SECCOMP=1 drops the seccomp events and leaves
    // plain PTRACE_SYSCALL entry/exit stops, the path that does not depend on
    // that ordering.
    //
    // [FIX-261030-12] Audit correction: the same ENOSYS also appears when
    // proot runs WITHOUT its seccomp filter on a new-order kernel whose app
    // filter traps syscall -1 (see [ASSUME_NEW_SECCOMP_ENV]) - which is what
    // HarmonyOS shows if proot's filter never got installed there. So the
    // compatibility mode is PROOT_NO_SECCOMP=1 *with* PROOT_ASSUME_NEW_SECCOMP=1,
    // and a storm is acted on only after [PROBE_COMMAND] shows the mode fixes
    // it ([probeVerdict]).

    /** How strongly one command's output points at the proot seccomp path. */
    enum class EnosysEvidence {
        /** No ENOSYS in the output. */
        NONE,

        /**
         * ENOSYS from something a real kernel might genuinely not implement
         * (an inotify or io_uring call, a new syscall on an old kernel).
         */
        WEAK,

        /**
         * ENOSYS from a syscall proot emulates itself (chdir, fchdir, getcwd),
         * from the dynamic loader before the program started, from execve,
         * or ENOSYS followed by a crash. None of these happens on a working
         * kernel+proot pair.
         */
        STRONG,
    }

    /**
     * Consecutive-failure score at which the storm is declared. A STRONG
     * command scores 2 (it fires alone); a WEAK one scores 1, so two in a row
     * are needed - one stray "Function not implemented" from a tool probing
     * an optional syscall must not flip the whole device's mode.
     */
    const val ENOSYS_STORM_THRESHOLD = 2

    private val ENOSYS_TEXT = Regex("""Function not implemented|\bENOSYS\b""", RegexOption.IGNORE_CASE)

    /**
     * Context words that make an ENOSYS line STRONG: the emulated cwd
     * syscalls and the shells' own wording for them, musl's loader errors,
     * and exec failures.
     */
    /**
     * [FIX-261030-12] Proot fingerprints: an ENOSYS line counts as STRONG only
     * when the same line names something a real Linux kernel never answers
     * ENOSYS for. chdir/fchdir/getcwd and the shells' cd/pwd wording are
     * syscalls proot voids and emulates; musl's loader errors and exec
     * failures come from open/mmap/execve, which every kernel implements.
     * A user program's own ENOSYS ("OSError: [Errno 38] Function not
     * implemented", an inotify tool) names none of them and stays WEAK.
     */
    private val STRONG_CONTEXT = Regex(
        """\b(getcwd|chdir|fchdir)\b|can't cd to|(^|\s|:)(cd|pwd): |Error loading shared library \S+: Function not implemented|""" +
            """Error relocating \S+: |\bexecve?\b""",
        RegexOption.IGNORE_CASE,
    )

    /** proot's own report of a tracee killed by a signal (tracee/event.c:413). */
    private val TRACEE_SIGNAL_DEATH = Regex("""vpid \d+: terminated with signal \d+""")

    /** Exit statuses that never count: timeouts and our own stops/kills. */
    private val NOT_A_FAILURE = setOf(124, 130, 137, 143)

    /**
     * Classify one command's [output] and [exitCode]. Successful commands
     * score NONE whatever they print: `cd /x || true` printing an error is the
     * user's choice to ignore it, and a storm is about commands failing.
     */
    fun enosysEvidence(exitCode: Int?, output: String): EnosysEvidence {
        if (exitCode == null || exitCode == 0 || exitCode in NOT_A_FAILURE) return EnosysEvidence.NONE
        val lines = output.lineSequence().filter { ENOSYS_TEXT.containsMatchIn(it) }.toList()
        if (lines.isEmpty()) return EnosysEvidence.NONE
        if (lines.any { STRONG_CONTEXT.containsMatchIn(it) }) return EnosysEvidence.STRONG
        // ENOSYS and then the tracee dies on a signal: proot's register state
        // went wrong, not a program that merely lacks a syscall.
        if (exitCode in RETRYABLE_EXIT_CODES || TRACEE_SIGNAL_DEATH.containsMatchIn(output)) {
            return EnosysEvidence.STRONG
        }
        return EnosysEvidence.WEAK
    }

    /**
     * Score of one piece of evidence.
     *
     * [FIX-261030-12] WEAK scores 0 off HongMeng: a user's own program can
     * genuinely hit ENOSYS any number of times in a row, and text alone must
     * never move the device to the slower mode. On a HongMeng kernel WEAK
     * scores 1, so two in a row are needed. Either way the storm only starts
     * the probe ([probeVerdict]); the probe decides.
     */
    fun enosysScore(evidence: EnosysEvidence, hongMengKernel: Boolean): Int = when (evidence) {
        EnosysEvidence.NONE -> 0
        EnosysEvidence.WEAK -> if (hongMengKernel) 1 else 0
        EnosysEvidence.STRONG -> 2
    }

    /**
     * Counts ENOSYS failures in a row for one shell (one chat session on the
     * fresh-process path). Any command without ENOSYS evidence resets it, so
     * the threshold means "consecutive", not "ever". Thread-safe: a session
     * can run several commands at once.
     */
    class EnosysStormTracker(private val hongMengKernel: Boolean = false) {
        private var score = 0

        /** Record one finished command; true once the storm threshold is reached (and resets). */
        @Synchronized
        fun record(exitCode: Int?, output: String): Boolean {
            val add = enosysScore(enosysEvidence(exitCode, output), hongMengKernel)
            if (add == 0) {
                score = 0
                return false
            }
            score += add
            if (score < ENOSYS_STORM_THRESHOLD) return false
            score = 0
            return true
        }
    }

    /**
     * Commands that change nothing when they run, by first word. A storm
     * retry re-runs the command, so only these (or a command that provably
     * never started, see [isSafeToRerun]) are re-run automatically.
     */
    private val READ_ONLY_COMMANDS = setOf(
        "cd", "pwd", "ls", "cat", "head", "tail", "stat", "readlink", "realpath", "file",
        "which", "type", "command", "echo", "printf", "true", "false", "test", "[",
        "uname", "id", "whoami", "env", "printenv", "grep", "egrep", "fgrep", "wc",
        "md5sum", "sha1sum", "sha256sum", "du", "df", "ldd", "scanelf", "busybox",
    )

    /** apk subcommands that only read the database. */
    private val READ_ONLY_APK = setOf("--version", "-V", "info", "search", "list", "policy", "stats", "dot")

    /**
     * True when re-running [command] once cannot repeat a side effect.
     *
     * Either the output shows nothing ran at all - every failure is the
     * dynamic loader refusing to start the program, and there is no other
     * output - or the command is a chain of read-only programs with no
     * redirection, substitution or background job. Anything else (a build, a
     * download, `mkdir x && cd x`) is not re-run; the mode switch still
     * happens, and the caller is told to run the command again.
     */
    fun isSafeToRerun(command: String, output: String): Boolean {
        val outLines = output.lines().filter { it.isNotBlank() }
        if (outLines.isNotEmpty() && outLines.all { LOADER_FAILURE.containsMatchIn(it) || EXIT_SUFFIX.matches(it.trim()) }) {
            return true
        }
        if (command.isBlank()) return false
        // Redirection, substitution, subshells, background jobs, heredocs:
        // any of them can write or run something not on the list.
        if (command.any { it in ">`(){}" }) return false
        if (Regex("""(?<!&)&(?!&)""").containsMatchIn(command)) return false
        val segments = command.split(Regex("""&&|\|\||[;|\n]""")).map { it.trim() }.filter { it.isNotEmpty() }
        if (segments.isEmpty()) return false
        return segments.all { segmentIsReadOnly(it) }
    }

    private val LOADER_FAILURE = Regex("""Error loading shared library|Error relocating""")
    private val EXIT_SUFFIX = Regex("""^\(?exit (code|status)[: ]*-?\d+\)?$""", RegexOption.IGNORE_CASE)

    private fun segmentIsReadOnly(segment: String): Boolean {
        val words = segment.split(Regex("""\s+""")).filter { it.isNotEmpty() }
        // Skip leading VAR=value assignments.
        val rest = words.dropWhile { Regex("""^[A-Za-z_][A-Za-z0-9_]*=.*""").matches(it) }
        val first = rest.firstOrNull() ?: return false
        val name = first.substringAfterLast('/')
        if (name == "apk") return rest.getOrNull(1) in READ_ONLY_APK
        if (name == "busybox") return rest.size >= 2 && segmentIsReadOnly(rest.drop(1).joinToString(" "))
        return name in READ_ONLY_COMMANDS
    }

    // ---- [FIX-261030-12] self-check probe ----------------------------------

    /**
     * Run once under each mode when a storm fires. `cd` and busybox's
     * `/bin/pwd` go through chdir and getcwd, the two syscalls proot voids
     * and emulates; `apk --version` loads libssl/libcrypto through musl's
     * loader. All three are in every Alpine minirootfs (apk only when it was
     * not removed, hence the guard). Tens of milliseconds on a desktop.
     */
    const val PROBE_COMMAND = "cd /tmp && /bin/pwd && { [ ! -x /sbin/apk ] || /sbin/apk --version; }"

    /** Probe timeout: far above its runtime, far below a command's. */
    const val PROBE_TIMEOUT_MS = 20_000L

    /**
     * [FIX-261031-11, GH #424 #425 #427] proot's own assertion in the
     * PTRACE_EVENT_SECCOMP branch of tracee/event.c (the "skipping
     * PTRACE_EVENT_SECCOMP for already handled sysenter" case): bionic prints
     * `./tracee/event.c:<line>: int handle_tracee_event(Tracee *, int):
     * assertion "tracee->restart_how != PTRACE_CONT" failed` and proot aborts.
     * Reported on a 6.6 kernel when the sandbox read a mounted external folder
     * (Android's FUSE-backed storage), after which even `echo` crashed at
     * random. That branch exists only on the seccomp fast path, so
     * [NO_SECCOMP_ENV] cannot reach it.
     *
     * Unlike ENOSYS text this needs no probe: no program but proot prints this
     * line in this form, and it is intermittent, so a probe would most likely
     * pass and call it a false alarm. A failed command is required, so
     * `cat`-ing a log that quotes it changes nothing. The gap before
     * "assertion" may hold a line break: a terminal or a paste can wrap it.
     */
    private val SECCOMP_PATH_ASSERTION =
        Regex("""tracee/event\.c:\d+:[^"]{0,200}assertion "tracee->restart_how != PTRACE_CONT" failed""")

    fun isSeccompPathAssertion(exitCode: Int?, output: String): Boolean =
        exitCode != null && exitCode != 0 && SECCOMP_PATH_ASSERTION.containsMatchIn(output)

    /** One-line log when the assertion switches the mode; greppable as `[proot-retry]`. */
    fun assertionSwitchLogLine(what: String, rerun: Boolean): String =
        "[proot-retry] proot seccomp-path assertion in $what - switching to $NO_SECCOMP_ENV=$NO_SECCOMP_VALUE" +
            (if (rerun) " and re-running the command once" else "; command not re-run (may have side effects)") +
            " (FIX-261031-11)"

    /** Whether [output] contains ENOSYS in either spelling. */
    fun hasEnosysText(output: String): Boolean = ENOSYS_TEXT.containsMatchIn(output)

    /** True when the probe ran clean: exit 0, `/tmp` printed, no ENOSYS anywhere. */
    fun probePasses(exitCode: Int?, output: String): Boolean =
        exitCode == 0 &&
            output.lineSequence().firstOrNull()?.trim() == "/tmp" &&
            !ENOSYS_TEXT.containsMatchIn(output)

    /** What the two probes say about a storm. */
    enum class ProbeVerdict {
        /** The probe works on the fast path: the ENOSYS came from the user's program. Change nothing. */
        FALSE_ALARM,

        /** Fails on the fast path with ENOSYS, works in compatibility mode: switch and remember. */
        CONFIRMED,

        /** Fails with ENOSYS in both modes: compatibility mode is no fix here. */
        INEFFECTIVE,

        /** Fails on the fast path but not with ENOSYS (rootfs damage, a timeout): decide nothing. */
        INCONCLUSIVE,
    }

    /**
     * Decide from the fast-path probe and, when it failed, the
     * compatibility-mode probe (null when it was not run).
     */
    fun probeVerdict(
        fastExit: Int?,
        fastOutput: String,
        compatExit: Int?,
        compatOutput: String?,
    ): ProbeVerdict {
        if (probePasses(fastExit, fastOutput)) return ProbeVerdict.FALSE_ALARM
        if (!ENOSYS_TEXT.containsMatchIn(fastOutput)) return ProbeVerdict.INCONCLUSIVE
        if (compatOutput != null && probePasses(compatExit, compatOutput)) return ProbeVerdict.CONFIRMED
        return ProbeVerdict.INEFFECTIVE
    }

    /** One-line log when the storm fires; greppable as `[proot-retry]` like [retryLogLine]. */
    fun enosysRetryLogLine(what: String, rerun: Boolean): String =
        "[proot-retry] ENOSYS storm in $what, confirmed by the probe — switching to $NO_SECCOMP_ENV=$NO_SECCOMP_VALUE" +
            (if (rerun) " and re-running the command once" else "; command not re-run (may have side effects)") +
            " (FIX-261030-09, FIX-261030-12)"
}
