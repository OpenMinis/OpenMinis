import Foundation
import SQLite3
import os.log

private let logger = AppLogger(category: "ISHCoordinator")

/// Result of a coordinated shell command execution.
struct ISHCommandResult {
    let output: String
    let exitCode: Int
}

/// Errors specific to the execution coordinator.
enum ISHCoordinatorError: Error, LocalizedError {
    case kernelNotBooted
    case noSession
    /// [FEAT-261107-03] The diagnostics switch keeps the shell runtime off.
    case disabledByDiagnostics

    var errorDescription: String? {
        switch self {
        case .kernelNotBooted: return "iSH kernel is not booted"
        case .noSession: return "No session ID provided"
        case .disabledByDiagnostics:
            return "The shell runtime is turned off by a diagnostics switch (Settings > Logs > Crash Diagnostics > "
                + "Do Not Start the Shell Runtime). Shell commands are unavailable until the user turns it off and restarts Minis."
        }
    }
}

/// Global coordinator for iSH shell execution. Commands run concurrently
/// — across sessions AND within the same session — because each
/// `executeExecutable("/bin/sh", stdinData:…, fsContext:…)` call forks
/// a fresh sh process with its own PID, its own stdin/stdout/stderr
/// pipes, and a per-process fs_context routing token. There is no
/// shared PTY or shell instance to serialize behind.
///
/// `perSessionInflight` is retained ONLY for stop / preempt bookkeeping
/// (so the stop button can enumerate every live PID for the session and
/// kill them). The historical FIFO wait-for-head logic was removed
/// 2026-05-25 because it made concurrent tool dispatch (TaskGroup
/// fan-out of N shell_execute calls) silently serialize at the
/// coordinator, defeating the upper-layer parallelism.
actor ISHExecutionCoordinator {
    static let shared = ISHExecutionCoordinator()

    /// [T-ish-killpg-main-thread-watchdog] Every `killProcessGroup` runs here,
    /// never on the main thread.
    ///
    /// That call takes iSH's kernel-wide `pids_lock` and then scans all
    /// MAX_PID (32768) slots, signalling matches. Whenever a guest task already
    /// holds `pids_lock` — which is routine while commands are running — the
    /// caller blocks until it is released. Doing that on the main thread is a
    /// 0x8BADF00D waiting to happen: the scene-update watchdog allows 10s of
    /// WALL CLOCK time and does not care that the app is idle. The field crash
    /// (1.14(17), iOS 27) caught exactly that — main stuck in
    /// `__psynch_mutexwait` under `killProcessGroup`, with the app having burnt
    /// 0.069s of CPU, i.e. purely blocked.
    ///
    /// Serial on purpose: concurrent sweeps would contend on the same kernel
    /// lock and multiply the wait rather than shorten it.
    static let killQueue = DispatchQueue(label: "com.openminis.ish.killpg", qos: .userInitiated)

    /// [T-shell-spawn-stall-stop] Where `runCommand` calls
    /// `ISHShellExecutor.executeExecutable`, instead of on the actor.
    ///
    /// Serial, like the actor it replaces for this call: spawns stay one at a
    /// time, and a wedged kernel blocks one thread here rather than one per
    /// queued command. Stop and the timeout are armed before a command is
    /// queued here, so a spawn stuck in this queue - or waiting behind one
    /// that is - can still be stopped or time out.
    static let spawnQueue = DispatchQueue(label: "com.openminis.ish.spawn", qos: .userInitiated)

    /// [T-shell-spawn-stall-stop] Shortest wait before a spawn that has not
    /// returned is given up on, even when the command's own timeout is
    /// shorter: a healthy spawn takes milliseconds, and a tiny timeout must
    /// not turn a slow-but-working spawn into "the terminal did not respond".
    static let spawnStallFloor: TimeInterval = 10

    /// [T-ish-shell-timeout-preserve-output] Cap on the partial output a
    /// timed-out command may hand back.
    ///
    /// Only bounds the in-memory mirror kept for the timeout path; the caller
    /// (`AIChatViewModel+ISHCommand.runRaw`) still applies its own head+tail
    /// truncation to whatever comes back, so this is not the model-facing
    /// limit. Sized well above that one so the mirror never becomes the
    /// binding constraint in practice, while still stopping a command that
    /// prints in a tight loop for its entire timeout from growing this
    /// without bound.
    static let kMaxPartialOutputChars = 256_000

    // MARK: - State

    /// Tracks the most recently mounted session — kept for backward compat
    /// with consumers that still rely on `mountedSessionIdSnapshot`. Once the
    /// change-event tracker is fully migrated to fs_context based routing
    /// this field can go away.
    private(set) var mountedSessionId: String? {
        didSet {
            Self.mountedSidLock.lock()
            Self.mountedSidStorage = mountedSessionId
            Self.mountedSidLock.unlock()
        }
    }

    /// Per-session ordered queue of in-flight execute() PIDs. The head is
    /// the currently-running command for that session; the tail is the next
    /// to run. A session can only have one shell at a time today; cross-
    /// session commands run concurrently.
    private struct InflightExec {
        let id: UUID
        /// [T-shell-stop-owner] The session that ISSUED the command. A sub
        /// agent runs in its parent's workspace, so its commands are filed
        /// under the parent's `sessionId` key — without an owner, a Stop in
        /// one agent killed every sibling's and the parent's shell too.
        let ownerId: String?
        var pid: Int32 = 0
        let startTime: Date
        var preempted: Bool = false
        var waiterContinuation: CheckedContinuation<Void, Error>?
    }
    private var perSessionInflight: [String: [InflightExec]] = [:]

    /// Set of sessions for which the static (memory/skills/shared/external)
    /// mount layer has been initialized. The per-session 4 buckets are now
    /// handled by MinisFsRouter's hook, not by bind_mount, so they don't
    /// need to be re-mounted on session switch.
    private var staticMountsInitialized: Set<String> = []

    /// Maps linux mount paths (e.g. "/var/minis/memory") to their host
    /// persistent URLs. Holds only the static (global) mounts and external
    /// folders today. Per-session buckets are no longer in this map; use
    /// MinisFsRouter to resolve their host paths.
    private var mountedPaths: [String: URL] = [:]

    // MARK: - Constants

    private let preemptTimeout: TimeInterval = 600 // 10 minutes

    // MARK: - Public API

    /// Execute a shell command within a session's mount context.
    /// Fully concurrent — both cross-session AND same-session calls fan
    /// out in parallel. Each invocation forks an independent /bin/sh
    /// process with its own pipes and fs_context token; there is no
    /// shared PTY to serialize behind.
    /// [T-concurrent-tools 2026-05-25]
    func execute(
        sessionId: String,
        command: String,
        timeout: TimeInterval?,
        ownerId: String? = nil,
        lineCallback: @escaping (String) -> Void,
        pidCallback: @escaping (Int32) -> Void
    ) async throws -> ISHCommandResult {
        guard ISHKernel.shared.isBooted else {
            throw ISHKernel.isShellRuntimeDisabledForDiagnostics()
                ? ISHCoordinatorError.disabledByDiagnostics : ISHCoordinatorError.kernelNotBooted
        }

        // Register ourselves in the in-flight table purely for
        // stop/preempt visibility — we do NOT wait for prior entries.
        let myId = UUID()
        let head = InflightExec(id: myId, ownerId: ownerId, startTime: Date())
        perSessionInflight[sessionId, default: []].append(head)
        syncInflightPidSnapshot()

        try Task.checkCancellation()

        mountedSessionId = sessionId
        ensureStaticMountsInitialized(for: sessionId)

        let fsContext = MinisFsRouter.shared.context(for: sessionId)

        defer {
            // Dequeue self. No waiters to wake — concurrent dispatch.
            if var queue = perSessionInflight[sessionId],
               let idx = queue.firstIndex(where: { $0.id == myId }) {
                queue.remove(at: idx)
                perSessionInflight[sessionId] = queue.isEmpty ? nil : queue
                syncInflightPidSnapshot()
            }
        }

        return try await runCommand(
            sessionId: sessionId,
            myId: myId,
            ownerId: ownerId,
            fsContext: fsContext,
            command: command,
            timeout: timeout,
            lineCallback: lineCallback,
            pidCallback: pidCallback
        )
    }

    /// Called from loadSession() for UI readiness. Per-session buckets are
    /// routed by MinisFsRouter's hook now (no bind-mount swap needed), so
    /// this just kicks off the one-time static mount layer and remembers
    /// the most-recently-active session for backward-compat consumers.
    func mountForSession(_ sessionId: String) {
        // [MOUNT-DIAG] So we can see the exact ordering between session load
        // and the deferred external-mount snapshot apply.
        let booted = ISHKernel.shared.isBooted
        let snapCount = Self.getExternalMountSnapshot().count
        logger.info("MOUNT-DIAG mountForSession-entry sid=\(sessionId) booted=\(booted) externalSnapshotCount=\(snapCount) staticInit=\(self.staticMountsInitialized.count)")
        guard booted else {
            logger.warning("MOUNT mountForSession(\(sessionId)) skipped — kernel not booted")
            mountedSessionId = nil
            return
        }
        _ = MinisFsRouter.shared.context(for: sessionId)
        ensureStaticMountsInitialized(for: sessionId)
        mountedSessionId = sessionId
    }

    /// Ensure the static mount layer (memory/skills/shared + external folders)
    /// is in place. Safe to call repeatedly; idempotent at the iSH kernel level.
    func ensureMounted(for sessionId: String) {
        guard ISHKernel.shared.isBooted else {
            logger.warning("MOUNT ensureMounted(\(sessionId)) skipped — kernel not booted")
            return
        }
        ensureStaticMountsInitialized(for: sessionId)
        if mountedSessionId == nil { mountedSessionId = sessionId }
    }

    private func ensureStaticMountsInitialized(for sessionId: String) {
        // Static mounts are session-independent, but performMount needs a sid
        // to log against; once the first session has initialized them, all
        // others are no-ops. The per-session buckets are NOT touched here —
        // they're hooked by MinisFsRouter.
        if !staticMountsInitialized.isEmpty { return }
        performMount(sessionId)
        staticMountsInitialized.insert(sessionId)
    }

    #if DEBUG
    /// DEBUG-only snapshot of the current mount table, for diagnostic logging
    /// from call sites that need to print mount state.
    func debugMountSnapshot() -> (sessionId: String?, paths: [String: URL]) {
        return (mountedSessionId, mountedPaths)
    }
    #endif

    /// Resolve a Linux path under /var/minis/ to its current host URL.
    /// Tries the static bind-mount table first (memory/skills/shared +
    /// external folders), then falls back to MinisFsRouter for the per-
    /// session buckets. Per-session lookups need a sessionId because the
    /// router routes by fs_context; pass it via `sessionId` for those paths.
    func hostURL(for linuxPath: String, sessionId: String? = nil) -> URL? {
        for (prefix, hostBase) in mountedPaths {
            if linuxPath == prefix {
                return hostBase
            }
            if linuxPath.hasPrefix(prefix + "/") {
                let sub = String(linuxPath.dropFirst(prefix.count + 1))
                return hostBase.appendingPathComponent(sub)
            }
        }
        if let sid = sessionId ?? mountedSessionId,
           let url = MinisFsRouter.shared.hostURL(forGuest: linuxPath, sid: sid) {
            return url
        }
        return nil
    }

    /// Kill all currently-running commands across every session. Kept as the
    /// "broad stop" used by emergency cancel paths.
    func stopCurrentCommand() {
        for (sid, queue) in perSessionInflight {
            for entry in queue where entry.pid > 0 {
                let pid = entry.pid
                // [T-ish-killpg-main-thread-watchdog] Off the actor's executor:
                // killProcessGroup can block on the kernel's pids_lock, and
                // holding the coordinator actor for that stalls every other
                // session's command dispatch behind it.
                Self.killQueue.async {
                    logger.info("Coordinator stopping command pid=\(pid) sid=\(sid)")
                    ISHShellExecutor.killProcessGroup(pid)
                }
            }
        }
    }

    /// Kill any in-flight command(s) for the given session only. Used by the
    /// per-session cancel path.
    func stopCurrentCommand(sessionId: String) {
        guard let queue = perSessionInflight[sessionId] else { return }
        for entry in queue where entry.pid > 0 {
            let pid = entry.pid
            // [T-ish-killpg-main-thread-watchdog] See stopCurrentCommand().
            Self.killQueue.async {
                logger.info("Coordinator stopping command pid=\(pid) sid=\(sessionId)")
                ISHShellExecutor.killProcessGroup(pid)
            }
        }
    }

    /// Drop in-flight state when a session is deleted/cleared. Does not kill
    /// processes — the caller should stopCurrentCommand(sessionId:) first if
    /// it wants a hard stop.
    func sessionDidTerminate(sessionId: String) {
        perSessionInflight[sessionId] = nil
        syncInflightPidSnapshot()
        staticMountsInitialized.remove(sessionId)
        if mountedSessionId == sessionId { mountedSessionId = nil }
    }

    // MARK: - Private

    /// Kill the head command in `sessionId`'s queue if it has exceeded the
    /// preempt timeout AND has at least one waiter queued behind it.
    @discardableResult
    private func preemptIfNeeded(sessionId: String) -> Bool {
        guard let queue = perSessionInflight[sessionId],
              queue.count >= 2,
              let head = queue.first,
              head.pid > 0,
              Date().timeIntervalSince(head.startTime) >= preemptTimeout
        else { return false }
        logger.warning("Preempting command (pid \(head.pid), sid \(sessionId)) — exceeded \(self.preemptTimeout)s with \(queue.count - 1) waiter(s)")
        ISHShellExecutor.killProcess(head.pid, withSignal: 15)
        return true
    }

    /// Remove a cancelled waiter from its session queue.
    private func cancelInflightWaiter(sessionId: String, id: UUID) {
        guard var queue = perSessionInflight[sessionId],
              let idx = queue.firstIndex(where: { $0.id == id })
        else { return }
        let entry = queue.remove(at: idx)
        perSessionInflight[sessionId] = queue.isEmpty ? nil : queue
        syncInflightPidSnapshot()
        entry.waiterContinuation?.resume(throwing: CancellationError())
    }

    /// Bridge ISHShellExecutor's callback API to async/await.
    private func runCommand(
        sessionId: String,
        myId: UUID,
        ownerId: String?,
        fsContext: UInt64,
        command: String,
        timeout: TimeInterval?,
        lineCallback: @escaping (String) -> Void,
        pidCallback: @escaping (Int32) -> Void
    ) async throws -> ISHCommandResult {
        let effectiveTimeout = timeout ?? 300 // 5 minute default

        // Load user-defined env vars (nonisolated, reads from disk + Keychain)
        let customEnv = EnvVarStore.shared.allAsDict()

        // Feed the command as a script via stdin pipe to /bin/sh.
        // This avoids shell quoting issues with multi-line or special-char commands.
        // The command runs inside a subshell with stdin redirected to /dev/null,
        // so child processes (e.g. stdio MCP servers) get immediate EOF instead of
        // inheriting the spent pipe and hanging forever. Pipe input within the
        // command (e.g. echo "data" | cmd) still works because the shell creates
        // new pipes that override the subshell's fd 0.
        //
        // The `{ exec 0</dev/null; } 2>/dev/null` form only silences stderr for the
        // exec builtin itself (in case /dev/null is missing from meta.db), without
        // persistently redirecting the subshell's fd 2 — the command's own stderr
        // must still reach us so `--help` text and error messages are captured.
        // [T-heredoc-trailing-newline] The command is wrapped in a subshell and
        // must be followed by a NEWLINE before the closing `)`. Without it, a
        // command ending in a heredoc terminator (…\nEOF) becomes `…\nEOF)` —
        // the `)` glued onto the terminator line, so ash never recognises the
        // terminator and fails deterministically with
        // `unexpected end of file (expecting ")")`. A newline puts the closing
        // `)` on its own line; it is a no-op for every other command.
        let scriptContent = "cd /root\n({ exec 0</dev/null; } 2>/dev/null || true; \(command)\n)\n"
        let stdinData = scriptContent.data(using: .utf8)

        return try await withCheckedThrowingContinuation { continuation in
            // [T-ish-continuation-double-resume] `resumed` is read and written
            // from up to four different threads, so a bare `var` cannot guard
            // the continuation: the check and the set are separate operations
            // and two racers can both pass the check. Resuming a
            // CheckedContinuation twice is a fatalError — the EXC_BREAKPOINT
            // (SIGTRAP) crash reported 2026-08-14 21:26 on iOS 27 under
            // "github triggered action", i.e. a long command finishing right at
            // its timeout boundary.
            //
            // The racing paths and their queues:
            //   completion  — main queue, via processDidExit's dispatch_after
            //   completion  — GLOBAL UTILITY queue, via sweepStaleContexts →
            //                 finalizeContext (ISHShellExecutor.m:246); this is
            //                 why "both are on main" is not true
            //   pid < 0     — the calling thread, synchronously
            //   timeout     — main queue, via asyncAfter
            //
            // The lock covers ONLY the test-and-set. `continuation.resume` is
            // deliberately called OUTSIDE it: that hands control back to the
            // suspended async function, and running it under a lock is exactly
            // the "arbitrary caller code while holding a lock" hazard that
            // ISHShellExecutor's own sweeper documents. Both the lock and the
            // flag are per-call locals, so there is no cross-command contention.
            let resumeLock = NSLock()
            var resumed = false
            /// True for exactly one caller — the one that owns the resume.
            func claimResume() -> Bool {
                resumeLock.lock()
                defer { resumeLock.unlock() }
                if resumed { return false }
                resumed = true
                return true
            }
            var timeoutWork: DispatchWorkItem?

            // [T-ish-shell-timeout-preserve-output] Mirror every line the
            // command emits, so a timeout can hand back what it actually
            // printed instead of only announcing that it died.
            //
            // The timeout path cannot read the executor's own buffer: its
            // `ISHShellExecutionResult` is built by the completion callback,
            // which by definition never runs for a command we killed. But the
            // line callback has already delivered every one of those lines, so
            // keeping a copy here costs one append per line and needs no new
            // plumbing through ISHShellExecutor.
            //
            // Locked, not a bare `var`: lines arrive on the MAIN queue
            // (ISHShellExecutor dispatches them there) while the timeout body
            // runs on `killQueue`, so the two genuinely race. The lock is a
            // per-call local, so there is no cross-command contention.
            let partialLock = NSLock()
            var partialLines: [String] = []
            /// Index of the oldest line still kept. Lines before it have been
            /// evicted; the array is compacted lazily so eviction stays O(1).
            var partialHead = 0
            /// Total characters mirrored, tracked separately so the cap can be
            /// enforced without re-measuring the whole array on every line.
            var partialChars = 0
            /// True once the cap dropped at least one line.
            var partialTruncated = false

            func recordPartial(_ line: String) {
                partialLock.lock()
                defer { partialLock.unlock() }
                // Bound the mirror. A runaway command (a tight loop printing
                // for its whole timeout) would otherwise let this grow without
                // limit in a path whose entire purpose is failure handling.
                // The caller truncates for the model separately; this cap only
                // stops the mirror itself becoming the problem.
                //
                // [T-ish-shell-timeout-keep-tail] Keep the TAIL, not the head.
                // The line that explains a hang (the last error, the prompt it
                // is waiting on) is printed right before it, so dropping new
                // lines once full threw away exactly the part this mirror
                // exists to preserve. Evict the oldest lines instead, always
                // keeping at least the newest one.
                partialLines.append(line)
                partialChars += line.count + 1
                while partialChars > Self.kMaxPartialOutputChars,
                      partialLines.count - partialHead > 1 {
                    partialChars -= partialLines[partialHead].count + 1
                    partialHead += 1
                    partialTruncated = true
                }
                if partialHead > 4096, partialHead * 2 > partialLines.count {
                    partialLines.removeFirst(partialHead)
                    partialHead = 0
                }
            }

            /// Snapshot of the newest output the command printed before it
            /// was killed.
            func partialSnapshot() -> (text: String, truncated: Bool) {
                partialLock.lock()
                defer { partialLock.unlock() }
                return (partialLines[partialHead...].joined(separator: "\n"), partialTruncated)
            }

            /// Hand back what the command printed, then why the transcript
            /// stops. The notice goes AFTER the output: the model reads in
            /// order, and the last thing it should see is why it ends.
            /// [T-ish-shell-timeout-preserve-output]
            func outputEndingWith(_ notice: String, emptyNotice: String) -> String {
                let snapshot = partialSnapshot()
                if snapshot.text.isEmpty { return emptyNotice }
                // The dropped part is the OLDEST output, so say so where it
                // would have been: above what was kept.
                let kept = snapshot.truncated
                    ? "[Earlier output beyond the last \(Self.kMaxPartialOutputChars) chars was dropped]\n\n" + snapshot.text
                    : snapshot.text
                return kept + "\n\n" + notice
            }

            // [T-shell-spawn-stall-stop] The pid as the spawn hands it over.
            // Stop and the timeout are armed BEFORE the spawn (below), so
            // they can fire while it has not returned; SpawnHandoff decides,
            // under one lock, whether they act on a pid or end a call that
            // never started - and then reaps a pid that arrives too late.
            let handoff = SpawnHandoff()

            // [T-shell-stop-abandon] Stop sends the kill, but a task blocked
            // inside a host syscall (an iCloud / File Provider folder waiting
            // to sync) cannot act on it until that call returns - possibly
            // never. Waiting for its exit left the tool "running" with a
            // Stop button that did nothing. Stop therefore also arms this:
            // if the command has not exited `stopAbandonGrace` after the
            // kill, the tool gets its result now and the process is left
            // behind (its reader context is released so it does not leak).
            func abandon() {
                guard claimResume() else { return }
                timeoutWork?.cancel()
                Self.unregisterAbandon(myId)
                Task { await self.recordInflightPid(sessionId: sessionId, id: myId, pid: 0) }
                pidCallback(0)
                guard let pid = handoff.endUnlessSpawned() else {
                    let notice = SpawnHandoff.notStartedMessage(.stopped)
                    logger.warning("[ShellStop] stopped before the spawn returned sid=\(sessionId.prefix(8)) — the terminal did not answer the spawn request")
                    continuation.resume(returning: ISHCommandResult(output: notice, exitCode: -1))
                    return
                }
                let notice = "[Stopped by user. The command did not exit within \(Int(Self.stopAbandonGrace))s of the stop signal - it is probably blocked in file I/O (for example an iCloud folder waiting to sync) - so Minis stopped waiting for it.]"
                let output = outputEndingWith(notice, emptyNotice: notice)
                logger.warning("[ShellStop] abandoned pid=\(pid) sid=\(sessionId.prefix(8)) — no exit \(Self.stopAbandonGrace)s after stop")
                continuation.resume(returning: ISHCommandResult(output: output, exitCode: -1))
                Self.killQueue.async { ISHShellExecutor.finalizeTimedOutPid(pid) }
            }
            Self.registerAbandon(myId, sessionId: sessionId, ownerId: ownerId, abandon)

            // Timeout safety net
            let work = DispatchWorkItem { [weak self] in
                guard claimResume() else { return }
                Self.unregisterAbandon(myId)
                // [T-shell-stop-abandon] The tool gets its result FIRST; the
                // kill follows on killQueue. killProcessGroup takes the
                // kernel's pids_lock and can block for an unbounded time, and
                // killQueue is serial - doing the kill before the resume (and
                // scheduling this on killQueue at all) let one blocked kill
                // hold every later timeout and Stop behind it, so a command
                // stuck in host I/O outlived its own timeout.
                Task { await self?.recordInflightPid(sessionId: sessionId, id: myId, pid: 0) }
                pidCallback(0)
                guard let pid = handoff.endUnlessSpawned() else {
                    let notice = SpawnHandoff.notStartedMessage(.timedOut(seconds: Int(max(effectiveTimeout, Self.spawnStallFloor))))
                    logger.warning("Command timed out after \(max(effectiveTimeout, Self.spawnStallFloor))s before its spawn returned sid=\(sessionId.prefix(8)) — the terminal did not answer the spawn request")
                    continuation.resume(returning: ISHCommandResult(output: notice, exitCode: -1))
                    return
                }
                let notice = "[Command timed out after \(Int(effectiveTimeout))s"
                let timedOutput = outputEndingWith(
                    notice + " — above is partial output captured before the timeout]",
                    emptyNotice: notice + " with no output captured]")
                logger.warning("Command timed out after \(effectiveTimeout)s — killing process group pid=\(pid), preserving \(timedOutput.count) chars of output")
                continuation.resume(returning: ISHCommandResult(output: timedOutput, exitCode: -1))
                Self.killQueue.async {
                    // [T-ish-thread-leak] Reap the WHOLE process group, not
                    // just the root pid: killProcessGroup sweeps pgid +
                    // descendants with a SIGTERM -> SIGKILL escalation.
                    ISHShellExecutor.killProcessGroup(pid)
                    // [T-ish-shell-timeout-leak] Release the execution context
                    // ourselves instead of waiting for an exit notification
                    // that never comes for an already-reaped zombie (its two
                    // reader threads would poll a dead pipe forever). After
                    // the kill, and a no-op if the command exited in time.
                    ISHShellExecutor.finalizeTimedOutPid(pid)
                }
            }
            timeoutWork = work
            // [T-shell-spawn-stall-stop] The timeout itself is armed when the
            // spawn returns a pid (below), so it counts from the start of the
            // command exactly as it always has - a short `timeout` still means
            // "start, then stop after N s", never "did not start". What is armed
            // HERE, before the spawn, is only a guard for the spawn never
            // returning: it fires after the timeout or `spawnStallFloor`,
            // whichever is longer, and does nothing once a pid exists.
            let spawnGuard = DispatchWorkItem {
                guard handoff.currentPid == 0, !work.isCancelled else { return }
                work.perform()
            }
            // Not on killQueue (see above): a blocked kill there must not
            // delay the timeout itself.
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + max(effectiveTimeout, Self.spawnStallFloor),
                execute: spawnGuard
            )

            // [T-shell-spawn-stall-stop] The spawn runs on spawnQueue, not
            // here on the actor. When the iSH kernel wedges (field 2026-10-13:
            // no fork for 30 min), executeExecutable never returns; on the
            // actor that held every later command out of execute(), so none of
            // them registered anything Stop or a timeout could reach. Now the
            // actor is free, Stop and the timeout above end the call, and the
            // stuck spawn only holds spawnQueue - which is serial, so spawns
            // stay one at a time exactly as they were on the actor, and a
            // wedged kernel costs one blocked thread, not one per command.
            // We stop WAITING for a stuck spawn; nothing can interrupt it.
            // Immutable copy for the spawn closure (armed above, never
            // reassigned). DispatchWorkItem is not marked Sendable, but
            // cancel() is documented thread-safe, which is all this does.
            nonisolated(unsafe) let armedTimeout = work
            Self.spawnQueue.async { [weak self] in
                let pid = ISHShellExecutor.executeExecutable(
                    "/bin/sh",
                    arguments: nil,
                    // [T-envvar-disable] Always the current set, even empty. The
                    // executor adds nothing for nil today (no fallback to the
                    // kernel's terminal environment), but an explicit dictionary
                    // keeps "exactly the enabled variables" independent of that.
                    environment: customEnv,
                    stdinData: stdinData,
                    fsContext: fsContext,
                    lineCallback: { line, _ in
                    recordPartial(line)
                    lineCallback(line)
                }, completion: { [weak self] result in
                    guard claimResume() else { return }
                    armedTimeout.cancel()
                    Self.unregisterAbandon(myId)

                    Task { await self?.recordInflightPid(sessionId: sessionId, id: myId, pid: 0) }

                    var output = result.output
                    let errOutput = result.errorOutput
                    if !errOutput.isEmpty {
                        output += (output.isEmpty ? "" : "\n") + errOutput
                    }

                    if result.exitCode != 0 && !output.contains("exit code") {
                        output += "\n(exit code: \(result.exitCode))"
                    }

                    if output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        output = "(command completed with no output)"
                    }

                    logger.info("Command completed. Exit code: \(result.exitCode), output: \(output.count) chars")
                    continuation.resume(returning: ISHCommandResult(output: output, exitCode: Int(result.exitCode)))
                })

                switch handoff.spawnReturned(pid) {
                case .running(let pid):
                    // Track PID
                    Task { await self?.recordInflightPid(sessionId: sessionId, id: myId, pid: pid) }
                    pidCallback(pid)
                    // The command's own timeout, from now (see spawnGuard).
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + effectiveTimeout,
                        execute: armedTimeout
                    )
                case .reapLate(let late):
                    // Stop or the timeout already answered the tool while this
                    // spawn was stuck; the process it finally made has no one
                    // waiting for it. Reap it; its completion (if any) finds
                    // the resume claimed and does nothing.
                    logger.warning("[ShellStop] spawn returned pid=\(late) after the call had ended sid=\(sessionId.prefix(8)) — reaping it")
                    Self.killQueue.async {
                        ISHShellExecutor.killProcessGroup(late)
                        ISHShellExecutor.finalizeTimedOutPid(late)
                    }
                case .failed(let code):
                    guard claimResume() else { return }
                    armedTimeout.cancel()
                    Self.unregisterAbandon(myId)
                    let errorMsg: String
                    switch ISHShellExecutorError(rawValue: Int(code)) {
                    case .processCreationFailed:
                        errorMsg = "Failed to create process"
                    case .execFailed:
                        errorMsg = "Failed to execute command"
                    case .timeout:
                        errorMsg = "Command timed out"
                    case .cancelled:
                        errorMsg = "Command cancelled"
                    default:
                        errorMsg = "Execution error (code: \(code))"
                    }
                    logger.error("ISHShellExecutor failed: \(errorMsg)")
                    continuation.resume(returning: ISHCommandResult(output: "Error: \(errorMsg)", exitCode: -1))
                case .lateFailure:
                    break
                }
            }
        }
    }

    private func recordInflightPid(sessionId: String, id: UUID, pid: Int32) {
        guard var queue = perSessionInflight[sessionId],
              let idx = queue.firstIndex(where: { $0.id == id })
        else { return }
        queue[idx].pid = pid
        perSessionInflight[sessionId] = queue
        // The pid is only known here, so this is the sync that actually makes
        // a running command killable from the nonisolated stop path.
        syncInflightPidSnapshot()
    }

    // MARK: - Mount Logic

    /// Bind-mount a session's minis directories into iSH-visible /var/minis/.
    private func performMount(_ sid: String) {
        let mountStart = CFAbsoluteTimeGetCurrent()
        let fm = FileManager.default

        logger.info("MOUNT START for session \(sid)")

        // [MOUNT-DIAG] Capture external-snapshot state as performMount sees it.
        // If this prints 0 entries on a cold launch where the user has mounts
        // configured, the cold-start race is confirmed: performMount ran
        // before MountedFoldersManager.activateAll's resolve task pushed the
        // snapshot. The subsequent applyExternalMountSnapshot() (kicked from
        // pushExternalMountSnapshot once resolve finishes) should fix it up.
        let extSnap = Self.getExternalMountSnapshot()
        let booted = ISHKernel.shared.isBooted
        logger.info("MOUNT-DIAG performMount-entry sid=\(sid) booted=\(booted) snapshotCount=\(extSnap.count) staticInit=\(self.staticMountsInitialized.count)")

        // Ensure parent dirs exist in meta.db
        ensureParentDirsInMetaDB(for: "\(AIChatViewModel.minisLinuxBaseDir)/placeholder")
        ensureFakefsMetadata(for: AIChatViewModel.minisLinuxBaseDir, isDirectory: true)

        // Only the global (cross-session) directories are bind-mounted here.
        // The per-session buckets (offloads/attachments/workspace/browser) are
        // routed dynamically by MinisFsRouter's path-translate hook based on
        // the calling task's fs_context, so they don't need a static mount and
        // don't need to be swapped on session change.
        // [DOC-261103-01] The built-in manual: refreshed from the app bundle
        // when its VERSION changed, then bound read-only (fakefs gives EROFS
        // on any write, see MinisManual).
        MinisManual.syncIfNeeded()
        let subdirs: [(persistDir: URL, linuxDir: String, readOnly: Bool)] = [
            (AIChatViewModel.minisMemoryPersistentDir, AIChatViewModel.minisMemoryLinuxDir, false),
            (AIChatViewModel.minisSkillsPersistentDir, AIChatViewModel.minisSkillsLinuxDir, false),
            (AIChatViewModel.minisSharedPersistentDir, AIChatViewModel.minisSharedLinuxDir, false),
            (AIChatViewModel.minisMcpServersPersistentDir, AIChatViewModel.minisMcpServersLinuxDir, false),
            (MinisManual.hostDir, MinisManual.linuxDir, true),
        ]

        for (idx, (persistDir, linuxDir, readOnly)) in subdirs.enumerated() {
            logger.info("MOUNT [\(idx)] === Mounting subdir ===")
            logger.info("MOUNT [\(idx)] linuxDir        = \"\(linuxDir)\"")
            logger.info("MOUNT [\(idx)] linuxDir.count  = \(linuxDir.count)")
            logger.info("MOUNT [\(idx)] linuxDir bytes  = \(Array(linuxDir.utf8).map { String(format: "%02x", $0) }.joined(separator: " "))")
            logger.info("MOUNT [\(idx)] persistDir      = \"\(persistDir.path)\"")
            logger.info("MOUNT [\(idx)] persistDir.count= \(persistDir.path.count)")

            // Ensure persistent directory exists on host
            try? fm.createDirectory(at: persistDir, withIntermediateDirectories: true)

            // Remove old data directory or stale symlink so fakefs_bind_mount can succeed.
            // We must clear the path at data/<linuxDir> so that the C layer can create
            // a symlink there pointing to persistDir.
            if let hostDir = resolveHostPath(linuxDir) {
                logger.info("MOUNT [\(idx)] resolved hostDir = \"\(hostDir.path)\"")
                // Use lstat (not stat) so we can distinguish symlinks from directories.
                // FileManager.attributesOfItem follows symlinks, which breaks detection.
                var lstatBuf = stat()
                let lstatOk = lstat(hostDir.path, &lstatBuf) == 0

                if lstatOk && (lstatBuf.st_mode & S_IFMT) == S_IFLNK {
                    // It's a symlink — check if it resolves to the right place.
                    // Use resolvingSymlinksInPath on both sides to normalize aliases
                    // (e.g. GroupContainersAlias vs "Group Containers" on iOS).
                    let resolvedDest = hostDir.resolvingSymlinksInPath().standardized.path
                    let expectedDest = persistDir.resolvingSymlinksInPath().standardized.path
                    if resolvedDest != expectedDest {
                        logger.info("MOUNT [\(idx)] removing stale symlink (resolved to \(resolvedDest), expected \(expectedDest))")
                        unlink(hostDir.path)
                    } else {
                        logger.info("MOUNT [\(idx)] symlink already correct, skipping removal")
                    }
                } else if lstatOk {
                    // Real file or directory — migrate contents to persistent storage, then remove.
                    // Not into the read-only manual: its contents come from the app only.
                    let isDir = (lstatBuf.st_mode & S_IFMT) == S_IFDIR
                    if isDir && !readOnly {
                        logger.info("MOUNT [\(idx)] migrating real dir to persistDir")
                        if let enumerator = fm.enumerator(at: hostDir, includingPropertiesForKeys: nil, options: []) {
                            while let srcURL = enumerator.nextObject() as? URL {
                                let rel = srcURL.path.replacingOccurrences(of: hostDir.path, with: "")
                                let dstURL = persistDir.appendingPathComponent(rel)
                                if !fm.fileExists(atPath: dstURL.path) {
                                    try? fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                                    try? fm.copyItem(at: srcURL, to: dstURL)
                                }
                            }
                        }
                    }
                    // Force-remove whatever is at hostDir (file, dir, or non-empty dir)
                    // Safety: only remove paths under data/var/minis/ to avoid accidentally
                    // deleting other fakefs directories (e.g. data/dev/) due to path bugs.
                    let dataVarMinis = RootfsManager.shared.dataPath.appendingPathComponent("var/minis").path
                    guard hostDir.path.hasPrefix(dataVarMinis) else {
                        logger.error("MOUNT [\(idx)] SAFETY: refusing removeItem outside var/minis: \(hostDir.path)")
                        break
                    }
                    let kind = isDir ? "dir" : "file"
                    logger.info("MOUNT [\(idx)] removing real \(kind) at \(hostDir.path)")
                    do {
                        try fm.removeItem(at: hostDir)
                    } catch {
                        logger.error("MOUNT [\(idx)] removeItem failed: \(error.localizedDescription)")
                    }
                }
            }

            // Bind mount: creates symlink in data/ pointing to persistDir
            // Log files in the persistent directory before bind mount
            let persistContents = (try? fm.contentsOfDirectory(atPath: persistDir.path)) ?? []
            logger.info("MOUNT [\(idx)] persistDir has \(persistContents.count) items: \(persistContents.joined(separator: ", "))")

            logger.info("MOUNT [\(idx)] calling bindMountPath(\"\(linuxDir)\", toHostPath: \"\(persistDir.path)\", readOnly: \(readOnly))")
            let err = readOnly
                ? ISHKernel.shared.bindMountPath(linuxDir, toHostPath: persistDir.path, readOnly: true)
                : ISHKernel.shared.bindMountPath(linuxDir, toHostPath: persistDir.path)
            if err < 0 {
                logger.error("MOUNT [\(idx)] bind mount FAILED: \(linuxDir) -> \(persistDir.path) err=\(err)")
            } else {
                logger.info("MOUNT [\(idx)] bind mount OK: \(linuxDir) -> \(persistDir.path)")
                mountedPaths[linuxDir] = persistDir

                // Verify: list files visible via the host symlink path after mount
                if let hostDir = resolveHostPath(linuxDir) {
                    // Check what the symlink points to
                    var lstatBuf2 = stat()
                    if lstat(hostDir.path, &lstatBuf2) == 0 && (lstatBuf2.st_mode & S_IFMT) == S_IFLNK {
                        let symlinkTarget = try? fm.destinationOfSymbolicLink(atPath: hostDir.path)
                        logger.info("MOUNT [\(idx)] symlink at \(hostDir.path) -> \(symlinkTarget ?? "nil")")
                    } else {
                        logger.info("MOUNT [\(idx)] hostDir \(hostDir.path) is NOT a symlink (or doesn't exist)")
                    }
                    let hostContents = (try? fm.contentsOfDirectory(atPath: hostDir.path)) ?? []
                    logger.info("MOUNT [\(idx)] hostDir after mount has \(hostContents.count) items: \(hostContents.joined(separator: ", "))")
                }

                // Register existing files in meta.db so iSH fakefs can see them (recursive)
                let metaStart = CFAbsoluteTimeGetCurrent()
                let registered = registerFakefsMetadataRecursively(for: persistDir, linuxPrefix: linuxDir)
                let metaMs = (CFAbsoluteTimeGetCurrent() - metaStart) * 1000
                logger.info("MOUNT [\(idx)] registered \(registered) meta.db entries (batch) in \(String(format: "%.1f", metaMs))ms")
            }
        }

        // After session-scoped mounts, also bind-mount every user-mounted
        // external folder (see MountedFoldersManager) so iSH shell can read/write
        // them just like /var/minis/shared.
        mountExternalFoldersLocked()

        let elapsed = (CFAbsoluteTimeGetCurrent() - mountStart) * 1000
        logger.info("MOUNT bind-mounted \(subdirs.count) dirs for session \(sid) in \(String(format: "%.1f", elapsed))ms")
    }

    /// One entry in an external-folder mount snapshot.
    struct ExternalMountSpec: Sendable {
        let linuxDir: String
        let hostPath: String
        /// When true, iSH will expose this mount as a read-only directory
        /// (mode 0555), so shell writes fail with EACCES.
        let readOnly: Bool
    }

    /// Thread-safe shared snapshot of external-folder mounts. Written by
    /// MountedFoldersManager (main actor) and read by the coordinator actor
    /// during `performMount`. Using a lock instead of actor-isolated state
    /// avoids cross-actor hops during synchronous mount code.
    private static let externalMountLock = NSLock()
    nonisolated(unsafe) private static var externalMountSnapshotStorage: [ExternalMountSpec] = []

    /// Lock-protected mirror of `mountedSessionId`, kept in sync by the
    /// actor's `didSet` observer. Exposed via `mountedSessionIdSnapshot` so
    /// callers running on other actors (e.g. `BrowserUseOffloadBridge` on the
    /// main actor) can read the current mount owner without awaiting this
    /// actor. Without this, every cross-actor peek was a suspension point
    /// that serialized behind whatever was queued on the coordinator —
    /// which, during shell execution, is a continuation parked on the
    /// main-queue completion hop, starving the bridge's MainActor task.
    private static let mountedSidLock = NSLock()
    nonisolated(unsafe) private static var mountedSidStorage: String?

    /// [T-shell-stop-blocked-by-actor] Lock-protected mirror of the live PIDs
    /// in `perSessionInflight`, so STOP can kill them without entering this
    /// actor.
    ///
    /// The stop path used to be actor-isolated, which made it useless in the
    /// exact situation it exists for: `Task { await stop… }` has to queue on
    /// the coordinator, and when a guest process is wedged holding iSH's
    /// global `pids_lock` the coordinator is precisely what is blocked. The
    /// user pressed Stop and nothing happened — the field crash on
    /// 2026-08-23 20:11 has no `Coordinator stopping command` line anywhere,
    /// because the kill never got a turn to run.
    ///
    /// Killing is a plain `ISHShellExecutor` call that needs no actor state
    /// beyond the pid, so it reads from here instead. Same rationale as
    /// `mountedSidStorage` directly above.
    private static let inflightPidLock = NSLock()
    private struct OwnedPid { let pid: Int32; let ownerId: String? }
    nonisolated(unsafe) private static var inflightPidStorage: [String: [OwnedPid]] = [:]

    /// Mirror the actor's in-flight table into the lock-protected snapshot.
    /// Called from every site that mutates `perSessionInflight`.
    private func syncInflightPidSnapshot() {
        var snap: [String: [OwnedPid]] = [:]
        for (sid, queue) in perSessionInflight {
            let pids = queue.filter { $0.pid > 0 }.map { OwnedPid(pid: $0.pid, ownerId: $0.ownerId) }
            if !pids.isEmpty { snap[sid] = pids }
        }
        Self.inflightPidLock.lock()
        Self.inflightPidStorage = snap
        Self.inflightPidLock.unlock()
    }

    // MARK: - [T-shell-stop-abandon] Abandon handles

    /// How long Stop waits for a killed command to exit before it gives the
    /// tool its result anyway.
    static let stopAbandonGrace: TimeInterval = 3

    private struct AbandonEntry {
        let sessionId: String
        let ownerId: String?
        let abandon: () -> Void
    }
    private static let abandonLock = NSLock()
    nonisolated(unsafe) private static var abandonHandlers: [UUID: AbandonEntry] = [:]

    nonisolated private static func registerAbandon(_ id: UUID, sessionId: String, ownerId: String?,
                                                    _ abandon: @escaping () -> Void) {
        abandonLock.lock()
        abandonHandlers[id] = AbandonEntry(sessionId: sessionId, ownerId: ownerId, abandon: abandon)
        abandonLock.unlock()
    }

    nonisolated private static func unregisterAbandon(_ id: UUID) {
        abandonLock.lock()
        abandonHandlers.removeValue(forKey: id)
        abandonLock.unlock()
    }

    /// The running commands Stop may target: `sessionId` is the workspace key
    /// commands are filed under, `ownerId` the session that issued them
    /// (same rule as the kill: an entry without an owner belongs to the key).
    nonisolated private static func abandonEntries(sessionId: String?, ownerId: String?) -> [AbandonEntry] {
        abandonLock.lock()
        defer { abandonLock.unlock() }
        return abandonHandlers.values.filter { e in
            (sessionId == nil || e.sessionId == sessionId)
                && (ownerId == nil || (e.ownerId ?? e.sessionId) == ownerId)
        }
    }

    /// Whether Stop has anything to stop for this session, independent of the
    /// view model's single pid slot (which concurrent tools overwrite and the
    /// first Stop clears, leaving a second tap with nothing to act on).
    nonisolated static func hasStoppableCommand(sessionId: String, ownerId: String?) -> Bool {
        !abandonEntries(sessionId: sessionId, ownerId: ownerId).isEmpty
    }

    /// Kill every in-flight command, or just one session's, WITHOUT entering
    /// the actor. Safe to call from any thread; returns how many pids it
    /// signalled so the caller can log a real outcome.
    @discardableResult
    nonisolated static func stopAllNonisolated(sessionId: String? = nil, ownerId: String? = nil) -> Int {
        inflightPidLock.lock()
        let snapshot = inflightPidStorage
        inflightPidLock.unlock()

        // [T-shell-stop-owner] With an owner, only the commands that session
        // issued. A command filed without one (MCP, on-demand bash) belongs to
        // the workspace key itself, which is what it was killed as before.
        var targets: [(sid: String, pid: Int32)] = []
        for (sid, entries) in snapshot where sessionId == nil || sid == sessionId {
            for entry in entries where entry.pid > 0 {
                if let ownerId, (entry.ownerId ?? sid) != ownerId { continue }
                targets.append((sid, entry.pid))
            }
        }

        // [T-ish-killpg-main-thread-watchdog] The sweep itself is handed to
        // killQueue instead of running on the caller.
        //
        // [T-shell-stop-blocked-by-actor] is still honoured: the point of that
        // note is that the kill must not queue behind the COORDINATOR ACTOR,
        // because the actor is exactly what a wedged guest process blocks. It
        // does not require the main thread. The pids are already snapshotted
        // above under their own lock, so everything the sweep needs is in hand
        // and no actor is involved either way.
        //
        // Stop stays responsive for the opposite reason to before: killing can
        // block on the kernel's pids_lock, and this caller is @MainActor
        // (AIChatViewModel.stopCurrentCommand), so running it inline froze the
        // UI for as long as the lock was held — up to a 10s watchdog kill.
        // Async here means the tap returns immediately and the signals still go
        // out in order on a serial queue.
        for (sid, pid) in targets {
            Self.killQueue.async {
                logger.info("Coordinator stopping command pid=\(pid) sid=\(sid) (nonisolated)")
                ISHShellExecutor.killProcessGroup(pid)
            }
        }
        // [T-shell-stop-abandon] Whatever has not exited by the grace period
        // gets its result anyway (a no-op for a command that did exit: its
        // completion already claimed the resume). Off killQueue, so a kill
        // blocked there cannot hold this back.
        let pending = abandonEntries(sessionId: sessionId, ownerId: ownerId)
        if !pending.isEmpty {
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + stopAbandonGrace) {
                for entry in pending { entry.abandon() }
            }
        }
        // Count of commands SIGNALLED (dispatched) or armed to be abandoned,
        // which is what every caller logs.
        return max(targets.count, pending.count)
    }

    /// Read the current mount owner without an actor hop. Safe to call from
    /// any thread. Returns nil when no session is mounted (kernel not booted
    /// or session just terminated).
    nonisolated static var mountedSessionIdSnapshot: String? {
        mountedSidLock.lock()
        defer { mountedSidLock.unlock() }
        return mountedSidStorage
    }

    /// [T-browser-pool-caller-session] The chat that issued an offloaded CLI
    /// command, from the fs_context its task group was stamped with
    /// (`noff_current_fs_context()` on the handler's guest thread).
    ///
    /// `mountedSessionIdSnapshot` is only the most recently mounted session:
    /// shells from different chats run concurrently (see `execute`), so it
    /// names whichever chat started a command last, not the caller. Falls back
    /// to it only when the command carries no fs_context (interactive terminal).
    nonisolated static func callerSessionId(fsContext: UInt64) -> (sid: String?, source: String) {
        if let sid = MinisFsRouter.shared.sid(for: fsContext) { return (sid, "fs_context") }
        return (mountedSessionIdSnapshot, fsContext == 0 ? "mounted (no fs_context)" : "mounted (unknown fs_context)")
    }

    static func setExternalMountSnapshot(_ snapshot: [ExternalMountSpec]) {
        externalMountLock.lock()
        externalMountSnapshotStorage = snapshot
        externalMountLock.unlock()
    }

    private static func getExternalMountSnapshot() -> [ExternalMountSpec] {
        externalMountLock.lock()
        defer { externalMountLock.unlock() }
        return externalMountSnapshotStorage
    }

    /// Tracks the set of external-folder linux paths currently bind-mounted so
    /// we can unbind stale ones when the user renames or removes a mount.
    private var externalMountLinuxPaths: Set<String> = []

    /// Apply the current shared snapshot to the kernel bind-mount table.
    /// Called by MountedFoldersManager after it updates the shared snapshot.
    /// No-op if kernel not booted (the snapshot will be applied on the next
    /// performMount when shell execution begins).
    func applyExternalMountSnapshot() {
        // [MOUNT-DIAG] Caller-side dump so we can see exactly what state the
        // coordinator was in when MountedFoldersManager pushed a snapshot —
        // particularly whether the kernel had booted by the time we got
        // here (vs the push falling on deaf ears at cold start).
        let snapshot = Self.getExternalMountSnapshot()
        let booted = ISHKernel.shared.isBooted
        logger.info("MOUNT-DIAG apply-entry snapshotCount=\(snapshot.count) booted=\(booted) staticInit=\(self.staticMountsInitialized.count) currentLinuxPaths=\(self.externalMountLinuxPaths.sorted())")
        for (i, e) in snapshot.enumerated() {
            logger.info("MOUNT-DIAG apply-entry [\(i)] \(e.linuxDir) -> \(e.hostPath) (ro=\(e.readOnly))")
        }
        guard booted else {
            logger.info("MOUNT external: kernel not booted, will apply snapshot on next performMount")
            return
        }
        mountExternalFoldersLocked()
    }

    /// Internal: actually perform the external-folder bind mounts.
    /// Reconciles the bind-mount table against the shared snapshot —
    /// unbinds stale ones, binds new ones, updates changed host paths.
    /// Caller guarantees kernel is booted.
    private func mountExternalFoldersLocked() {
        let snapshot = Self.getExternalMountSnapshot()
        logger.info("MOUNT external: applying snapshot with \(snapshot.count) entries")
        let desiredPaths = Set(snapshot.map(\.linuxDir))

        // Unbind any stale external mounts (renamed or removed entries).
        for stale in externalMountLinuxPaths.subtracting(desiredPaths) {
            let err = ISHKernel.shared.bindUnmountPath(stale)
            if err < 0 {
                logger.warning("MOUNT external: bindUnmountPath(\(stale)) err=\(err)")
            } else {
                logger.info("MOUNT external: unbound stale \(stale)")
            }
            mountedPaths.removeValue(forKey: stale)
        }
        externalMountLinuxPaths = desiredPaths

        guard !snapshot.isEmpty else { return }

        // Ensure the parent /var/minis/mounts dir exists in meta.db so fakefs
        // can list it.
        ensureParentDirsInMetaDB(for: "\(AIChatViewModel.minisMountsLinuxDir)/placeholder")
        ensureFakefsMetadata(for: AIChatViewModel.minisMountsLinuxDir, isDirectory: true)

        for (idx, entry) in snapshot.enumerated() {
            logger.info("MOUNT external [\(idx)] \(entry.linuxDir) -> \(entry.hostPath) (ro=\(entry.readOnly))")

            // [MOUNT-DIAG] Verify the host path is reachable from this process
            // BEFORE asking the kernel to bind it. Reports stat result + iCloud
            // FileProvider container state — common failure shapes:
            //   - ENOENT: bookmark resolved to a path that no longer exists
            //   - EPERM: security scope wasn't acquired (or expired)
            //   - EACCES: scope acquired but parent dir not readable yet (XPC
            //             still warming up after cold start)
            var hostStat = stat()
            let statRC = stat(entry.hostPath, &hostStat)
            if statRC == 0 {
                let isDir = (hostStat.st_mode & S_IFMT) == S_IFDIR
                logger.info("MOUNT-DIAG host-pre-check [\(idx)] OK isDir=\(isDir) mode=0o\(String(hostStat.st_mode & 0o777, radix: 8)) size=\(hostStat.st_size)")
            } else {
                let errStr = String(cString: strerror(errno))
                logger.error("MOUNT-DIAG host-pre-check [\(idx)] stat() FAILED errno=\(errno) (\(errStr)) — host path unreachable from app sandbox; bind will likely still 'succeed' but reads will fail")
            }

            let bindStart = CFAbsoluteTimeGetCurrent()
            let err = ISHKernel.shared.bindMountPath(
                entry.linuxDir,
                toHostPath: entry.hostPath,
                readOnly: entry.readOnly
            )
            let bindMs = (CFAbsoluteTimeGetCurrent() - bindStart) * 1000
            if err < 0 {
                logger.error("MOUNT external [\(idx)] bind mount FAILED err=\(err) bindMs=\(String(format: "%.1f", bindMs))")
                continue
            }
            logger.info("MOUNT-DIAG bind [\(idx)] OK err=\(err) bindMs=\(String(format: "%.1f", bindMs))")
            mountedPaths[entry.linuxDir] = URL(fileURLWithPath: entry.hostPath)

            // Register the top-level mount dir in meta.db. We deliberately do
            // NOT enumerate + register every file recursively: external vaults
            // can be huge, and fakefs auto-creates inodes on demand via
            // bind_mount_ensure_inode() when the shell actually touches a path.
            ensureFakefsMetadata(for: entry.linuxDir, isDirectory: true)

            // [MOUNT-DIAG] Post-bind verification: try to list one host-path
            // entry. If this comes back empty/fails after a successful stat
            // above, the security scope likely lapsed between resolve and bind.
            if let urls = try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: entry.hostPath), includingPropertiesForKeys: nil) {
                let names = urls.prefix(3).map { $0.lastPathComponent }
                logger.info("MOUNT-DIAG host-post-check [\(idx)] readable, \(urls.count) entries — sample: \(names)")
            } else {
                logger.error("MOUNT-DIAG host-post-check [\(idx)] contentsOfDirectory FAILED — host scope likely not held; iSH `ls` will return empty")
            }
        }

        logger.info("MOUNT external: bind-mounted \(snapshot.count) external folder(s)")
    }

    // MARK: - Fakefs Metadata (inline copies for coordinator use)

    private func resolveHostPath(_ linuxPath: String) -> URL? {
        guard linuxPath.hasPrefix("/"), !linuxPath.contains("..") else { return nil }
        let relative = String(linuxPath.dropFirst())
        if relative.isEmpty {
            return RootfsManager.shared.dataPath
        }
        return RootfsManager.shared.dataPath.appendingPathComponent(relative)
    }

    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bindPathBlob(_ stmt: OpaquePointer, index: Int32, path: String) {
        let utf8 = Array(path.utf8)
        sqlite3_bind_blob(stmt, index, utf8, Int32(utf8.count), Self.SQLITE_TRANSIENT)
    }

    private func ensureFakefsMetadata(for linuxPath: String, isDirectory: Bool) {
        let metaDBPath = RootfsManager.shared.rootfsPath.appendingPathComponent("meta.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        var checkStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT inode FROM paths WHERE path = ?", -1, &checkStmt, nil) == SQLITE_OK,
              let checkStmt else { return }
        defer { sqlite3_finalize(checkStmt) }

        bindPathBlob(checkStmt, index: 1, path: linuxPath)

        if sqlite3_step(checkStmt) == SQLITE_ROW {
            return
        }

        let mode: UInt32 = isDirectory ? 0o040755 : 0o100644
        var statBytes: [UInt8] = Array(repeating: 0, count: 16)
        let leMode = mode.littleEndian
        withUnsafeBytes(of: leMode) { src in
            for i in 0..<4 { statBytes[i] = src[i] }
        }

        var insertStatStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &insertStatStmt, nil) == SQLITE_OK,
              let insertStatStmt else { return }
        defer { sqlite3_finalize(insertStatStmt) }

        sqlite3_bind_blob(insertStatStmt, 1, statBytes, Int32(statBytes.count), Self.SQLITE_TRANSIENT)
        guard sqlite3_step(insertStatStmt) == SQLITE_DONE else { return }

        var insertPathStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, last_insert_rowid())", -1, &insertPathStmt, nil) == SQLITE_OK,
              let insertPathStmt else { return }
        defer { sqlite3_finalize(insertPathStmt) }

        bindPathBlob(insertPathStmt, index: 1, path: linuxPath)
        sqlite3_step(insertPathStmt)
    }

    private func ensureParentDirsInMetaDB(for linuxPath: String) {
        var current = (linuxPath as NSString).deletingLastPathComponent
        var dirs: [String] = []
        while current != "/" && !current.isEmpty {
            dirs.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        for dir in dirs.reversed() {
            ensureFakefsMetadata(for: dir, isDirectory: true)
        }
    }

    // MARK: - Batch Fakefs Metadata

    /// [T-ios-skill-backup-fakefs] Register `hostDir` itself and everything
    /// under it (recursively, hidden files skipped) in meta.db as
    /// `linuxPrefix[/relative]`, in one batched transaction. Returns the
    /// number of entries handed to the batch (existing rows are skipped
    /// inside it, so calling this twice is harmless).
    ///
    /// Extracted from performMount so that paths which write files into a
    /// bind-mounted host directory OUTSIDE the mount pass — backup restore of
    /// a skill's bundled scripts, for instance — can make them visible to the
    /// guest immediately instead of after the next cold start's mount walk.
    @discardableResult
    func registerFakefsMetadataRecursively(for hostDir: URL, linuxPrefix: String) -> Int {
        let fm = FileManager.default
        var metaEntries: [(path: String, isDirectory: Bool)] = [(linuxPrefix, true)]
        if let enumerator = fm.enumerator(at: hostDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
            while let itemURL = enumerator.nextObject() as? URL {
                let relativePath = itemURL.path.dropFirst(hostDir.path.count + 1) // strip prefix + "/"
                let linuxFilePath = "\(linuxPrefix)/\(relativePath)"
                let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                metaEntries.append((linuxFilePath, isDir))
            }
        }
        batchEnsureFakefsMetadata(metaEntries)
        return metaEntries.count
    }

    /// Register multiple paths in meta.db within a single SQLite connection and transaction.
    /// Much faster than calling `ensureFakefsMetadata` per-file for large directories.
    private func batchEnsureFakefsMetadata(_ entries: [(path: String, isDirectory: Bool)]) {
        guard !entries.isEmpty else { return }

        let metaDBPath = RootfsManager.shared.rootfsPath.appendingPathComponent("meta.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        // Prepare reusable statements
        var checkStmt: OpaquePointer?
        var insertStatStmt: OpaquePointer?
        var insertPathStmt: OpaquePointer?

        guard sqlite3_prepare_v2(db, "SELECT inode FROM paths WHERE path = ?", -1, &checkStmt, nil) == SQLITE_OK,
              let checkStmt else { return }
        defer { sqlite3_finalize(checkStmt) }

        guard sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &insertStatStmt, nil) == SQLITE_OK,
              let insertStatStmt else { return }
        defer { sqlite3_finalize(insertStatStmt) }

        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, last_insert_rowid())", -1, &insertPathStmt, nil) == SQLITE_OK,
              let insertPathStmt else { return }
        defer { sqlite3_finalize(insertPathStmt) }

        // Pre-compute stat blobs for file and directory
        func makeStatBlob(mode: UInt32) -> [UInt8] {
            var bytes: [UInt8] = Array(repeating: 0, count: 16)
            let le = mode.littleEndian
            withUnsafeBytes(of: le) { src in
                for i in 0..<4 { bytes[i] = src[i] }
            }
            return bytes
        }
        let dirStatBlob = makeStatBlob(mode: 0o040755)
        let fileStatBlob = makeStatBlob(mode: 0o100644)

        // Begin transaction
        sqlite3_exec(db, "BEGIN TRANSACTION", nil, nil, nil)

        var inserted = 0
        for (path, isDir) in entries {
            // Check if already exists
            sqlite3_reset(checkStmt)
            sqlite3_clear_bindings(checkStmt)
            bindPathBlob(checkStmt, index: 1, path: path)
            if sqlite3_step(checkStmt) == SQLITE_ROW { continue }

            // Insert stat
            let statBlob = isDir ? dirStatBlob : fileStatBlob
            sqlite3_reset(insertStatStmt)
            sqlite3_clear_bindings(insertStatStmt)
            sqlite3_bind_blob(insertStatStmt, 1, statBlob, Int32(statBlob.count), Self.SQLITE_TRANSIENT)
            guard sqlite3_step(insertStatStmt) == SQLITE_DONE else { continue }

            // Insert path
            sqlite3_reset(insertPathStmt)
            sqlite3_clear_bindings(insertPathStmt)
            bindPathBlob(insertPathStmt, index: 1, path: path)
            if sqlite3_step(insertPathStmt) == SQLITE_DONE {
                inserted += 1
            }
        }

        sqlite3_exec(db, "COMMIT", nil, nil, nil)
        logger.info("MOUNT batchEnsureFakefsMetadata: \(entries.count) checked, \(inserted) inserted")
    }
}

// BEGIN SpawnHandoff
/// [T-shell-spawn-stall-stop] Hands a command's pid from its spawn (on
/// `ISHExecutionCoordinator.spawnQueue`) to its Stop / timeout paths, which
/// are armed before the spawn and may fire while it has not returned.
///
/// Both sides take the same lock, so exactly one of these happens:
///   - the spawn returns first: Stop / timeout see its pid and act on it as
///     they always have;
///   - Stop / timeout come first: the call ends as "did not start", and the
///     pid the spawn returns afterwards is handed back to be reaped.
/// The caller still decides who answers the tool through its own
/// `claimResume()`; this only decides what a pid means.
final class SpawnHandoff: @unchecked Sendable {
    enum Arrival: Equatable {
        /// Normal path: the command is running under this pid.
        case running(Int32)
        /// The call already ended; kill and finalize this pid.
        case reapLate(Int32)
        /// The spawn failed (negative executor code) - the call should end with it.
        case failed(Int32)
        /// The spawn failed after the call had already ended: nothing to do.
        case lateFailure
    }

    enum NotStartedReason: Equatable {
        case stopped
        case timedOut(seconds: Int)
    }

    private let lock = NSLock()
    private var pid: Int32 = 0
    private var ended = false

    /// The pid if the spawn has returned one, else 0.
    var currentPid: Int32 {
        lock.lock(); defer { lock.unlock() }
        return pid
    }

    /// For Stop / the timeout, after they won the resume. Returns the running
    /// pid to act on, or nil when the spawn has not returned - the call is
    /// then marked ended, and a pid that arrives later is reaped.
    func endUnlessSpawned() -> Int32? {
        lock.lock(); defer { lock.unlock() }
        if pid > 0 { return pid }
        ended = true
        return nil
    }

    /// For the spawn, with what `executeExecutable` returned.
    func spawnReturned(_ result: Int32) -> Arrival {
        lock.lock(); defer { lock.unlock() }
        if ended { return result > 0 ? .reapLate(result) : .lateFailure }
        if result > 0 {
            pid = result
            return .running(result)
        }
        return .failed(result)
    }

    /// What the model reads when its command never got a process.
    static func notStartedMessage(_ reason: NotStartedReason) -> String {
        let why: String
        switch reason {
        case .stopped: why = "stopped by the user"
        case .timedOut(let s): why = "timed out after \(s)s"
        }
        return "Command did not start: the terminal did not respond to the spawn request (\(why)). "
            + "Nothing ran. Other shell commands may hang the same way until the app is restarted."
    }
}
// END SpawnHandoff
