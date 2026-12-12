import Foundation

// [FEAT-261107-08] Combination B of INV-261107-06: Anthropic requests share
// their inner URLSession instead of building one per request and tearing it
// down at every end.
//
// Why: the recurring BoringSSL abort (~SSL_HANDSHAKE -> free "pointer being
// freed was not allocated", INV-261107-05) fires while a connection is torn
// down on a flapping network. 11-07 14:18: 444 inner-session invalidations in
// 5 h 37 m (one every ~45 s), the last one 5 ms before the abort - every one
// of them the normal end of a request (`waited=0ms`, the handshake hold could
// not apply). Sharing the session removes that kind of teardown; the ones
// left (idle, too old, broken, network change) still go through
// LLMCancelGate, i.e. wait for a quiet network path (FEAT-261107-06).
//
// History this must not repeat (INV-261107-06 section 4):
// - e42a32d37: a process-wide session's HTTP/2 connection wedged at a relay
//   and the next request hung -> sessions live at most 300 s, idle ones go
//   after 60 s, any failure / cancel / interface change marks them dirty.
// - f9bffcf80 / cb2ae70f1: a relay's idle HTTP/1.1 connection was reused
//   after the relay had dropped it -> only a session whose last request was
//   negotiated as HTTP/2 is reused; unknown or HTTP/1.1 is torn down after use.
// - d15d43083: a cancel moved to another thread raced the reader -> nothing
//   here defers cancelling a running task beyond what stopLoading did before
//   (the same LLMCancelGate handshake hold); only a session with NO running
//   task is retired.
// Hidden switch: defaults key / launch argument `diagAnthropicSessionReuseDisabled`
// (YES = one session per request, exactly the old behaviour).

// BEGIN AnthPoolCore (AnthropicSessionPoolTests compiles this block)

/// Which Anthropic URLProtocol a session belongs to.
enum AnthPoolKind: String {
    case oauth, apikey, dualauth
}

/// One pooled route: auth kind, network tag, host, Settings > Network generation.
struct AnthPoolKey: Hashable, CustomStringConvertible {
    let kind: AnthPoolKind
    let tag: String
    let host: String
    let generation: Int
    var description: String { "\(kind.rawValue)/\(host)/\(tag)/g\(generation)" }
}

/// How one request on a session ended.
enum AnthPoolEnd: Equatable {
    case finished
    case failed(domain: String, code: Int)
    case cancelled
}

struct AnthPoolLimits {
    var idle: TimeInterval = 60        // an unused session goes after this
    var maxAge: TimeInterval = 300     // no session (so no connection) lives longer
    var maxPerRoute = 1
    var maxTotal = 16
    var retryWindow: TimeInterval = 15 // a dead reused connection is retried this soon after the start
}

enum AnthPoolPolicy {
    /// Network errors that mean "this connection is dead" (lost, reset, timed out, TLS, can't connect).
    static let staleCodes: Set<Int> = [-1005, -1004, -1001, -1200, -1003, -1017, -1009]

    /// Whether `proto` (URLSessionTaskTransactionMetrics.networkProtocolName)
    /// may be reused: HTTP/2 only. HTTP/1.1 and unknown never are.
    static func reusableProtocol(_ proto: String?) -> Bool {
        proto?.lowercased() == "h2"
    }

    /// Why a session must not be reused after this end, or nil.
    static func dirtyReason(end: AnthPoolEnd, proto: String?) -> String? {
        switch end {
        case .cancelled: return "cancelled"
        case .failed(let domain, let code): return "err_\(domain == NSURLErrorDomain ? "url" : "other")\(code)"
        case .finished:
            if reusableProtocol(proto) { return nil }
            return "proto_\(proto ?? "unknown")"
        }
    }

    /// Whether a fresh session should send the request again: it ran on a
    /// REUSED session, failed like a dead connection, before any response
    /// arrived, and soon after it started (nothing was received, so nothing
    /// is generated twice; a late failure might already be billed).
    static func shouldRetry(reused: Bool, gotResponse: Bool, elapsed: TimeInterval,
                            domain: String, code: Int, window: TimeInterval) -> Bool {
        reused && !gotResponse && elapsed <= window && domain == NSURLErrorDomain && staleCodes.contains(code)
    }

    /// Whether an entry can take one more request now.
    static func isReusable(dirty: String?, proto: String?, createdAt: TimeInterval, lastUsed: TimeInterval,
                           inUse: Int, now: TimeInterval, limits: AnthPoolLimits) -> Bool {
        guard dirty == nil, reusableProtocol(proto), now - createdAt < limits.maxAge else { return false }
        return inUse > 0 || now - lastUsed <= limits.idle
    }
}

/// Routes a shared session's delegate calls to the request that owns each
/// task. A task with no registered owner (stopped, retried away) has its
/// calls dropped - the same as the URLProtocols' own `stoppedNow` guard.
final class AnthTaskRouter: NSObject, URLSessionDataDelegate {
    private let lock = NSLock()
    private var owners: [Int: AnthInnerTransport] = [:]

    func register(_ task: URLSessionTask, _ owner: AnthInnerTransport) {
        lock.lock(); owners[task.taskIdentifier] = owner; lock.unlock()
    }

    func unregister(_ task: URLSessionTask) {
        lock.lock(); owners[task.taskIdentifier] = nil; lock.unlock()
    }

    var registeredCount: Int { lock.lock(); defer { lock.unlock() }; return owners.count }

    private func owner(_ task: URLSessionTask) -> AnthInnerTransport? {
        lock.lock(); defer { lock.unlock() }
        return owners[task.taskIdentifier]
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let o = owner(dataTask) else { completionHandler(.allow); return }
        o.noteResponse()
        o.handler?.urlSession?(session, dataTask: dataTask, didReceive: response, completionHandler: completionHandler)
            ?? completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        owner(dataTask)?.handler?.urlSession?(session, dataTask: dataTask, didReceive: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        owner(task)?.handler?.urlSession?(session, task: task, didSendBodyData: bytesSent,
                                          totalBytesSent: totalBytesSent, totalBytesExpectedToSend: totalBytesExpectedToSend)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        owner(task)?.noteProtocol(metrics.transactionMetrics.last?.networkProtocolName, task: task)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let o = owner(task) else { return }
        o.taskCompleted(task, error: error, session: session)
    }
}

/// One session the pool handed out.
final class AnthPoolEntry {
    let id: Int
    let key: AnthPoolKey
    let session: URLSession
    let router: AnthTaskRouter
    let pooled: Bool           // false: a one-off session, torn down after its one request
    let createdAt: TimeInterval
    var lastUsed: TimeInterval
    var inUse = 0
    var uses = 0
    var proto: String?
    var dirty: String?
    var retiring = false

    init(id: Int, key: AnthPoolKey, session: URLSession, router: AnthTaskRouter, pooled: Bool, now: TimeInterval) {
        self.id = id; self.key = key; self.session = session; self.router = router
        self.pooled = pooled; self.createdAt = now; self.lastUsed = now
    }
}

/// What a request holds while it runs on a session.
struct AnthLease {
    let entry: AnthPoolEntry
    let reused: Bool
    let acquiredAt: TimeInterval
    var session: URLSession { entry.session }
}

final class AnthropicSessionPool {
    struct Env {
        var makeSession: (_ key: AnthPoolKey, _ delegate: URLSessionDelegate) -> URLSession
        /// Tear a session down. Pooled ones: no task runs on it any more.
        /// `oneOffTask`: the request's task for a one-off session (old behaviour: cancel + invalidate).
        var retire: (_ session: URLSession, _ reason: String, _ pooled: Bool, _ oneOffTask: URLSessionTask?, _ source: String) -> Void
        var log: (String) -> Void
        var now: () -> TimeInterval
        var generation: () -> Int
        var reuseEnabled: () -> Bool
        var gauges: (_ pooledSessions: Int) -> Void = { _ in }
    }

    private let env: Env
    let limits: AnthPoolLimits
    private let lock = NSLock()
    private var active: [AnthPoolKey: AnthPoolEntry] = [:]
    private var retiring: [Int: AnthPoolEntry] = [:]
    private var nextId = 1
    private var sweepScheduled = false
    private let sweepQueue = DispatchQueue(label: "minis.anth-session-pool", qos: .utility)

    // Counters for the hourly summary (since the last one).
    private var hourStart: TimeInterval
    private var cCreated = 0, cOneOff = 0, cReused = 0, cLeases = 0, cRetries = 0
    private var cRetired: [String: Int] = [:]

    init(env: Env, limits: AnthPoolLimits = AnthPoolLimits()) {
        self.env = env
        self.limits = limits
        self.hourStart = env.now()
    }

    /// Pooled sessions (in use or idle) plus those waiting to retire.
    var sessionCount: Int { lock.lock(); defer { lock.unlock() }; return active.count + retiring.count }

    /// A session for one request on `key`'s route.
    func acquire(kind: AnthPoolKind, tag: String, host: String) -> AnthLease {
        let now = env.now()
        let key = AnthPoolKey(kind: kind, tag: tag, host: host, generation: env.generation())
        var lines: [String] = []
        var toRetire: [(AnthPoolEntry, String)] = []
        lock.lock()
        cLeases += 1
        if env.reuseEnabled(), let e = active[key] {
            if AnthPoolPolicy.isReusable(dirty: e.dirty, proto: e.proto, createdAt: e.createdAt, lastUsed: e.lastUsed,
                                         inUse: e.inUse, now: now, limits: limits) {
                e.inUse += 1
                e.uses += 1
                e.lastUsed = now
                cReused += 1
                lock.unlock()
                env.log("[AnthPool] lease s\(e.id) reused=1 uses=\(e.uses) age=\(Int(now - e.createdAt))s inuse=\(e.inUse) route=\(key)")
                return AnthLease(entry: e, reused: true, acquiredAt: now)
            }
            // In use with the protocol not known yet: leave it, this request gets a one-off.
            if !(e.proto == nil && e.dirty == nil && e.inUse > 0 && now - e.createdAt < limits.maxAge) {
                let why = e.dirty ?? (now - e.createdAt >= limits.maxAge ? "age" : (e.proto == nil || !AnthPoolPolicy.reusableProtocol(e.proto) ? "proto_\(e.proto ?? "unknown")" : "idle"))
                active[key] = nil
                if e.inUse == 0 { toRetire.append((e, why)) } else { e.retiring = true; e.dirty = e.dirty ?? why; retiring[e.id] = e }
            }
        }
        let pooled = env.reuseEnabled() && active[key] == nil && active.count + retiring.count < limits.maxTotal
        let router = AnthTaskRouter()
        let id = nextId; nextId += 1
        let session = env.makeSession(key, router)
        let e = AnthPoolEntry(id: id, key: key, session: session, router: router, pooled: pooled, now: now)
        e.inUse = 1
        e.uses = 1
        if pooled { active[key] = e; cCreated += 1 } else { cOneOff += 1 }
        let count = active.count + retiring.count
        lock.unlock()
        for (old, why) in toRetire { retire(old, reason: why) }
        lines.append("[AnthPool] lease s\(id) reused=0 pooled=\(pooled ? 1 : 0) route=\(key)\(env.reuseEnabled() ? "" : " reuse=off")")
        lines.forEach(env.log)
        env.gauges(count)
        return AnthLease(entry: e, reused: false, acquiredAt: now)
    }

    /// The request is done with its session.
    func end(_ lease: AnthLease, _ end: AnthPoolEnd, task: URLSessionTask?, source: String) {
        let e = lease.entry
        let now = env.now()
        guard e.pooled else {
            lock.lock(); bumpRetired("oneoff"); lock.unlock()
            env.log("[AnthPool] end s\(e.id) pooled=0 end=\(Self.describe(end)) proto=\(e.proto ?? "-") -> torn down (one-off)")
            env.retire(e.session, "oneoff", false, task, source)
            summaryIfDue(now)
            return
        }
        var retireNow: String?
        lock.lock()
        e.inUse = max(0, e.inUse - 1)
        e.lastUsed = now
        if e.dirty == nil, let why = AnthPoolPolicy.dirtyReason(end: end, proto: e.proto) {
            e.dirty = why
        }
        if e.dirty != nil, active[e.key] === e {
            active[e.key] = nil
            e.retiring = true
            retiring[e.id] = e
        }
        if e.retiring, e.inUse == 0 {
            retiring[e.id] = nil
            retireNow = e.dirty ?? "retire"
        }
        let inUse = e.inUse
        lock.unlock()
        env.log("[AnthPool] end s\(e.id) end=\(Self.describe(end)) proto=\(e.proto ?? "-") uses=\(e.uses) inuse=\(inUse) dirty=\(e.dirty ?? "-")")
        if let why = retireNow { retire(e, reason: why) }
        scheduleSweep()
        summaryIfDue(now)
    }

    /// The protocol a task on `e` negotiated (from its metrics).
    func noteProtocol(_ proto: String?, entry e: AnthPoolEntry) {
        guard let proto else { return }
        lock.lock()
        if e.proto == nil || !AnthPoolPolicy.reusableProtocol(proto) { e.proto = proto }
        lock.unlock()
    }

    /// A retry: the request is sent once more on a fresh session.
    func noteRetry() { lock.lock(); cRetries += 1; lock.unlock() }

    /// Interface set changed, VPN on/off, etc.: nothing in the pool is reused
    /// any more; idle sessions retire now, busy ones when their requests end.
    func markAllDirty(reason: String) {
        lock.lock()
        let all = Array(active.values)
        active.removeAll()
        var now: [AnthPoolEntry] = []
        for e in all {
            e.dirty = e.dirty ?? reason
            e.retiring = true
            if e.inUse == 0 { now.append(e) } else { retiring[e.id] = e }
        }
        lock.unlock()
        if !all.isEmpty { env.log("[AnthPool] dirty all reason=\(reason) sessions=\(all.count) idle_now=\(now.count)") }
        now.forEach { retire($0, reason: reason) }
    }

    /// Memory warning: idle sessions go now; busy ones stay until their end.
    func evictIdle(reason: String) {
        lock.lock()
        let idle = active.filter { $0.value.inUse == 0 }
        for (k, _) in idle { active[k] = nil }
        lock.unlock()
        idle.values.forEach { retire($0, reason: reason) }
    }

    /// Retire idle-too-long and too-old sessions nobody uses.
    func sweep() {
        let now = env.now()
        lock.lock()
        sweepScheduled = false
        var out: [(AnthPoolEntry, String)] = []
        for (k, e) in active where e.inUse == 0 {
            if now - e.createdAt >= limits.maxAge { out.append((e, "age")); active[k] = nil }
            else if now - e.lastUsed > limits.idle { out.append((e, "idle")); active[k] = nil }
        }
        let more = !active.isEmpty
        lock.unlock()
        out.forEach { retire($0.0, reason: $0.1) }
        if more { scheduleSweep() }
        summaryIfDue(now)
    }

    private func scheduleSweep() {
        lock.lock()
        guard !sweepScheduled, !active.isEmpty else { lock.unlock(); return }
        sweepScheduled = true
        lock.unlock()
        sweepQueue.asyncAfter(deadline: .now() + limits.idle + 1) { [weak self] in self?.sweep() }
    }

    private func retire(_ e: AnthPoolEntry, reason: String) {
        let now = env.now()
        lock.lock(); bumpRetired(reason); let count = active.count + retiring.count; lock.unlock()
        env.log("[AnthPool] retire s\(e.id) reason=\(reason) age=\(Int(now - e.createdAt))s uses=\(e.uses) proto=\(e.proto ?? "-") route=\(e.key)")
        env.retire(e.session, reason, true, nil, "anthropic.pool.retire.\(reason)")
        env.gauges(count)
    }

    private func bumpRetired(_ reason: String) {
        let k = reason.hasPrefix("err_") ? "error" : reason
        cRetired[k, default: 0] += 1
    }

    private func summaryIfDue(_ now: TimeInterval) {
        lock.lock()
        guard now - hourStart >= 3600 else { lock.unlock(); return }
        let span = now - hourStart
        let retired = cRetired.values.reduce(0, +)
        let rate = cLeases > 0 ? Int((Double(cReused) / Double(cLeases) * 100).rounded()) : 0
        let reasons = cRetired.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",")
        let line = "[AnthPool] summary span=\(Int(span))s leases=\(cLeases) reused=\(cReused) reuse_rate=\(rate)% created=\(cCreated) oneoff=\(cOneOff) retired=\(retired) per_hour=\(Int(Double(retired) * 3600 / max(span, 1))) retries=\(cRetries) reasons=\(reasons.isEmpty ? "-" : reasons)"
        hourStart = now
        cCreated = 0; cOneOff = 0; cReused = 0; cLeases = 0; cRetries = 0; cRetired = [:]
        lock.unlock()
        env.log(line)
    }

    static func describe(_ end: AnthPoolEnd) -> String {
        switch end {
        case .finished: return "finished"
        case .cancelled: return "cancelled"
        case .failed(let d, let c): return "failed(\(d == NSURLErrorDomain ? "url" : d)\(c))"
        }
    }
}

/// One Anthropic request's network side: the task on a pooled (or one-off)
/// session, the retry on a dead reused connection, and the end. The
/// URLProtocol keeps its own client calls, `stoppedNow` and refusal sniffing.
final class AnthInnerTransport {
    private let pool: AnthropicSessionPool
    private let kind: AnthPoolKind
    private let tag: String
    private let host: String
    private let source: String
    /// Receives the session's data delegate calls for this request's task.
    weak var handler: URLSessionDataDelegate?
    /// Cancels a still-running task when the request stops (the URLProtocol's
    /// LLMCancelGate hold); never a session teardown.
    private let cancelRunning: (URLSessionTask, String) -> Void

    private let lock = NSLock()
    private var lease: AnthLease?
    private var task: URLSessionTask?
    private var request: URLRequest?
    private var body = Data()
    private var gotResponse = false
    private var ended = false
    private var stopped = false
    private var startedAt: TimeInterval = 0

    init(pool: AnthropicSessionPool, kind: AnthPoolKind, tag: String, host: String, source: String,
         cancelRunning: @escaping (URLSessionTask, String) -> Void) {
        self.pool = pool; self.kind = kind; self.tag = tag; self.host = host; self.source = source
        self.cancelRunning = cancelRunning
    }

    /// Starts the upload task (nil when the request was already stopped).
    @discardableResult
    func start(_ request: URLRequest, body: Data, handler: URLSessionDataDelegate) -> URLSessionTask? {
        self.handler = handler
        lock.lock()
        guard !stopped else { lock.unlock(); return nil }
        self.request = request
        self.body = body
        let lease = pool.acquire(kind: kind, tag: tag, host: host)
        let t = lease.session.uploadTask(with: request, from: body)
        lease.entry.router.register(t, self)
        self.lease = lease
        self.task = t
        startedAt = Date().timeIntervalSince1970
        lock.unlock()
        t.resume()
        return t
    }

    func noteResponse() { lock.lock(); gotResponse = true; lock.unlock() }

    func noteProtocol(_ proto: String?, task t: URLSessionTask) {
        lock.lock(); let l = lease; let current = t === task; lock.unlock()
        if current, let l { pool.noteProtocol(proto, entry: l.entry) }
    }

    /// From the router. A dead reused connection before any response is sent
    /// again on a fresh session (the handler never hears of the first try);
    /// otherwise the handler gets the completion, then the lease ends.
    func taskCompleted(_ t: URLSessionTask, error: Error?, session: URLSession) {
        lock.lock()
        guard t === task, !ended else { lock.unlock(); return }
        let l = lease!
        let ns = error as NSError?
        let elapsed = Date().timeIntervalSince1970 - startedAt
        if let ns, !stopped, AnthPoolPolicy.shouldRetry(reused: l.reused, gotResponse: gotResponse, elapsed: elapsed,
                                                         domain: ns.domain, code: ns.code, window: pool.limits.retryWindow),
           let request {
            l.entry.router.unregister(t)
            let fresh = pool.acquire(kind: kind, tag: tag, host: host)
            let t2 = fresh.session.uploadTask(with: request, from: body)
            fresh.entry.router.register(t2, self)
            lease = fresh
            task = t2
            startedAt = Date().timeIntervalSince1970
            lock.unlock()
            pool.noteRetry()
            pool.end(l, .failed(domain: ns.domain, code: ns.code), task: nil, source: source)
            t2.resume()
            return
        }
        ended = true
        lock.unlock()
        handler?.urlSession?(session, task: t, didCompleteWithError: error)
        l.entry.router.unregister(t)
        let end: AnthPoolEnd = ns.map { .failed(domain: $0.domain, code: $0.code) } ?? .finished
        // A one-off session is torn down by stop() (the old place), not here.
        if l.entry.pooled { pool.end(l, end, task: t, source: source) }
    }

    /// From stopLoading (every request gets one, after its completion or instead of it).
    func stop() {
        lock.lock()
        stopped = true
        let l = lease
        let t = task
        let wasEnded = ended
        ended = true
        lock.unlock()
        guard let l else { return }
        if let t { l.entry.router.unregister(t) }
        if !l.entry.pooled {
            // Exactly the old teardown: cancel the task and invalidate the session.
            pool.end(l, wasEnded ? .finished : .cancelled, task: t, source: source)
            return
        }
        guard !wasEnded else { return }   // completed: the lease already ended
        // Stopped mid-way: cancel the task the way stopLoading always did, the
        // session is not reused (pool.end marks it dirty, retires it once idle).
        if let t, t.state == .running || t.state == .suspended { cancelRunning(t, source) }
        pool.end(l, .cancelled, task: t, source: source)
    }
}
// END AnthPoolCore

// MARK: - App wiring

extension AnthropicSessionPool {
    /// The hidden switch: YES = one session per request (the behaviour before FEAT-261107-08).
    static let reuseDisabledKey = "diagAnthropicSessionReuseDisabled"
    static let reuseDisabled: Bool = UserDefaults.standard.bool(forKey: reuseDisabledKey)

    static let shared: AnthropicSessionPool = {
        let logger = AppLogger(category: "AnthPool")
        let env = Env(
            makeSession: { key, delegate in makeInnerProtocolSession(delegate: delegate, tag: key.tag) },
            retire: { session, reason, pooled, task, source in
                if pooled {
                    // No task runs on it: a graceful invalidate, through the gate
                    // (one at a time, after a quiet network path, FEAT-261107-06).
                    let at = Date()
                    LLMCancelGate.shared.enqueue(source) {
                        let waited = Int(Date().timeIntervalSince(at) * 1000)
                        if waited >= 1 { ISHDiagLog.shared.note("[AnthPool] retired reason=\(reason) waited=\(waited)ms") }
                        session.finishTasksAndInvalidate()
                    }
                } else {
                    // The one-off session: exactly the old stopLoading teardown.
                    LLMCancelGate.shared.enqueue(source, afterHandshakeOf: task) {
                        task?.cancel()
                        session.invalidateAndCancel()
                    }
                }
            },
            log: { line in
                logger.info(line)
                if !line.hasPrefix("[AnthPool] lease") && !line.hasPrefix("[AnthPool] end") {
                    ISHDiagLog.shared.note(line)   // retire / dirty / summary lines only
                }
            },
            now: { ProcessInfo.processInfo.systemUptime },
            generation: { NetworkRuntime.shared.snapshot.generation },
            reuseEnabled: { !AnthropicSessionPool.reuseDisabled },
            gauges: { minis_diag_gauge_set(.anthPoolSessions, Int64($0)) }
        )
        let pool = AnthropicSessionPool(env: env)
        minis_diag_gauge_set(.anthReuseOff, reuseDisabled ? 1 : 0)
        if reuseDisabled { logger.info("[AnthPool] session reuse is OFF (\(reuseDisabledKey)): one session per request") }
        memoryObserver = NotificationCenter.default.addObserver(forName: AppLifecycle.didReceiveMemoryWarning, object: nil,
                                                                queue: nil) { _ in pool.evictIdle(reason: "memory") }
        return pool
    }()

    nonisolated(unsafe) private static var memoryObserver: NSObjectProtocol?

    /// A transport for one request of `request`'s route (tag header, host).
    static func transport(kind: AnthPoolKind, request: URLRequest, source: String) -> AnthInnerTransport {
        let tag = request.value(forHTTPHeaderField: NetworkSessionFactory.tagHeader) ?? "default"
        return AnthInnerTransport(pool: shared, kind: kind, tag: tag, host: request.url?.host ?? "-", source: source,
                                  cancelRunning: { task, source in
                                      // The same handshake hold stopLoading used (FIX-261106-02); the task only.
                                      LLMCancelGate.shared.enqueue(source, afterHandshakeOf: task) { task.cancel() }
                                  })
    }
}

/// [FEAT-261107-08] The API-key and dual-auth outer sessions only route requests
/// to their URLProtocol (no socket, no delegate): one per (protocol, network
/// tag, User-Agent) instead of a new one for every provider build.
enum AnthOuterSessions {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cache: [String: URLSession] = [:]

    static func session(protocolClass: AnyClass, tag: String, userAgent: String?) -> URLSession {
        let key = "\(NSStringFromClass(protocolClass))|\(tag)|\(userAgent ?? "")"
        lock.lock(); defer { lock.unlock() }
        if let s = cache[key] { return s }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = anthropicRequestIdleTimeout
        config.protocolClasses = [protocolClass]
        var headers: [AnyHashable: Any] = [NetworkSessionFactory.tagHeader: tag]
        if let userAgent { headers["User-Agent"] = userAgent }
        config.httpAdditionalHeaders = headers
        let s = URLSession(configuration: config)
        cache[key] = s
        return s
    }

    static var count: Int { lock.lock(); defer { lock.unlock() }; return cache.count }
}
