import Foundation

// BEGIN LLMCancelGate (LLMCancelGateTests compiles this block)
/// [FIX-261103-11] One serial queue for tearing down LLM requests.
///
/// Field crash 2026-11-03 17:32 (foreground, SIGABRT): every frame on
/// com.apple.network.connections, nw_endpoint_flow_failed_with_error ->
/// SSL_free -> the SSL_HANDSHAKE destructor -> malloc
/// POINTER_BEING_FREED_WAS_NOT_ALLOCATED (a double free). About a second
/// before, the same chat's cache keep-alive warm-up had just ended while the
/// main request was connecting to the same host, and a net.task line with
/// err=-999 (cancelled) came before that; the same device had an SSL-shaped
/// crash on 10-30 14:36. The suspicion: several requests cancelled or torn
/// down at the same moment race inside CFNetwork / BoringSSL. Not proven.
///
/// So every teardown of an LLM request - URLSessionTask.cancel(), a
/// session's invalidateAndCancel / finishTasksAndInvalidate, cancelling the
/// Swift Task whose cancellation cancels the URLSession task - is handed
/// here instead of run in place. Operations run one at a time, in order, at
/// least `spacing` (500 ms) apart, on the gate's own queue. `enqueue` only
/// appends: it never blocks or waits, so the caller (the main thread
/// included) carries on at once. What the user sees - a Stop, the stream's
/// text - is stopped by the caller before it enqueues; only the network
/// teardown is late.
///
/// Every enqueue and every run leaves a breadcrumb (source, queue depth,
/// milliseconds waited) in the app log and the always-on diagnostic log,
/// to set against the next crash's time.
///
/// [FIX-261106-02] (INV-261106-01) An operation can also be held until a
/// condition is true, at most `maxHold` (3 s). This is used to keep a TLS
/// connection from being cancelled while it is still in its handshake: the
/// double free above is always in `~SSL_HANDSHAKE`, and that object only
/// still exists while the handshake has not finished. A held operation does
/// not block the queue: others behind it run in the meantime, still
/// `spacing` apart, so it may run after operations enqueued later than it.
///
/// [FEAT-261107-06] (INV-261107-05) An operation is also deferred while the
/// network path changed in the last `pathQuiet` (1.5 s), at most `pathDeferCap`
/// (5 s) after it was enqueued, so it always runs. The 11-07 14:18 abort came
/// 5 ms after an `invalidateAndCancel` from this queue, on a cellular + VPN
/// path that changed 18-27 times a minute; two earlier path flips killed
/// Anthropic flows mid-handshake within 11 ms. Tearing a session down while
/// Network.framework is re-racing its flows for a new path is the suspected
/// trigger; waiting for the path to settle costs nothing visible (the caller
/// already stopped what the user sees). Always on: the cap bounds the cost.
final class LLMCancelGate: @unchecked Sendable {
    /// Minimum time between two operations.
    let spacing: TimeInterval
    /// Longest an operation is held by its condition before it runs anyway.
    let maxHold: TimeInterval
    /// How often a held operation's condition is checked again.
    let pollInterval: TimeInterval
    /// [FEAT-261107-06] An operation waits until the path has not changed for this long...
    let pathQuiet: TimeInterval
    /// ...but at most this long after it was enqueued.
    let pathDeferCap: TimeInterval

    private let queue: DispatchQueue
    private let now: () -> TimeInterval
    private let breadcrumb: (String) -> Void
    /// [FEAT-261107-06] The `now()` time of the last network path update, or nil.
    private let lastPathChange: () -> TimeInterval?

    // Touched on `queue` only.
    private struct Item {
        let source: String
        let at: TimeInterval
        let ready: (() -> Bool)?
        let op: () -> Void
        var holdNoted = false
        var deferNoted = false
        var deferAt: TimeInterval = 0
    }
    private var pending: [Item] = []
    private var scheduled = false
    private var lastRun: TimeInterval?
    private var runs = 0
    /// [FEAT-261107-06] Operations deferred for the path, and how many of them ran at the cap.
    private var pathDefers = 0
    private var pathDeferCaps = 0

    init(spacing: TimeInterval = 0.5,
         maxHold: TimeInterval = 3.0,
         pollInterval: TimeInterval = 0.1,
         pathQuiet: TimeInterval = 1.5,
         pathDeferCap: TimeInterval = 5.0,
         label: String = "minis.llm-cancel-gate",
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         lastPathChange: @escaping () -> TimeInterval? = { nil },
         breadcrumb: @escaping (String) -> Void = LLMCancelGate.defaultBreadcrumb) {
        self.spacing = spacing
        self.maxHold = maxHold
        self.pollInterval = pollInterval
        self.pathQuiet = pathQuiet
        self.pathDeferCap = pathDeferCap
        self.queue = DispatchQueue(label: label, qos: .utility)
        self.now = now
        self.lastPathChange = lastPathChange
        self.breadcrumb = breadcrumb
    }

    /// [FEAT-261107-06] What the path-quiet rule says about one operation.
    enum PathDefer: Equatable {
        /// Run: no recent path change.
        case go
        /// Keep waiting: the path changed less than `quiet` ago.
        case wait
        /// Run: it has waited `cap` since it was enqueued.
        case cap
    }

    /// [FEAT-261107-06] Pure, so the cap can be tested without a clock.
    static func pathDeferDecision(now: TimeInterval, enqueuedAt: TimeInterval, lastPathChange: TimeInterval?,
                                  quiet: TimeInterval, cap: TimeInterval) -> PathDefer {
        guard let last = lastPathChange, now - last < quiet else { return .go }
        return now - enqueuedAt >= cap ? .cap : .wait
    }

    /// [FEAT-261107-06] (deferred, ran at the cap) since the gate was made (tests, diagnostics).
    var pathDeferStats: (defers: Int, caps: Int) { queue.sync { (pathDefers, pathDeferCaps) } }

    /// Queue one teardown. `source` names who asked ("openai.stream.end",
    /// "stop-button", ...): it goes into the breadcrumb. Returns at once.
    func enqueue(_ source: String, _ op: @escaping () -> Void) {
        append(source, ready: nil, op)
    }

    /// [FIX-261106-02] Queue one teardown that also waits until `ready()` is
    /// true (checked on the gate's queue every `pollInterval`), or until
    /// `maxHold` has passed since it was enqueued. Returns at once.
    func enqueue(_ source: String, holdingUntil ready: @escaping () -> Bool, _ op: @escaping () -> Void) {
        append(source, ready: ready, op)
    }

    private func append(_ source: String, ready: (() -> Bool)?, _ op: @escaping () -> Void) {
        let at = now()
        queue.async {
            self.pending.append(Item(source: source, at: at, ready: ready, op: op))
            self.breadcrumb("[CancelGate] enqueue src=\(source) depth=\(self.pending.count)")
            self.scheduleNext()
        }
    }

    /// Breadcrumb only, nothing queued: an upper-level cancel (Stop, a
    /// model switch) whose network teardown will come through here, with the
    /// queue's depth at that moment.
    func trigger(_ source: String) {
        queue.async {
            self.breadcrumb("[CancelGate] trigger src=\(source) depth=\(self.pending.count)")
        }
    }

    /// Operations queued and not yet run (for tests and diagnostics).
    var depth: Int { queue.sync { pending.count } }

    /// Runs `body` on the gate's queue after everything queued before it has
    /// run (tests).
    func afterQueued(_ body: @escaping () -> Void) {
        enqueue("barrier", body)
    }

    private func scheduleNext() {
        guard !scheduled, !pending.isEmpty else { return }
        scheduled = true
        let t = now()
        let wait = lastRun.map { max(0, $0 + spacing - t) } ?? 0
        if wait <= 0 {
            queue.async { self.runNext() }
        } else {
            queue.asyncAfter(deadline: .now() + wait) { self.runNext() }
        }
    }

    private func runNext() {
        scheduled = false
        guard !pending.isEmpty else { return }
        // Timers can fire a hair early; never run closer than `spacing`.
        let t = now()
        if let last = lastRun, t < last + spacing {
            scheduled = true
            queue.asyncAfter(deadline: .now() + (last + spacing - t)) { self.runNext() }
            return
        }
        // The first operation that is not held: no condition, its condition
        // is true, or it has been held for `maxHold`; and not deferred for
        // the path [FEAT-261107-06].
        var pick: (index: Int, held: String)?
        let lastPath = lastPathChange()
        for i in pending.indices {
            let item = pending[i]
            let heldMs = Int(((t - item.at) * 1000).rounded())
            let deferMs = item.deferNoted ? Int(((t - item.deferAt) * 1000).rounded()) : 0
            var held = ""
            if let ready = item.ready {
                if ready() {
                    held = item.holdNoted ? " held=\(heldMs)ms" : ""
                } else if t - item.at >= maxHold {
                    held = " held=timeout"
                } else {
                    if !item.holdNoted {
                        pending[i].holdNoted = true
                        breadcrumb("[CancelGate] hold src=\(item.source) depth=\(pending.count)")
                    }
                    continue
                }
            }
            switch Self.pathDeferDecision(now: t, enqueuedAt: item.at, lastPathChange: lastPath,
                                          quiet: pathQuiet, cap: pathDeferCap) {
            case .wait:
                if !item.deferNoted {
                    pending[i].deferNoted = true
                    pending[i].deferAt = t
                    pathDefers += 1
                    let age = lastPath.map { Int(((t - $0) * 1000).rounded()) } ?? -1
                    breadcrumb("[CancelGate] defer src=\(item.source) depth=\(pending.count) path_age=\(age)ms defers=\(pathDefers)")
                }
                continue
            case .cap:
                // Enqueued `cap` ago (queued behind others) and never deferred: just run.
                if item.deferNoted {
                    pathDeferCaps += 1
                    held += " deferred=\(deferMs)ms why=cap defers=\(pathDefers) caps=\(pathDeferCaps)"
                }
            case .go:
                if item.deferNoted {
                    held += " deferred=\(deferMs)ms why=quiet defers=\(pathDefers) caps=\(pathDeferCaps)"
                }
            }
            pick = (i, held)
            break
        }
        guard let pick else {
            // Everything left is held: look again shortly.
            scheduled = true
            queue.asyncAfter(deadline: .now() + pollInterval) { self.runNext() }
            return
        }
        let item = pending.remove(at: pick.index)
        lastRun = t
        runs += 1
        let waited = Int(((t - item.at) * 1000).rounded())
        breadcrumb("[CancelGate] run #\(runs) src=\(item.source) waited=\(waited)ms depth=\(pending.count)\(pick.held)")
        item.op()
        scheduleNext()
    }
}
// END LLMCancelGate

extension LLMCancelGate {
    /// [FEAT-261107-06] Wired to NetTrail's path monitor.
    static let shared = LLMCancelGate(lastPathChange: { NetPathActivity.lastChangeUptime })

    private static let logger = AppLogger(category: "LLMPool")

    /// The app log and the always-on diagnostic log (kept for crash reports).
    static func defaultBreadcrumb(_ line: String) {
        logger.info(line)
        ISHDiagLog.shared.note(line)
        // [FEAT-261107-06] What the gate did (run / hold / defer / trigger, not every
        // enqueue) into the crash breadcrumbs, and when it last ran, for the
        // crash context.
        if let kind = CrashDiagState.gateBreadcrumbKind(line) {
            CrashBreadcrumbs.record("net.gate", detail: String(line.dropFirst("[CancelGate] ".count)))
            if kind == "run" { CrashDiagState.noteGateRun() }
        }
        // [FEAT-261107-03] Every line carries the queue's depth: the crash
        // context's gate_depth gauge.
        if let depth = CrashDiagState.gateDepth(fromBreadcrumb: line) {
            minis_diag_gauge_set(.cancelGateDepth, depth)
        }
    }

    // BEGIN pastHandshake (LLMCancelGateHoldTests compiles this)
    /// [FIX-261106-02] True once `task` is past its TLS handshake, or never
    /// started one: it is not running (not resumed yet, cancelling or done),
    /// or it has sent or received bytes, or its response head arrived. Body
    /// bytes and a response can only move once the handshake is done.
    static func pastHandshake(_ task: URLSessionTask?) -> Bool {
        guard let task else { return true }
        if task.state != .running { return true }
        return task.response != nil || task.countOfBytesSent > 0 || task.countOfBytesReceived > 0
    }
    // END pastHandshake

    /// [FIX-261106-02] Queue a teardown of `task`'s request that waits until
    /// the task is past its TLS handshake (at most `maxHold`).
    func enqueue(_ source: String, afterHandshakeOf task: URLSessionTask?, _ op: @escaping () -> Void) {
        Self.noteTaskTeardown(task, source: source)
        enqueue(source, holdingUntil: { LLMCancelGate.pastHandshake(task) }, op)
    }

    /// Cancel an LLM request's URLSession task through the gate, once it is
    /// past its TLS handshake (at most `maxHold`).
    func cancel(_ task: URLSessionTask?, source: String) {
        guard let task else { return }
        enqueue(source, afterHandshakeOf: task) { task.cancel() }
    }

    /// Cancel a Swift Task that drives an LLM request (its cancellation
    /// cancels the URLSession task underneath) through the gate.
    func cancel<S, F>(_ task: Task<S, F>?, source: String) {
        guard let task else { return }
        if NetCancelLogFormat.gateShouldLog(source: source, taskRunning: nil) {
            NetCancelLog.note(NetCancelReason.from(source: source), site: "LLMCancelGate.cancel(Task)",
                              detail: "src=\(source)")
        }
        enqueue(source) { task.cancel() }
    }

    /// `finishTasksAndInvalidate` through the gate.
    func finishAndInvalidate(_ session: URLSession, source: String) {
        Self.noteSessionTeardown(session, source: source, how: "finishTasksAndInvalidate")
        enqueue(source) { session.finishTasksAndInvalidate() }
    }

    /// `invalidateAndCancel` through the gate.
    func invalidateAndCancel(_ session: URLSession, source: String) {
        Self.noteSessionTeardown(session, source: source, how: "invalidateAndCancel")
        enqueue(source) { session.invalidateAndCancel() }
    }

    // MARK: - [FIX-261107-01] Cancel-path diagnostics (no behaviour change)

    /// At the caller, before the teardown is queued: a live task being cancelled.
    /// [FEAT-261107-06] A task that already completed (the normal end of a
    /// stream) gets a line too, marked normal=1: the 11-07 14:18 abort came
    /// 5 ms after such a teardown, which the last-32 ring did not hold.
    static func noteTaskTeardown(_ task: URLSessionTask?, source: String) {
        let running = task.map { $0.state == .running || $0.state == .suspended }
        guard NetCancelLogFormat.gateShouldLog(source: source, taskRunning: running ?? false) else {
            NetTrail.noteCancel(task, reason: .streamEnd, site: "LLMCancelGate", detail: "src=\(source) normal=1")
            return
        }
        NetTrail.noteCancel(task, reason: NetCancelReason.from(source: source), site: "LLMCancelGate",
                            detail: "src=\(source) hold=\(LLMCancelGate.pastHandshake(task) ? 0 : 1)")
    }

    /// At the caller: a session torn down; a normal stream end is marked normal=1 [FEAT-261107-06].
    static func noteSessionTeardown(_ session: URLSession, source: String, how: String) {
        let normal = !NetCancelLogFormat.gateShouldLog(source: source, taskRunning: nil)
        NetTrail.noteSessionCancel(session, reason: NetCancelReason.from(source: source), site: "LLMCancelGate",
                                   detail: "src=\(source) op=\(how)\(normal ? " normal=1" : "")")
    }
}
