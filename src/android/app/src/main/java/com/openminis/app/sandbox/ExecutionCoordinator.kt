package com.openminis.app.sandbox

import android.content.Context
import android.util.Log
import com.openminis.app.data.repository.EnvVarRepository
import kotlinx.coroutines.async
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.io.File
import java.util.concurrent.ConcurrentHashMap

/**
 * Manages per-session persistent shell processes.
 *
 * Architecture:
 * - PRootKernel (rootfs + proot binary): global singleton, booted once
 * - PersistentShell: one per sessionId, owns its bind mounts and /bin/sh process
 * - Per-session Mutex: different sessions can run commands concurrently
 * - ConcurrentHashMap: thread-safe shell/mutex registry
 *
 * Concurrency guarantees:
 * - Same session: commands are serialized by the per-session Mutex
 * - Different sessions: run concurrently (each has its own Mutex)
 * - Shell creation: protected by globalLock to prevent duplicate shells
 * - Shell death: detected on next command, shell is recreated with same bind mounts
 */
object ExecutionCoordinator {

    private const val TAG = "ExecutionCoordinator"

    data class CommandResult(
        val output: String,
        val exitCode: Int,
        val durationMs: Long,
        /**
         * [T-android-shell-process-budget] A <system-reminder> for the model
         * when the command waited in [GlobalShellThrottle]'s queue; null when
         * it started at once. Kept apart from [output] so the caller can put
         * it after everything else it appends (exit status, redaction).
         */
        val queueNote: String? = null,
    )

    /**
     * [T-android-shell-fresh-process] Which mechanism runs commands.
     *
     * Defaults to the warm shell so step 1-3 change nothing for users; step 4
     * flips it once the comparison harness shows the two paths agree. Kept
     * mutable so a debug build can switch at runtime without a reinstall,
     * which is how the step-3 comparison is driven.
     */
    @Volatile
    internal var executionStrategy: ShellExecutionStrategy = ShellExecutionStrategy.DEFAULT

    /**
     * [T-android-shell-fresh-process] One PRoot process per command.
     *
     * No lease, no pool slot, no mutex: a command that owns its own process
     * and pipes cannot be interfered with by another, so the serialisation the
     * pooled path needs does not apply. That also means commands in one
     * session now run genuinely concurrently rather than queueing — the
     * behaviour the tool contract already promises ("Each invocation spawns a
     * fresh process — there is no shared terminal session").
     */
    private suspend fun executeFresh(
        sessionId: String,
        command: String,
        timeout: Long,
        lineCallback: ((String) -> Unit)?,
        fsSessionId: String?,
        stopEpoch: Long,
        spawned: java.util.concurrent.atomic.AtomicBoolean,
    ): CommandResult {
        val startTime = System.currentTimeMillis()
        val bindMounts = buildSessionBindMounts(fsSessionId ?: sessionId)
        val envVars = envVarRepository?.allAsDict() ?: emptyMap()

        // [FIX-261027-18] Output text (HeadTailCapture's head/tail cut), exit
        // code, and how many characters the command printed in all.
        suspend fun attempt(noSeccomp: Boolean): Triple<String, Int, Long> {
            val shell = FreshProcessShell(
                context = appContext,
                sessionId = sessionId,
                sessionBindMounts = bindMounts,
                useNoSeccomp = noSeccomp,
            )
            // [T-android-shell-fresh-process] Step 5. Register before running so
            // stopCurrentCommand() can reach this command. A fresh shell is owned
            // by this call frame, unlike a pooled PersistentShell, so without the
            // registry the Stop button would have nothing to kill and a running
            // command would ignore it.
            // [T-android-fresh-shells-concurrent] The inner set is a concurrent
            // key set: it is mutated here and in the finally below under the
            // map's bin lock, but iterated by stopFreshShells() from the Stop /
            // terminate thread WITHOUT that lock, so a plain LinkedHashSet
            // could throw ConcurrentModificationException mid-Stop.
            freshShells.compute(sessionId) { _, existing ->
                (existing ?: newFreshShellSet()).also { it.add(shell) }
            }
            // [FIX-261025-05] Registered first, then checked: a Stop from here
            // on finds this shell and kills it (stop() before spawn makes it
            // return at once), and a Stop that came while the command was still
            // waiting (queue, boot, start-retry backoff, the seccomp retry gap)
            // moved the epoch, so it is not started at all.
            if (stoppedSince(sessionId, stopEpoch)) {
                freshShells.computeIfPresent(sessionId) { _, set ->
                    set.remove(shell)
                    if (set.isEmpty()) null else set
                }
                return Triple(NOT_STARTED_OUTPUT, FreshProcessShell.CANCELLED_EXIT, NOT_STARTED_OUTPUT.length.toLong())
            }
            spawned.set(true)
            return try {
                val (output, exit) = shell.execute(
                    command = command,
                    timeout = timeout,
                    envVars = envVars,
                    lineCallback = lineCallback,
                )
                Triple(output, exit, shell.outputChars)
            } finally {
                freshShells.computeIfPresent(sessionId) { _, set ->
                    set.remove(shell)
                    if (set.isEmpty()) null else set
                }
            }
        }

        // [FIX-261030-12] The GH#186 signal retry and the ENOSYS storm path
        // (probe-confirmed) live in ProotRetryFlow, which pins that the
        // command itself runs at most twice. A device already known to need
        // compatibility mode starts every command in it.
        suspend fun timedAttempt(noSeccomp: Boolean): ProotRetryFlow.Run {
            val t0 = System.currentTimeMillis()
            val (out, exit, chars) = attempt(noSeccomp)
            return ProotRetryFlow.Run(out, exit, chars, System.currentTimeMillis() - t0)
        }
        // The probe is a fixed command with no user variables and no
        // callback: nothing of it reaches the user's output.
        suspend fun probe(noSeccomp: Boolean): ProotRetryFlow.Run {
            val t0 = System.currentTimeMillis()
            val shell = FreshProcessShell(
                context = appContext,
                sessionId = sessionId,
                sessionBindMounts = bindMounts,
                useNoSeccomp = noSeccomp,
            )
            val (out, exit) = shell.execute(
                command = SeccompFallbackPolicy.PROBE_COMMAND,
                timeout = SeccompFallbackPolicy.PROBE_TIMEOUT_MS,
                envVars = emptyMap(),
                lineCallback = null,
            )
            return ProotRetryFlow.Run(out, exit, shell.outputChars, System.currentTimeMillis() - t0)
        }
        val harmony = com.openminis.app.sandbox.offload.OsCompat.harmonyInfo(appContext)
        val tracker = enosysTrackers.getOrPut(sessionId) {
            SeccompFallbackPolicy.EnosysStormTracker(hongMengKernel = harmony.hongMengKernel)
        }
        val flow = ProotRetryFlow(
            compat = ProotCompatModeAdapter,
            tracker = tracker,
            log = { com.openminis.app.logging.AppLogger.warning(TAG, it) },
        )
        val outcome = flow.run(
            command = command,
            why = "ENOSYS storm, ${harmony.label()}",
            attempt = ::timedAttempt,
            probe = ::probe,
            switchNote = { rerun -> ProotCompatMode.switchNote(rerun, harmony) },
            ineffectiveNote = { ProotCompatMode.ineffectiveNote(harmony) },
            assertionNote = { rerun -> ProotCompatMode.assertionSwitchNote(rerun) },
        )
        val rawOutput = outcome.run.output
        val exitCode = outcome.run.exitCode
        val compatNote = outcome.note
        val durationMs = System.currentTimeMillis() - startTime
        // [FIX-261027-18] Already cut to the pre-sanitize size by the capture;
        // sanitize() would cut the head + marker + tail a second time.
        val sanitized = TerminalSanitizer.sanitizeCaptured(rawOutput)
        val truncated = TerminalSanitizer.truncateIfNeeded(sanitized)
        val output = if (exitCode != 0 && exitCode != 124) {
            ShellExitCode.ensureSuffix(truncated, exitCode)
        } else {
            truncated
        }
        return CommandResult(output = output, exitCode = exitCode, durationMs = durationMs, queueNote = compatNote)
    }

    /** [FIX-261030-12] [ProotCompatMode] as [ProotRetryFlow.Compat]. */
    private object ProotCompatModeAdapter : ProotRetryFlow.Compat {
        override val useNoSeccomp: Boolean get() = ProotCompatMode.useNoSeccomp
        override val mayProbe: Boolean get() = ProotCompatMode.mayProbe
        override fun recordConfirmed(why: String): Boolean = ProotCompatMode.recordConfirmed(why)
        override fun recordIneffective(why: String) { ProotCompatMode.recordIneffective(why) }
        override fun recordFalseAlarm() = ProotCompatMode.recordFalseAlarm()
    }

    /** [FIX-261030-09] Per-session ENOSYS storm counters; dropped in [sessionDidTerminate]. */
    private val enosysTrackers = ConcurrentHashMap<String, SeccompFallbackPolicy.EnosysStormTracker>()

    private lateinit var appContext: Context
    var envVarRepository: EnvVarRepository? = null

    /** Thread-safe per-session shell registry. */
    private val shells = ConcurrentHashMap<String, PersistentShell>()

    /**
     * [T-android-shell-fresh-process] Live fresh-process commands per session.
     *
     * A set rather than a single entry: a session runs several commands
     * concurrently (the same reason the warm path holds a pool), and Stop must
     * mean "stop everything this conversation is running", not just the most
     * recent one. Entries are removed in a finally block, so a crashing
     * command cannot leak one.
     */
    private val freshShells = ConcurrentHashMap<String, MutableSet<FreshProcessShell>>()

    /** [T-android-fresh-shells-concurrent] Thread-safe per-session set for [freshShells]. */
    private fun newFreshShellSet(): MutableSet<FreshProcessShell> = ConcurrentHashMap.newKeySet()

    /** Thread-safe per-session mutex registry. */
    private val mutexes = ConcurrentHashMap<String, Mutex>()

    /**
     * [T-android-a11y-helper-mount] dispatch session id -> the session whose
     * `/var/minis` directories its shell binds (fsSessionId), recorded only
     * when they differ (a helper / sub agent sharing its parent's workspace,
     * T-p2-shared-workspace). Dropped in [sessionDidTerminate].
     */
    private val mountedSessionIds = ConcurrentHashMap<String, String>()

    /**
     * [T-android-a11y-helper-mount] The session id whose per-session dirs are
     * mounted at `/var/minis/...` for a command dispatched as [sessionId].
     *
     * The shell exports `MINIS_CHAT_SESSION_ID=<dispatch id>`, but for a
     * helper the bind mounts come from `fsSessionId ?: sessionId` (the
     * PARENT). A native offload that resolves `/var/minis/attachments` with
     * the env id therefore writes into the helper's own directory, which
     * neither the helper's shell nor read_image (called with the parent id)
     * can see. Offloads map the env id through here first — the same
     * `fsSessionId ?: sessionId` rule [executeFresh] mounts with.
     */
    fun mountedSessionIdFor(sessionId: String): String = mountedSessionIds[sessionId] ?: sessionId

    /**
     * Per-session snapshot of the env-var keys injected on the previous
     * `applyEnvironment` call. Used to issue `unset` for keys the user has
     * since deleted from EnvVarRepository. Long-lived shells would otherwise
     * keep the stale value around indefinitely.
     */
    private val lastInjectedKeys = ConcurrentHashMap<String, Set<String>>()

    /**
     * Global lock used only for shell creation to prevent duplicate shells
     * when the same session's first command arrives concurrently.
     */
    private val globalLock = Mutex()

    fun init(context: Context) {
        appContext = context.applicationContext
        ProotCompatMode.init(appContext)
        ProotSeccompDiag.init(appContext)
    }

    /**
     * Execute a command in the session's persistent shell.
     *
     * Flow:
     * 1. Get or create per-session Mutex (thread-safe via ConcurrentHashMap)
     * 2. Acquire per-session Mutex (serializes commands within same session)
     * 3. Get or create PersistentShell (protected by globalLock on creation)
     * 4. Execute command
     */
    suspend fun execute(
        sessionId: String,
        command: String,
        timeout: Long = 600_000L,
        lineCallback: ((String) -> Unit)? = null,
        /** [T-p2-shared-workspace] Session whose `/var/minis` dirs the shell
         *  binds (a helper's PARENT). The shell process itself stays keyed by
         *  [sessionId], so stop / cleanup never reach the parent's shell. */
        fsSessionId: String? = null,
        /**
         * [FIX-261025-05] The session's [stopEpoch] when the CALLER's tool call
         * began. A tool that waits before running its command (a `delay`
         * countdown, a bash install) passes the value it took at its start,
         * so a Stop during that wait still keeps the command from starting.
         * Null = taken here.
         */
        stopEpoch: Long? = null,
    ): CommandResult {
        // [FEAT-261121-06] The delete guard files this command's deletes under
        // one id (one question per command and folder) and, when the user
        // refused some, says so after the output - as the user's decision, so
        // the model does not read "Operation not permitted" as a permission
        // problem to work around. Ended in every case: a question still open
        // when the command returns is withdrawn.
        val guardCommand = com.openminis.app.fileguard.FileGuardWiring.commandWillStart(
            sessionId,
            ownProcess = executionStrategy == ShellExecutionStrategy.FRESH_PROCESS,
        )
        var guardNote: String? = null
        val result = try {
            executeGuarded(sessionId, command, timeout, lineCallback, fsSessionId, stopEpoch)
        } finally {
            guardNote = com.openminis.app.fileguard.FileGuardWiring.commandDidEnd(guardCommand)
        }
        val note = guardNote ?: return result
        return result.copy(output = if (result.output.isEmpty()) note else result.output + "\n\n" + note)
    }

    private suspend fun executeGuarded(
        sessionId: String,
        command: String,
        timeout: Long,
        lineCallback: ((String) -> Unit)?,
        fsSessionId: String?,
        stopEpoch: Long?,
    ): CommandResult {
        val epoch = stopEpoch ?: stopEpoch(sessionId)
        if (stoppedSince(sessionId, epoch)) return notStarted(sessionId, "before it was queued")
        // [T-android-concurrent-shell] Pick a FREE shell from this session's
        // pool instead of queueing behind its one shell.
        //
        // Why a pool and not "drop the lock": the lock is load-bearing. A
        // PersistentShell writes the command to one long-lived /bin/sh's stdin
        // and reads that process's stdout until an end marker, through a SINGLE
        // `pendingCallback` slot. Two commands on one shell would interleave on
        // the same pipe and race that slot — the output of one would be
        // attributed to the other. So the serialization stays PER SHELL; what
        // changes is that a session may have more than one.
        //
        // Why not iOS's model: iOS forks a fresh /bin/sh per call and has no
        // lock at all (ISHExecutionCoordinator's comment records deleting its
        // FIFO in 2026-05-25 for exactly the reason we hit here — it "silently
        // serialize[d] at the coordinator, defeating the upper-layer
        // parallelism"). Android cannot copy that directly: a proot shell costs
        // a process plus every bind mount re-applied at spawn, which is far
        // heavier than iSH's fork, so spawning one per call would trade this
        // latency for a worse one. Pooling keeps the warm-shell benefit and
        // still lets N commands run at once.
        //
        // The documented contract is unaffected: the tool schema already tells
        // the model "Each invocation spawns a fresh process — there is no shared
        // terminal session", so nothing may depend on cwd or shell variables
        // surviving between calls. Env vars are re-applied per command below.
        // The lease arrives with its slot's lock ALREADY HELD (claimed
        // atomically inside acquireShellLease), so this is try/finally rather
        // than withLock — re-locking here would deadlock on a non-reentrant
        // Mutex.
        // [T-android-env-first-turn] Boot BEFORE taking the lease, not after.
        //
        // This ordering is the first-turn env bug. acquireShellLease() spawns
        // the shell, and it used to run while PRootKernel had not booted yet —
        // so PROOT_LOADER was still empty, proot bare-execve'd the rootfs
        // busybox, and SELinux killed it on Android 10+:
        //
        //   spawn ctx: proot=true rootfs=true loader64=false loader32=false
        //   spawn outcome: alive=false        <- execve("/bin/sh"): Permission denied
        //   Auto-booting PRootKernel          <- boot only starts HERE
        //   PRoot kernel booted ... loader=.../libproot-loader.so
        //   spawn ctx: ... loader64=true loader32=true
        //   spawn outcome: alive=true
        //
        // The user's env was then exported into that dead first shell and lost
        // when executeCommand() silently respawned, so the first tool call of
        // every cold start ran with no environment and a retry "fixed" it.
        // Booting first means the very first spawn already has its loader.
        if (!PRootKernel.isBooted) {
            Log.i(TAG, "[$sessionId] Auto-booting PRootKernel")
            PRootKernel.boot(appContext)
        }

        // [T-android-a11y-helper-mount] Remember whose /var/minis dirs this
        // dispatch id is mounted with, so native offloads (which only learn
        // the MINIS_CHAT_SESSION_ID = dispatch id) resolve guest paths
        // against the directory the guest actually sees. See
        // [mountedSessionIdFor].
        if (fsSessionId != null && fsSessionId != sessionId) {
            mountedSessionIds[sessionId] = fsSessionId
        }

        // [T-android-shell-fresh-process] Step 3: route through the strategy.
        // FRESH_PROCESS needs no lease, no pool slot and no mutex — a command
        // that owns its own process cannot collide with another one, so the
        // serialisation the warm path requires is simply absent here.
        // [T-android-global-shell-throttle] Commands are admitted against a
        // budget of live Minis child processes across every session; the rest
        // queue. Taken BEFORE the pool lease, so a queued command holds no
        // shell slot.
        // [T-android-shell-process-budget] The queue does not eat the
        // command's timeout: once admitted it runs with its full budget. A
        // fresh spawn that failed ran nothing, so it re-queues and retries.
        // [FIX-261025-05] "Stop Current Tool Only" does not cancel a shell
        // call (it kills the call's process group so the call returns its
        // partial output). Before a process exists there is nothing to kill,
        // so a command waiting in the throttle's queue or start-retry backoff
        // used to wait out the Stop and then run anyway. The watcher cancels
        // that wait as soon as this session is stopped, as long as nothing
        // has been spawned yet; once it has, the ordinary group kill applies.
        val spawned = java.util.concurrent.atomic.AtomicBoolean(false)
        val outcome = try {
            kotlinx.coroutines.coroutineScope {
                val work = async {
                    GlobalShellThrottle.run(
                        tag = sessionId,
                        isStartFailure = ::isStartFailure,
                    ) {
                        if (stoppedSince(sessionId, epoch)) {
                            CommandResult(output = NOT_STARTED_OUTPUT, exitCode = FreshProcessShell.CANCELLED_EXIT, durationMs = 0L)
                        } else if (executionStrategy == ShellExecutionStrategy.FRESH_PROCESS) {
                            executeFresh(sessionId, command, timeout, lineCallback, fsSessionId, epoch, spawned)
                        } else {
                            spawned.set(true)
                            executeWarm(sessionId, command, timeout, lineCallback, fsSessionId)
                        }
                    }
                }
                val watcher = launch {
                    while (isActive && !spawned.get()) {
                        // Re-read spawned: it may have been set since the loop
                        // check, and a spawned command is the group kill's job -
                        // cancelling it here would report "nothing was run"
                        // for a command that already started.
                        if (stoppedSince(sessionId, epoch) && !spawned.get()) {
                            work.cancel(StoppedBeforeStart())
                            break
                        }
                        kotlinx.coroutines.delay(STOP_WATCH_MS)
                    }
                }
                try { work.await() } finally { watcher.cancel() }
            }
        } catch (e: StoppedBeforeStart) {
            return notStarted(sessionId, "while waiting to start")
        } catch (e: kotlinx.coroutines.CancellationException) {
            // Only our own watcher's cancel becomes a result; a cancellation
            // from above (the whole turn was stopped) propagates.
            if (e.cause is StoppedBeforeStart && kotlinx.coroutines.currentCoroutineContext().isActive) {
                return notStarted(sessionId, "while waiting to start")
            }
            throw e
        }
        // [FIX-261030-14] Pick up proot's seccomp evidence lines for the log.
        ProotSeccompDiag.collect()
        if (outcome is GlobalShellThrottle.Outcome.Ran && outcome.value.output == NOT_STARTED_OUTPUT) {
            return notStarted(sessionId, "when it was admitted")
        }
        return when (outcome) {
            is GlobalShellThrottle.Outcome.Ran -> {
                if (!outcome.queued) outcome.value
                // [FIX-261030-09] Keep a compatibility-mode note next to the queue note.
                else outcome.value.copy(
                    queueNote = listOfNotNull(queueNote(outcome.queuedMs, outcome.startRetries), outcome.value.queueNote)
                        .joinToString("\n\n"),
                )
            }
            is GlobalShellThrottle.Outcome.QueueTimedOut -> CommandResult(
                output = "Not run: waited ${outcome.waitedMs / 1000}s for Android's per-app process limit to " +
                    "free up (${outcome.lastLiveCount} Minis processes running, budget " +
                    "${GlobalShellThrottle.PROCESS_BUDGET}), or for the shell to start. Nothing was executed; " +
                    "retry once other commands or background processes have finished.",
                exitCode = 124,
                durationMs = outcome.waitedMs,
            )
        }
    }

    /**
     * A fresh process that could not be spawned (see FreshProcessShell's
     * spawn catch) ran nothing and is safe to retry. Everything else - a
     * warm shell that died, a command killed mid-run - may have had effects.
     */
    internal fun isStartFailure(result: CommandResult): Boolean =
        result.exitCode == -1 && result.output.startsWith(FreshProcessShell.SPAWN_FAILED_PREFIX)

    /**
     * [T-android-shell-process-budget] Tell the model a command sat in the
     * queue, so a slow result is not read as a slow command.
     */
    internal fun queueNote(queuedMs: Long, startRetries: Int): String {
        val secs = String.format(java.util.Locale.US, "%.1f", queuedMs / 1000.0)
        val retried = if (startRetries > 0) " Its process failed to start $startRetries time(s) and was retried." else ""
        return "<system-reminder>This command was queued for ${secs}s before it started, because Android " +
            "limits how many processes an app may run at once.$retried It then ran to completion and its output " +
            "is complete, but its measured duration may be inaccurate.</system-reminder>"
    }

    /** The pooled warm-shell path (ShellExecutionStrategy.WARM_SHELL). */
    private suspend fun executeWarm(
        sessionId: String,
        command: String,
        timeout: Long,
        lineCallback: ((String) -> Unit)?,
        fsSessionId: String?,
    ): CommandResult {
        val lease = acquireShellLease(sessionId, fsSessionId ?: sessionId)

        return try {
            val startTime = System.currentTimeMillis()

            // [diag] trace the sessionId that shell_execute is dispatched with —
            // suspected source of the Chinese-emoji filename vanishing bug
            Log.w(TAG, "[diag] execute sessionId=$sessionId cmd=${command.take(120).replace('\n', ' ')}")

            // The lease already resolved (and started) this slot's shell.
            val shell = lease.shell

            // Inject user-defined environment variables as a *full snapshot*
            // (T124a). Pass the previously-injected key set so applyEnvironment
            // can `unset` anything the user has since removed from settings;
            // otherwise the long-lived shell would keep stale values.
            // [T-android-concurrent-shell] Keyed by SLOT, not by session: each
            // pooled shell is its own process with its own environment, so a
            // session-wide snapshot would tell slot 2 that keys slot 1 already
            // exported are present when slot 2 has never seen them.
            // [T-android-env-first-turn] applyEnvironment now also REMEMBERS
            // this snapshot on the shell, so that if the process turns out to
            // be dead (or dies and is respawned by executeCommand below), the
            // exports are replayed into the incarnation that actually runs the
            // command. Before that, a cold-start shell death between here and
            // executeCommand silently dropped the whole environment and the
            // user's first tool call ran bare.
            val envVars = envVarRepository?.allAsDict() ?: emptyMap()
            val previousKeys = lastInjectedKeys[lease.key] ?: emptySet()
            if (envVars.isNotEmpty() || previousKeys.isNotEmpty()) {
                shell.applyEnvironment(envVars, previousKeys = previousKeys)
                lastInjectedKeys[lease.key] = envVars.keys.toSet()
            }

            val (rawOutput, exitCode) = shell.executeCommand(
                command = command,
                timeout = timeout,
                lineCallback = lineCallback,
            )

            val durationMs = System.currentTimeMillis() - startTime
            // [FIX-261027-18] PersistentShell returns a HeadTailCapture cut too.
            val sanitized = TerminalSanitizer.sanitizeCaptured(rawOutput)
            val truncated = TerminalSanitizer.truncateIfNeeded(sanitized)
            val output = if (exitCode != 0 && exitCode != 124) {
                ShellExitCode.ensureSuffix(truncated, exitCode)
            } else {
                truncated
            }

            // [FIX-261031-11, GH #424] proot's seccomp-path assertion in a
            // pooled shell: switch the device to compatibility mode and stop
            // this shell, so its next command respawns in that mode. Not
            // re-run here - a long-lived shell's command may have done
            // anything before proot aborted.
            // [FIX-261031-12] Only when the mode really switched (it can be off on
            // this device or in this process): otherwise no note, keep the shell.
            if (!ProotCompatMode.useNoSeccomp && SeccompFallbackPolicy.isSeccompPathAssertion(exitCode, rawOutput) &&
                ProotCompatMode.recordConfirmed("persistent shell: proot seccomp-path assertion")
            ) {
                Log.w(TAG, SeccompFallbackPolicy.assertionSwitchLogLine("persistent shell", rerun = false))
                runCatching { shell.stop() }
                return CommandResult(
                    output = output + "\n" + ProotCompatMode.assertionSwitchNote(rerun = false),
                    exitCode = exitCode,
                    durationMs = durationMs,
                )
            }

            CommandResult(output = output, exitCode = exitCode, durationMs = durationMs)
        } finally {
            lease.mutex.unlock()
        }
    }

    /**
     * Get the existing shell for this session, or create a new one.
     * Uses globalLock to prevent two coroutines from simultaneously creating
     * a shell for the same session (e.g. if the old shell just died).
     */
    /**
     * [T-android-concurrent-shell] Upper bound on shells per session.
     *
     * Each is a proot process holding the session's bind mounts, so this is
     * real memory and real PIDs on a phone — not a free knob. Four covers the
     * observed fan-out (this device's history: of 88,839 tool-carrying turns,
     * the widest were a handful of 5-call turns, and shell_execute appears in
     * at most a few of those at once) while staying well under
     * ChatViewModel.MAX_CONCURRENT_TOOLS, which bounds the whole turn anyway.
     * A 5th concurrent shell command simply waits for a slot — the pre-change
     * behaviour, applied at a much higher threshold.
     */
    private const val MAX_SHELLS_PER_SESSION = 4

    /** One pooled shell plus the lock that serializes ITS pipe. */
    private data class ShellLease(
        /** "<sessionId>#<slot>" — the key for [shells], [mutexes], [lastInjectedKeys]. */
        val key: String,
        val shell: PersistentShell,
        val mutex: Mutex,
    )

    /**
     * [T-android-concurrent-shell] Find a shell for this session whose lock is
     * free, creating one if the pool has room.
     *
     * Deliberately best-effort rather than a strict allocator: `tryLock` is
     * only a hint (the winner takes it for real inside `withLock`), so two
     * callers can pick the same slot and one will wait. That is correct and
     * cheap — the alternative, holding a global allocation lock across the
     * whole command, would reintroduce the serialization this exists to remove.
     *
     * Falls back to slot 0 when every slot is busy and the pool is full, so a
     * 5th concurrent command queues instead of failing.
     */
    private suspend fun acquireShellLease(sessionId: String, fsSessionId: String): ShellLease {
        // Claim a slot ATOMICALLY, before doing anything slow.
        //
        // The first cut here scanned for a slot whose Mutex was not `isLocked`
        // and returned it. That is a race, and the device proved it: three
        // concurrent commands all reached the scan before ANY of them had
        // entered `withLock`, so every one saw slot 0 free, all three picked
        // it, and they queued exactly as before — the logs even show slot 0
        // being created twice. `isLocked` answers about the past, not about
        // what the caller is going to do next.
        //
        // `tryLock` is the fix: it CLAIMS the slot in the same operation that
        // tests it, so exactly one caller can win a given slot. The lock is
        // held from here until the command finishes and is released in the
        // caller's `finally` — see [ShellLease.release].
        for (slot in 0 until MAX_SHELLS_PER_SESSION) {
            val key = "$sessionId#$slot"
            val mutex = mutexes.getOrPut(key) { Mutex() }
            if (!mutex.tryLock()) continue
            // Won this slot. Reuse its shell when warm; otherwise spawn one,
            // still holding the claim so no one else spawns into it too.
            val existing = shells[key]
            val shell = if (existing != null && existing.isAlive) existing
            else getOrCreateShell(key, fsSessionId, chatSessionId = sessionId)
            return ShellLease(key, shell, mutex)
        }
        // Pool exhausted: every slot is genuinely busy. Wait for slot 0 — the
        // pre-pooling behaviour, now at a 4x higher threshold.
        val key = "$sessionId#0"
        val mutex = mutexes.getOrPut(key) { Mutex() }
        mutex.lock()
        val existing = shells[key]
        val shell = if (existing != null && existing.isAlive) existing
        else getOrCreateShell(key, fsSessionId, chatSessionId = sessionId)
        return ShellLease(key, shell, mutex)
    }

    /**
     * @param sessionId the POOL KEY ("<chatSessionId>#<slot>"), which is what
     *   [shells] is registered under.
     * @param chatSessionId the real chat session id. Kept separate because it
     *   is exported into the shell as MINIS_CHAT_SESSION_ID, which the native
     *   offload layer reads to scope ASK_ONCE permission grants per chat.
     *   Handing it the slotted key would make every slot a different "session"
     *   to the permission manager, so a user who granted a permission once
     *   would be prompted again on the next slot. Defaults to the pool key so
     *   the non-pooled callers below are unchanged.
     */
    private suspend fun getOrCreateShell(
        sessionId: String,
        fsSessionId: String = sessionId,
        chatSessionId: String = sessionId,
    ): PersistentShell {
        // Fast path: existing alive shell
        val existing = shells[sessionId]
        if (existing != null && existing.isAlive) {
            Log.w(TAG, "[diag] reuse existing shell for sessionId=$sessionId attachmentsMount=${existing.debugBindMount("/var/minis/attachments")}")
            return existing
        }

        // Slow path: need to create (or recreate after crash)
        return globalLock.withLock {
            // Double-check after acquiring lock
            val recheck = shells[sessionId]
            if (recheck != null && recheck.isAlive) {
                Log.w(TAG, "[diag] reuse existing shell (post-lock) for sessionId=$sessionId attachmentsMount=${recheck.debugBindMount("/var/minis/attachments")}")
                return@withLock recheck
            }

            // Shell is dead or missing — clean up and create fresh
            if (recheck != null) {
                Log.w(TAG, "[$sessionId] Shell died unexpectedly, recreating")
                recheck.stop()
            }

            val bindMounts = buildSessionBindMounts(fsSessionId)
            val shell = PersistentShell(appContext, chatSessionId, bindMounts)
            shells[sessionId] = shell
            shell.ensureStarted()
            Log.i(TAG, "[$sessionId] Shell created with ${bindMounts.size} bind mounts")
            Log.w(TAG, "[diag] new shell created sessionId=$sessionId attachmentsMount=${bindMounts["/var/minis/attachments"]}")
            shell
        }
    }

    /**
     * [T-android-session-private-mounts] Bind mounts for a shell of
     * [sessionId]: its own workspace / attachments / offloads / browser, the
     * global dirs, and the user's external folders — see [SessionMounts].
     *
     * The result goes ONLY into that shell's PRoot argv. This used to also
     * write the per-session dirs into the process-global
     * PRootKernel.bindMounts, where the last session to build a shell decided
     * what every other reader (the terminal, the image loader) saw.
     */
    private fun buildSessionBindMounts(sessionId: String): Map<String, String> {
        val built = SessionMounts.forContext(appContext, sessionId)
        // Legacy readers that resolve `/var/minis/<per-session>` WITHOUT a
        // session id keep their old answer (the most recent session) through
        // this explicit hint instead of through the shared mount table.
        PRootKernel.noteLegacySession(appContext, sessionId)
        Log.i(TAG, "[$sessionId] private bind mounts=${built.mounts.size} skipped=${built.skipped}")
        return built.mounts
    }

    /**
     * [T-android-concurrent-shell] Tear down every pooled shell belonging to
     * [sessionId] and drop its per-slot bookkeeping.
     *
     * Stops each one here rather than returning them, so no caller can forget a
     * slot; the return value is only the FIRST shell removed, kept so the two
     * existing callers' "did anything exist?" logging still works.
     *
     * Matching is on the "<sessionId>#<slot>" key prefix, anchored with the
     * separator so a session id that is a prefix of another cannot sweep its
     * neighbour's shells.
     */
    private fun removeSessionShells(sessionId: String): PersistentShell? {
        val prefix = "$sessionId#"
        var first: PersistentShell? = null
        for (key in shells.keys.toList()) {
            if (key != sessionId && !key.startsWith(prefix)) continue
            val shell = shells.remove(key) ?: continue
            // T124a: the env snapshot belongs to the now-dead shell.
            lastInjectedKeys.remove(key)
            // [T-android-concurrent-shell] The Mutex is deliberately NOT removed.
            // A command may be running on this slot right now and holding it;
            // dropping it from the map would let the next command create a FRESH
            // Mutex for the same key and run concurrently with the in-flight one
            // on a shell being torn down. Leaving it means the in-flight holder
            // still unlocks the object it locked, and the next caller waits
            // correctly. The map is bounded by (sessions x 4), not a real leak.
            if (first == null) first = shell else shell.stop()
        }
        // Legacy un-slotted key, from a build before pooling.
        lastInjectedKeys.remove(sessionId)
        return first
    }

    /**
     * Called when a session is closed. Stops and removes the shell.
     */
    fun sessionDidTerminate(sessionId: String) {
        bumpStopEpoch(sessionId)
        budgetStopEpochs.remove(sessionId)
        val shell = removeSessionShells(sessionId)
        mutexes.remove(sessionId)
        // T124a: drop the snapshot too — a future shell for the same id
        // restarts from a clean baseline, so the next applyEnvironment
        // shouldn't try to `unset` keys that don't exist in the new shell.
        lastInjectedKeys.remove(sessionId)
        mountedSessionIds.remove(sessionId)
        enosysTrackers.remove(sessionId)
        shell?.stop()
        if (shell != null) Log.i(TAG, "[$sessionId] Shell terminated")
        // [T-android-fresh-session-terminate] Fresh-process commands are not in
        // the pooled `shells` map, so the lines above never reached them: a
        // closed session's running command kept going (and holding its
        // bind-mounted workspace) until it finished or timed out. Same path as
        // the Stop button — FreshProcessShell.stop() kills the whole process
        // group — and keyed on this exact session id, so other sessions'
        // commands are untouched.
        val stoppedFresh = stopFreshShells(sessionId)
        if (stoppedFresh > 0) Log.i(TAG, "[$sessionId] $stoppedFresh fresh-process command(s) killed on terminate")
    }

    /**
     * Stop the shell for a specific session (e.g. user tapped cancel).
     * The shell process is killed; next command will recreate it.
     */
    fun stopCurrentCommand(sessionId: String? = null) {
        // [FIX-261025-05] Only a Stop aimed at a session moves its epoch. The
        // session-less form is the shell restart after a mount change
        // (MinisApp), not a user Stop: moving every epoch there told the
        // commands still waiting in every chat "stopped by the user".
        if (sessionId != null) bumpStopEpoch(sessionId)
        if (sessionId != null) {
            // [T-android-concurrent-shell] Stop EVERY shell in the session's
            // pool, not one. A session now holds several, and Stop must mean
            // "stop what this conversation is running" — killing slot 0 while
            // slots 1-3 kept working would leave commands the user believes
            // they cancelled still executing, with no way to reach them.
            val shell = removeSessionShells(sessionId)
            shell?.stop()
            val fresh = stopFreshShells(sessionId)
            // [T-android-stop-late-write] Through AppLogger, so a field log
            // shows that Stop reached the shell and what it killed; Log.i never
            // reaches the exported log file.
            com.openminis.app.logging.AppLogger.info(
                TAG,
                "[StopLate] [$sessionId] " +
                    (if (stoppedByBudget(sessionId)) "stopped by the time budget, command killed: " else "stopped by user, command killed: ") +
                    "persistentShell=${shell != null} freshCommands=$fresh",
            )
        } else {
            // Stop all sessions (legacy/fallback)
            shells.values.forEach { it.stop() }
            shells.clear()
            // [T-android-fresh-shells-concurrent] Snapshot via ArrayList, see stopFreshShells.
            ArrayList(freshShells.keys).forEach { stopFreshShells(it) }
            lastInjectedKeys.clear()
            ShellExecutor.destroyCurrent()
        }
    }

    /**
     * [T-stop-choice] "Stop Current Tool Only": end the commands [sessionId] is
     * running right now, and only those. Unlike [stopCurrentCommand] the pool
     * is kept, so background processes the agent started (`setsid`/`nohup`
     * servers, watchers) survive; each pooled shell kills its foreground
     * process group ([PersistentShell.interruptForeground]), and a
     * fresh-process command is stopped the way it always is - by its group,
     * leaving proot alive for anything it detached.
     *
     * @return how many commands were signalled.
     */
    fun interruptForegroundCommands(sessionId: String): Int {
        bumpStopEpoch(sessionId)
        val prefix = "$sessionId#"
        var pooled = 0
        for ((key, shell) in shells.entries.toList()) {
            if (key != sessionId && !key.startsWith(prefix)) continue
            if (shell.interruptForeground()) pooled++
        }
        val fresh = stopFreshShells(sessionId)
        com.openminis.app.logging.AppLogger.info(
            TAG,
            "[stop-tool] [$sessionId] foreground commands interrupted, pool kept: " +
                "pooled=$pooled freshCommands=$fresh",
        )
        return pooled + fresh
    }

    /**
     * [FIX-261025-05] Bumped by every Stop that reaches [sessionId]'s commands
     * ([stopCurrentCommand] with a session, [interruptForegroundCommands],
     * [sessionDidTerminate]). A command compares it with the value its tool
     * call began with, so a Stop that came while it was still waiting - a
     * `delay` countdown, the process-budget queue, PRoot boot, a bash install,
     * a start retry - keeps it from starting, even though no process existed
     * for the Stop to kill.
     */
    private val stopEpochs = ConcurrentHashMap<String, java.util.concurrent.atomic.AtomicLong>()

    fun stopEpoch(sessionId: String): Long = stopEpochs[sessionId]?.get() ?: 0L

    fun stoppedSince(sessionId: String, epoch: Long): Boolean = stopEpoch(sessionId) != epoch

    private fun bumpStopEpoch(sessionId: String) {
        stopEpochs.computeIfAbsent(sessionId) { java.util.concurrent.atomic.AtomicLong() }.incrementAndGet()
    }

    /** [FIX-261102-12] The epoch a sub agent's time budget stopped it at. */
    private val budgetStopEpochs = ConcurrentHashMap<String, Long>()

    /**
     * [FIX-261102-12] [stopCurrentCommand] for a sub agent out of time. Recorded
     * ahead of the epoch move that wakes a waiting command, so that command
     * reads the right reason. A later Stop moves the epoch and ends this.
     */
    fun stopCommandsForBudget(sessionId: String) {
        budgetStopEpochs[sessionId] = stopEpoch(sessionId) + 1
        stopCurrentCommand(sessionId)
    }

    fun stoppedByBudget(sessionId: String): Boolean = budgetStopEpochs[sessionId] == stopEpoch(sessionId)

    private class StoppedBeforeStart : kotlinx.coroutines.CancellationException("stopped by the user before the command started")

    private fun notStarted(sessionId: String, phase: String): CommandResult {
        com.openminis.app.logging.AppLogger.info(TAG, "[stop-tool] [$sessionId] command stopped $phase - not run")
        val output = if (stoppedByBudget(sessionId)) BUDGET_NOT_STARTED_OUTPUT else NOT_STARTED_OUTPUT
        return CommandResult(output = output, exitCode = FreshProcessShell.CANCELLED_EXIT, durationMs = 0L)
    }

    /** What a command stopped before it started answers. Read by the model. */
    const val NOT_STARTED_OUTPUT = "[Cancelled] Stopped by the user before the command started; nothing was run."

    /** [FIX-261102-12] The same for a stop that came from the time budget, not a person. */
    const val BUDGET_NOT_STARTED_OUTPUT = "[Cancelled] The time budget ran out before the command started; nothing was run."

    private const val STOP_WATCH_MS = 200L

    /**
     * Stop every fresh-process command running for [sessionId].
     *
     * The entries are NOT removed here — each execute() call removes its own
     * in a finally block. Removing them here too would race that cleanup and
     * could drop a set another command had just re-created.
     */
    private fun stopFreshShells(sessionId: String): Int {
        // [T-android-fresh-shells-concurrent] Iterate a snapshot: a command
        // finishing concurrently removes itself from the live set. ArrayList(c)
        // copies via toArray(), which is weakly consistent on a concurrent set;
        // Kotlin's toList() is NOT — for a size-1 collection it calls
        // iterator().next() after reading size, and throws
        // NoSuchElementException if the element was removed in between.
        val snapshot = freshShells[sessionId]?.let { ArrayList(it) } ?: return 0
        snapshot.forEach { runCatching { it.stop() } }
        return snapshot.size
    }

    /** Legacy overload for callers without sessionId. */
    fun stopCurrentCommand() = stopCurrentCommand(sessionId = null)

    /**
     * Propagate a system-timezone change to every live shell.
     *
     * - Updates [PRootKernel.customEnvironment]["TZ"] so future shells inherit
     *   the new value at spawn time.
     * - Exports the new TZ into every already-running [PersistentShell] via
     *   `export TZ=...` on stdin.
     * - Asks [TerminalSession] to do the same for every live interactive PTY.
     *
     * Safe to call before PRoot has booted — it's a no-op in that case.
     */
    suspend fun broadcastTimezoneChange() {
        if (!PRootKernel.isBooted) return
        val tz = PRootKernel.updateTimezone()
        val tzMap = mapOf("TZ" to tz)
        for ((_, shell) in shells) {
            if (shell.isAlive) shell.applyEnvironment(tzMap)
        }
        TerminalSession.broadcastTimezone(tz)
    }

    /**
     * Propagate a system-proxy change to every live shell. Exports all six
     * proxy keys as a block — empty strings when no proxy is configured, so
     * a disable transition clears the old values in-place without needing
     * a separate `unset`.
     *
     * Safe to call before PRoot has booted — it's a no-op in that case.
     */
    suspend fun broadcastProxyChange(cleared: Set<String> = emptySet()) {
        if (!PRootKernel.isBooted) return
        // [T-net-android-phase3] A Settings > Network "Shell" route wins over
        // the system proxy, as it does when a shell is spawned; without one
        // (the default) the block is exactly the system proxy's, as before.
        // [FEAT-261021-10] [cleared] names keys the Network module set before
        // and no longer does (ALL_PROXY is not in the system block): a shell
        // route turned back to direct must not leave the entry's SOCKS URL
        // behind in a running shell. Cleared keys go first so the system
        // proxy's own HTTP(S)_PROXY / NO_PROXY, when set, take their place.
        val env = cleared.associateWith { "" } +
            PRootKernel.updateProxy(appContext) +
            com.openminis.app.network.NetworkShellEnvironment.proxyVariables()
        for ((_, shell) in shells) {
            if (shell.isAlive) shell.applyEnvironment(env)
        }
        TerminalSession.broadcastProxy(env)
    }
}
