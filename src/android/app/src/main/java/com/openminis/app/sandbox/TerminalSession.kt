package com.openminis.app.sandbox

import android.content.Context
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharedFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asSharedFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import java.io.File
import java.lang.ref.WeakReference
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Interactive PTY shell session — mirrors iOS ISHKernel + TerminalSession.
 *
 * Uses [PtyBridge.forkExec] to spawn `proot /bin/sh -l -i` attached to a real
 * PTY (via bionic forkpty). The shell sees `isatty(0)==true`, emits its PS1
 * prompt, honours termios echo/canonical/ISIG modes, and responds to signals,
 * arrow keys, Tab completion, and interactive programs (vi, top, gh auth login)
 * identically to iSH on iOS.
 *
 * Output is delivered as raw bytes through [outputBytes]; a TerminalEmulator
 * should consume these and parse ANSI sequences.
 */
class TerminalSession internal constructor(
    private val context: Context,
    private val pty: Pty,
    /** Test seam: replaces [prepareSpawn], which needs a booted proot kernel. */
    private val spawnOverride: ((sessionId: String?) -> Spawn)?,
) {

    constructor(context: Context) : this(context, NativePty, null)

    /** The PTY calls a session makes; [NativePty] in the app, a fake in unit tests. */
    internal interface Pty {
        fun forkExec(cmd: String, argv: Array<String>, envp: Array<String>, cwd: String?, cols: Int, rows: Int, outPid: IntArray): Int
        fun readBytes(fd: Int, buf: ByteArray, off: Int, len: Int): Int
        fun writeBytes(fd: Int, buf: ByteArray, off: Int, len: Int): Int
        fun setWindowSize(fd: Int, cols: Int, rows: Int): Int
        fun closeFd(fd: Int): Int
        fun sendSignal(pid: Int, sig: Int): Int
        fun waitFor(pid: Int): Int
    }

    internal object NativePty : Pty {
        override fun forkExec(cmd: String, argv: Array<String>, envp: Array<String>, cwd: String?, cols: Int, rows: Int, outPid: IntArray) =
            PtyBridge.forkExec(cmd, argv, envp, cwd, cols, rows, outPid)
        override fun readBytes(fd: Int, buf: ByteArray, off: Int, len: Int) = PtyBridge.readBytes(fd, buf, off, len)
        override fun writeBytes(fd: Int, buf: ByteArray, off: Int, len: Int) = PtyBridge.writeBytes(fd, buf, off, len)
        override fun setWindowSize(fd: Int, cols: Int, rows: Int) = PtyBridge.setWindowSize(fd, cols, rows)
        override fun closeFd(fd: Int) = PtyBridge.closeFd(fd)
        override fun sendSignal(pid: Int, sig: Int) = PtyBridge.sendSignal(pid, sig)
        override fun waitFor(pid: Int) = PtyBridge.waitFor(pid)
    }

    /** What one shell start executes. [env] is mutable so [start] can add the seccomp fallback last. */
    internal class Spawn(val argv: List<String>, val env: MutableMap<String, String>, val cwd: String?)

    companion object {
        /**
         * [T-envvar-disable] A terminal's environment: the kernel's own
         * variables, then the user's ENABLED variables ([user] comes from
         * EnvVarRepository.allAsDict()). Pure, and it never writes back into
         * [system], so turning every variable off leaves a new terminal with
         * none of them.
         */
        internal fun terminalEnvironment(system: Map<String, String>, user: Map<String, String>): Map<String, String> =
            LinkedHashMap(system).apply { putAll(user) }

        private const val TAG = "TerminalSession"
        private const val READ_BUFFER_SIZE = 8192
        /** Max bytes per PTY write; larger pastes are chunked so nothing is dropped. */
        private const val CHUNK_SIZE = 2048
        const val DEFAULT_COLS = 80
        const val DEFAULT_ROWS = 24

        /** How long a retry waits for the dead attempt's reader before closing its fd. */
        private const val READER_DRAIN_MS = 500L

        /**
         * [FIX-261113-08] The line a terminal shows when its shell is gone.
         * [status] is the [PtyBridge.waitFor] value: an exit code, or
         * -(128+signal) for a signal death. Pure, for unit tests.
         */
        internal fun exitNotice(status: Int, retriedWithoutSeccomp: Boolean): String {
            val code = if (status < 0) -status else status
            val signal = if (status < 0) SeccompFallbackPolicy.signalName(code) else null
            val what = if (signal != null) "killed by $signal, exit code $code" else "exit code $code"
            val retry = if (retriedWithoutSeccomp && status < 0) {
                " The shell also failed to start in compatibility mode (${SeccompFallbackPolicy.NO_SECCOMP_ENV}=1)."
            } else {
                ""
            }
            return "\r\n[Process exited: $what]$retry\r\n"
        }

        /** [FIX-261113-08] Shown once when input arrives and no shell can take it. Pure. */
        internal fun inputDroppedNotice(state: State): String = when (state) {
            State.BOOTING ->
                "\r\n\u001b[2m[Minis] The shell is still starting. Input is ignored until the prompt appears.\u001b[0m\r\n"
            else ->
                "\r\n\u001b[2m[Minis] The shell is not running, so input is ignored. " +
                    "Close the terminal and open it again.\u001b[0m\r\n"
        }

        /**
         * Weak-reference registry of live sessions so the Application can push
         * environment updates (e.g. ACTION_TIMEZONE_CHANGED) into already-running
         * interactive shells. Stale weak refs are cleaned on each iteration.
         */
        private val liveSessions = CopyOnWriteArrayList<WeakReference<TerminalSession>>()

        /** Broadcast `export TZ=<value>` to every live interactive shell. */
        fun broadcastTimezone(tz: String) {
            val dead = mutableListOf<WeakReference<TerminalSession>>()
            for (ref in liveSessions) {
                val s = ref.get()
                if (s == null) { dead.add(ref); continue }
                if (s.isRunning) s.applyTimezone(tz)
            }
            liveSessions.removeAll(dead)
        }

        /**
         * Broadcast the HTTP-proxy env block to every live interactive shell.
         * Sends `export KEY=value` for each pair — empty values clear a
         * previously-set proxy in one round trip.
         */
        fun broadcastProxy(env: Map<String, String>) {
            val dead = mutableListOf<WeakReference<TerminalSession>>()
            for (ref in liveSessions) {
                val s = ref.get()
                if (s == null) { dead.add(ref); continue }
                if (s.isRunning) s.applyEnvMap(env)
            }
            liveSessions.removeAll(dead)
        }
    }

    enum class State { IDLE, BOOTING, RUNNING, STOPPED }

    private val _state = MutableStateFlow(State.IDLE)
    val state: StateFlow<State> = _state.asStateFlow()

    /** Raw PTY output bytes (not sanitized — feed directly into TerminalEmulator). */
    private val _outputBytes = MutableSharedFlow<ByteArray>(
        extraBufferCapacity = 64,
        onBufferOverflow = kotlinx.coroutines.channels.BufferOverflow.DROP_OLDEST,
    )
    val outputBytes: SharedFlow<ByteArray> = _outputBytes.asSharedFlow()

    /** Counter bumped on every reset() / clearOutput() — lets UI wipe emulator state. */
    private val _clearVersion = MutableStateFlow(0)
    val clearVersion: StateFlow<Int> = _clearVersion.asStateFlow()

    private var masterFd: Int = -1
    private var childPid: Int = 0
    private var readerJob: Job? = null
    private var bannerJob: Job? = null

    /**
     * [FIX-261115-10] Which start attempt owns this terminal. start() and
     * stop() each move it on, so an attempt that was still preparing or
     * forking when the terminal was closed sees it is no longer wanted and
     * ends its own shell. Before this, stop() during boot found no fd and no
     * pid, and the start then went on to leave a shell, its PTY and a reader
     * behind, and set the closed terminal RUNNING.
     */
    private val attempt = java.util.concurrent.atomic.AtomicInteger(0)
    private val lifecycleLock = Any()

    /**
     * [FIX-261113-08] The state [inputDroppedNotice] was last shown for, so a
     * user who keeps typing gets one line per state, not one per key.
     */
    @Volatile
    private var droppedNoticeFor: State? = null

    /**
     * [T-android-seccomp-selfheal / GH#186] Set once the interactive shell has
     * been restarted with PROOT_NO_SECCOMP=1; also the one-shot guard that
     * stops a crash-restart loop if the retry dies the same way.
     */
    @Volatile
    private var useNoSeccomp = false

    /**
     * Whether this PTY ever emitted output. A terminal that printed something
     * has begun a real session, so a later crash is the guest program's, not
     * the loader's — and restarting would wipe visible scrollback.
     */
    @Volatile
    private var sawOutput = false
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    @Volatile private var cols: Int = DEFAULT_COLS
    @Volatile private var rows: Int = DEFAULT_ROWS

    val isRunning: Boolean get() = _state.value == State.RUNNING

    /**
     * Start the PTY-backed shell. Call [setWindowSize] first if you know the
     * target geometry — otherwise boots at 80×24 and expects a resize callback.
     */
    fun start(sessionId: String? = null, initialCols: Int = DEFAULT_COLS, initialRows: Int = DEFAULT_ROWS) {
        if (_state.value == State.RUNNING) return
        _state.value = State.BOOTING
        droppedNoticeFor = null
        cols = initialCols
        rows = initialRows
        // Fresh per PTY incarnation, so a retry is judged on its own output
        // rather than inheriting the dead attempt's.
        sawOutput = false
        val mine = attempt.incrementAndGet()

        scope.launch {
            try {
                val spawn = spawnOverride?.invoke(sessionId) ?: prepareSpawn(sessionId)
                val envMap = spawn.env

                // [T-android-seccomp-selfheal / GH#186] Applied last so nothing
                // above can clobber it once this device is known to need it.
                // [FIX-261030-09] Or the whole device is in compatibility mode.
                if (useNoSeccomp || (spawnOverride == null && ProotCompatMode.useNoSeccomp)) {
                    SeccompFallbackPolicy.applyNoSeccomp(envMap)
                }

                val cmd = spawn.argv.first()
                val argv = spawn.argv.toTypedArray()
                val envp = envMap.map { (k, v) -> "$k=$v" }.toTypedArray()
                val cwd = spawn.cwd

                val outPid = IntArray(1)
                val fd = pty.forkExec(cmd, argv, envp, cwd, cols, rows, outPid)
                if (fd < 0) {
                    Log.e(TAG, "forkExec failed: errno=${-fd}")
                    _outputBytes.emit("Failed to start PTY: errno=${-fd}\r\n".toByteArray())
                    _state.value = State.STOPPED
                    return@launch
                }
                // Publish the shell and check the attempt under the lock
                // stop() takes, so one of the two always sees the other.
                val wanted = synchronized(lifecycleLock) {
                    if (attempt.get() != mine) return@synchronized false
                    masterFd = fd
                    childPid = outPid[0]
                    _state.value = State.RUNNING
                    true
                }
                if (!wanted) {
                    Log.i(TAG, "PTY start abandoned (closed while booting): fd=$fd pid=${outPid[0]}")
                    pty.closeFd(fd)
                    if (outPid[0] > 0) {
                        pty.sendSignal(outPid[0], 15) // SIGTERM
                        // Reap it; no exit watcher was started for this shell.
                        pty.waitFor(outPid[0])
                    }
                    return@launch
                }
                liveSessions.add(WeakReference(this@TerminalSession))
                Log.i(TAG, "PTY started: fd=$fd pid=$childPid cols=$cols rows=$rows")

                if (sessionId != null) {
                    kotlinx.coroutines.delay(300)
                    writeInput("cd /var/minis && clear\n".toByteArray())
                }
                // Closed during the wait above: stop() already took the fd.
                if (attempt.get() != mine) return@launch
                // [T-android-session-private-mounts] Say which files this
                // terminal sees. Written to the screen, not typed into the
                // shell, so it never lands in history. Delayed past the
                // `clear` above so it is not wiped.
                bannerJob = scope.launch {
                    kotlinx.coroutines.delay(if (sessionId != null) 600 else 300)
                    _outputBytes.emit(banner(sessionId).toByteArray())
                }

                readerJob = scope.launch { readLoop() }

                // Wait for child exit in a sibling coroutine.
                val spawnedAt = System.currentTimeMillis()
                val watchedPid = childPid
                scope.launch {
                    val status = pty.waitFor(watchedPid)
                    Log.i(TAG, "Child exited: status=$status")
                    // stop() ran, or a newer shell replaced this one: nothing
                    // to restart and nothing to report on its behalf.
                    if (childPid != watchedPid || _state.value != State.RUNNING) return@launch

                    // [T-android-seccomp-selfheal / GH#186] PtyBridge reports a
                    // signal death as -(128+signal) (pty_bridge.c:234), so
                    // negate before consulting the policy. If the interactive
                    // shell died on an early fatal signal, restart it once with
                    // PROOT_NO_SECCOMP=1 rather than leaving the user staring
                    // at a dead terminal they cannot fix from the UI.
                    val aliveMs = System.currentTimeMillis() - spawnedAt
                    if (SeccompFallbackPolicy.shouldRetryWithoutSeccomp(
                            exitCode = if (status < 0) -status else null,
                            durationMs = aliveMs,
                            producedOutput = sawOutput,
                            alreadyRetried = useNoSeccomp,
                        )
                    ) {
                        com.openminis.app.logging.AppLogger.warning(
                            TAG,
                            SeccompFallbackPolicy.retryLogLine(-status, aliveMs, "interactive terminal"),
                        )
                        useNoSeccomp = true
                        // [FIX-261113-08 / GH#572] Tear the dead attempt down
                        // before starting again. start() returns at once while
                        // the state is RUNNING, so without the state change
                        // below the retry never ran: the terminal stayed
                        // RUNNING with no shell and dropped every key.
                        val oldFd = masterFd
                        val oldReader = readerJob
                        masterFd = -1
                        childPid = 0
                        readerJob = null
                        // The first attempt's banner would print a second time.
                        bannerJob?.cancel()
                        bannerJob = null
                        // The reader sits in a blocking read that ends on its
                        // own once the child is gone (EIO). Give it a moment
                        // so the fd is not closed, and its number reused,
                        // under a read in flight.
                        oldReader?.cancel()
                        kotlinx.coroutines.withTimeoutOrNull(READER_DRAIN_MS) { oldReader?.join() }
                        if (oldFd >= 0) pty.closeFd(oldFd)
                        liveSessions.removeAll { it.get() === this@TerminalSession || it.get() == null }
                        // stop() may have run while the reader drained.
                        if (_state.value != State.RUNNING) return@launch
                        _state.value = State.BOOTING
                        start(sessionId, cols, rows)
                        return@launch
                    }

                    if (useNoSeccomp) {
                        com.openminis.app.logging.AppLogger.warning(
                            TAG,
                            "[proot-retry] interactive terminal exited again: status=$status sawOutput=$sawOutput",
                        )
                    }
                    // A retried shell that printed something did start; its
                    // exit is then an ordinary one.
                    _outputBytes.emit(exitNotice(status, retriedWithoutSeccomp = useNoSeccomp && !sawOutput).toByteArray())
                    _state.value = State.STOPPED
                }
            } catch (t: Throwable) {
                Log.e(TAG, "Failed to start PTY session", t)
                _outputBytes.emit("Error: ${t.message}\r\n".toByteArray())
                _state.value = State.STOPPED
            }
        }
    }

    /** Boot the kernel and build the proot command and environment for one shell start. */
    private suspend fun prepareSpawn(sessionId: String?): Spawn {
        PRootKernel.boot(context)

        // [T-envvar-disable] The user's variables used to be putAll()-ed
        // into the process-wide PRootKernel.customEnvironment here. That
        // map is never cleared, and every shell copies it (FreshProcessShell,
        // PersistentShell, ShellExecutor), so once a terminal had been
        // opened a deleted - or disabled - variable kept reaching every
        // later command until the app restarted. They now go only into
        // this terminal's own environment, below.

        val cmdList = buildInteractiveCommand(sessionId)
        // Environment in KEY=VALUE form
        val envMap = LinkedHashMap<String, String>()
        envMap["PROOT_TMP_DIR"] = PRootKernel.getProotTmpDir(context).absolutePath
        // [FIX-261030-14] stderr is the terminal here, so file only.
        ProotSeccompDiag.applyEnv(envMap, stderrSeparated = false)
        if (PRootKernel.nativeLibDir.isNotEmpty())
            envMap["LD_LIBRARY_PATH"] = PRootKernel.nativeLibDir
        if (PRootKernel.prootLoaderPath.isNotEmpty())
            envMap["PROOT_LOADER"] = PRootKernel.prootLoaderPath
        if (PRootKernel.prootLoader32Path.isNotEmpty())
            envMap["PROOT_LOADER_32"] = PRootKernel.prootLoader32Path
        envMap["TERM"] = "xterm-256color"
        envMap["LANG"] = "C.UTF-8"
        envMap["LC_ALL"] = "C.UTF-8"
        // Timezone: PRootKernel.boot() already seeded customEnvironment["TZ"],
        // but set a fresh value here too in case the kernel was booted earlier
        // and the system timezone changed since.
        envMap["TZ"] = PRootKernel.posixTz()
        // [T-net-android-phase3] Settings > Network "Shell" route (empty
        // = direct, unchanged); the user's own variables below win.
        envMap.putAll(com.openminis.app.network.NetworkShellEnvironment.proxyVariables())
        envMap.putAll(
            terminalEnvironment(
                PRootKernel.customEnvironment,
                ExecutionCoordinator.envVarRepository?.allAsDict().orEmpty(),
            )
        )
        // [DOC-261106-05] After the user's variables: the manual stays read-only.
        MinisManual.applyReadOnlyEnv(envMap)
        // [FEAT-261121-06] Likewise last: the delete guard cannot be switched off from the guest's side.
        com.openminis.app.fileguard.FileGuardWiring.applyEnv(envMap)
        return Spawn(cmdList, envMap, File(cmdList.first()).parentFile?.absolutePath)
    }

    private suspend fun readLoop() {
        val fd = masterFd
        val buf = ByteArray(READ_BUFFER_SIZE)
        while (_state.value == State.RUNNING) {
            val n = pty.readBytes(fd, buf, 0, buf.size)
            if (n <= 0) {
                // EOF or error → child exited / fd closed
                if (n < 0) Log.d(TAG, "readBytes returned errno=${-n}")
                break
            }
            sawOutput = true
            _outputBytes.emit(buf.copyOf(n))
        }
    }

    /** Send raw bytes to PTY master. Suitable for keystrokes, control codes, etc. */
    fun sendRawBytes(bytes: ByteArray) {
        if (bytes.isEmpty()) return
        if (masterFd < 0) {
            // [FIX-261113-08 / GH#572] Say so instead of dropping keys in
            // silence: with no shell, typing and the toolbar keys both looked
            // dead and nothing on screen explained why.
            val now = _state.value
            if (droppedNoticeFor != now) {
                droppedNoticeFor = now
                _outputBytes.tryEmit(inputDroppedNotice(now).toByteArray())
            }
            return
        }
        scope.launch { writeInput(bytes) }
    }

    /**
     * Send a UTF-8 string to the PTY, mirroring iOS TerminalInputView.insertText
     * semantics while covering the cases that iOS handles implicitly through UIKit:
     *
     *  - Unicode (CJK, emoji, combining chars): UTF-8 encoded verbatim.
     *  - Line endings: `\r\n` and bare `\n` both collapse to `\r`. A TTY expects
     *    CR for Enter; the kernel's ICRNL termios flag translates CR → NL on the
     *    shell's read side, so the shell sees a newline as usual.
     *  - Large pastes: chunked into ≤2048-byte writes and yielded between chunks
     *    so the PTY's input buffer has time to drain and bytes aren't dropped.
     *
     * Ctrl sequences, arrow keys, and function keys come through TerminalInputView
     * (hardware keys / accessory bar) as already-translated byte arrays via
     * [sendRawBytes]. They deliberately do NOT go through [sendText] — that
     * mirrors the iOS split where insertText handles printable text and
     * pressesBegan handles function/arrow keys.
     */
    fun sendText(text: String) {
        if (text.isEmpty()) return
        val normalized = normalizeLineEndings(text)
        sendRawBytes(normalized.toByteArray(Charsets.UTF_8))
    }

    /** Collapse CRLF / LF to CR so a real TTY treats them as Enter. */
    private fun normalizeLineEndings(text: String): String {
        // Fast path: no newlines to rewrite.
        if ('\n' !in text && '\r' !in text) return text
        val sb = StringBuilder(text.length)
        var i = 0
        val n = text.length
        while (i < n) {
            val c = text[i]
            when (c) {
                '\r' -> {
                    sb.append('\r')
                    // Swallow a following \n so \r\n becomes a single \r.
                    if (i + 1 < n && text[i + 1] == '\n') i++
                }
                '\n' -> sb.append('\r')
                else -> sb.append(c)
            }
            i++
        }
        return sb.toString()
    }

    /** Legacy API — same as [sendText] but appends a newline. Kept for the deprecated line-input UI. */
    @Deprecated("Use sendText / sendRawBytes instead — real TTY doesn't line-buffer.")
    fun sendInput(text: String) {
        // Use CR, not LF — a real TTY treats CR as Enter (termios ICRNL handles the rest).
        sendRawBytes((normalizeLineEndings(text) + "\r").toByteArray(Charsets.UTF_8))
    }

    /** Send SIGINT (Ctrl+C handled by kernel thanks to termios ISIG). */
    fun sendInterrupt() {
        // With a real PTY, writing 0x03 to the master triggers SIGINT via
        // termios VINTR — which is the correct, portable path.
        sendRawBytes(byteArrayOf(0x03))
    }

    /** Resize PTY window — emits SIGWINCH so the shell redraws its prompt. */
    fun setWindowSize(newCols: Int, newRows: Int) {
        if (newCols <= 0 || newRows <= 0) return
        cols = newCols
        rows = newRows
        if (masterFd >= 0) {
            val rc = pty.setWindowSize(masterFd, newCols, newRows)
            if (rc < 0) Log.w(TAG, "setWindowSize failed: errno=${-rc}")
        }
    }

    fun stop() {
        readerJob?.cancel()
        readerJob = null
        bannerJob?.cancel()
        bannerJob = null
        val fd: Int
        val pid: Int
        synchronized(lifecycleLock) {
            // [FIX-261115-10] A start still on its way ends itself.
            attempt.incrementAndGet()
            fd = masterFd
            pid = childPid
            masterFd = -1
            childPid = 0
            if (_state.value != State.STOPPED) _state.value = State.STOPPED
        }
        if (fd >= 0) pty.closeFd(fd)
        if (pid > 0) pty.sendSignal(pid, 15) // SIGTERM
        liveSessions.removeAll { it.get() === this || it.get() == null }
    }

    /**
     * Push a new TZ value into the running interactive shell via stdin.
     * Uses CR as the line terminator (termios ICRNL maps it to NL for the shell).
     */
    private fun applyTimezone(tz: String) {
        if (masterFd < 0) return
        val line = "export TZ='${tz.replace("'", "'\\''")}'\r"
        sendRawBytes(line.toByteArray(Charsets.UTF_8))
    }

    /**
     * Push a block of env vars into the running interactive shell via stdin.
     * Each key is `export`ed on its own line with POSIX single-quote escaping.
     * Empty values are exported verbatim — this lets a proxy-unset transition
     * clear previously-set proxy vars in one round trip.
     */
    private fun applyEnvMap(env: Map<String, String>) {
        if (masterFd < 0 || env.isEmpty()) return
        val sb = StringBuilder()
        for ((k, v) in env) {
            val escaped = v.replace("'", "'\\''")
            sb.append("export ").append(k).append("='").append(escaped).append("'\r")
        }
        sendRawBytes(sb.toString().toByteArray(Charsets.UTF_8))
    }

    /** Signal UI to wipe the emulator. No PTY bytes are written. */
    fun clearOutput() {
        _clearVersion.value = _clearVersion.value + 1
    }

    private suspend fun writeInput(bytes: ByteArray) {
        val fd = masterFd
        if (fd < 0) return
        // PTY master writes may return a short count at PIPE_BUF (~4096) boundaries
        // or under backpressure. Loop until all bytes are written; cap per-call size
        // to CHUNK so large pastes don't monopolize the PTY or block the caller.
        var off = 0
        while (off < bytes.size) {
            val take = minOf(CHUNK_SIZE, bytes.size - off)
            val rc = pty.writeBytes(fd, bytes, off, take)
            if (rc < 0) {
                Log.w(TAG, "writeBytes failed: errno=${-rc}")
                return
            }
            if (rc == 0) {
                // Shouldn't happen on a healthy fd; bail rather than spin.
                Log.w(TAG, "writeBytes returned 0 at off=$off size=${bytes.size}")
                return
            }
            off += rc
            // Yield after each chunk so the PTY reader side has time to drain.
            if (off < bytes.size) kotlinx.coroutines.yield()
        }
    }

    /**
     * One-line notice of what `/var/minis` means in this terminal. A chat's
     * terminal shares that chat's workspace with its agent; the global one
     * belongs to no chat, and saying so up front prevents "I saved it in the
     * terminal and the agent can't see it".
     */
    private fun banner(sessionId: String?): String =
        if (sessionId != null) {
            "\u001b[2m[Minis] /var/minis/{workspace,attachments,offloads,browser} are this chat's " +
                "(session ${sessionId.take(8)}) — the agent in that chat sees the same files.\u001b[0m\r\n"
        } else {
            "\u001b[2m[Minis] Global terminal — not tied to any chat. /var/minis/workspace here is NOT " +
                "any chat's workspace; open the terminal from a chat's menu to work in its files. " +
                "Shared: /var/minis/{shared,memory,skills}.\u001b[0m\r\n"
        }

    private fun buildInteractiveCommand(sessionId: String?): List<String> {
        check(PRootKernel.isBooted) { "PRootKernel must be booted" }
        val rootfsManager = RootfsManager.getInstance(context)
        val cmd = mutableListOf<String>()
        cmd.add(rootfsManager.prootBinary.absolutePath)
        cmd.add("-0")
        // T141: see PRootKernel.buildProotCommand for rationale — translates
        // hardlinks to symlinks so apk install of binutils/gcc works.
        cmd.add("--link2symlink")
        cmd.add("-r"); cmd.add(rootfsManager.rootfsDir.absolutePath)
        cmd.add("-b"); cmd.add("/dev")
        cmd.add("-b"); cmd.add("/proc")
        cmd.add("-b"); cmd.add("/sys")
        cmd.add("-w"); cmd.add("/root")

        // [T-android-session-private-mounts] The same mount set the agent's
        // shell for [sessionId] gets (SessionMounts is the single builder), so
        // a file saved here is the file the agent sees. This used to replay
        // the global PRootKernel.bindMounts, whose per-session entries were
        // whichever chat last built a shell — a random chat's workspace.
        // No session (global entry): global dirs and external mounts only.
        cmd.addAll(SessionMounts.toProotArgs(SessionMounts.forContext(context, sessionId).mounts))

        val handlers = NativeOffloadServer.registeredHandlers
        // [T-native-offload-bind] Only when our server is listening: otherwise
        // the handler stubs run and report the CLI unavailable, instead of
        // proot connecting to a name another process holds (and hanging).
        if (handlers.isNotEmpty() && NativeOffloadServer.awaitListening()) {
            cmd.add("--native-offload=${NativeOffloadServer.socketName}:${handlers.joinToString(",")}")
        }

        // [T-android-fake-netlink-tty-parity] Same rtnetlink emulation the
        // agent's shell gets — see PRootKernel.buildProotCommand, which is the
        // authoritative copy of this rationale.
        //
        // c9318f42f added `--fake-netlink` to that builder only, so the two
        // ways into the sandbox disagreed: a tool run by the agent saw an
        // (empty) interface list, while the SAME tool typed into this terminal
        // hit the real AF_NETLINK refusal from Android's untrusted_app SELinux
        // domain. A sandbox that behaves differently depending on which screen
        // you launched from is a debugging trap regardless of which behaviour
        // is the better one, so the flag is mirrored here.
        //
        // The ⚠️ on the original still stands, and now covers this call site
        // too: an empty interface list is a deliberate lie that unblocks
        // callers which only need enumeration to succeed, at the cost of
        // moving the failure later for callers that then bind a local address.
        // Whatever exposure decision that flag gets, both builders take it
        // together.
        cmd.add("--fake-netlink")
        // [FEAT-261021-11] Shell transparent forwarding (see PRootKernel).
        cmd.addAll(com.openminis.app.network.ShellTransparentNet.prootArgs(rootfsManager.prootBinary))

        // Login + interactive so /etc/profile is sourced (readline, history, color aliases).
        cmd.add("/bin/sh")
        cmd.add("-l")
        cmd.add("-i")
        return cmd
    }
}
