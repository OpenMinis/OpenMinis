import Foundation

private let logger = AppLogger(category: "LLMPool")

// [FIX-261031-03] The OpenAI-compatible SSE streams use one new URLSession per
// stream again, invalidated on every exit (OpenAIProvider.makeStreamingSession
// / openStream) - the shape since e42a32d37 and before the short-lease
// session pool (b038b7bf2, 10-27). The pool and its patches (6aff5bfad,
// cbb184edb, f9bffcf80) are removed: it reused a just-finished HTTP/1.1
// connection for the next agent step, and one user's device hung ~300 s on
// such a dead connection 20 times in two days. It was meant to cut TLS
// handshakes against the BoringSSL teardown crash, which first appeared 20
// days before it; there is no evidence it changed that crash either way.
//
// What stays here: the request line's format (LLMPoolLogFormat, also used by
// StreamTrace and the Anthropic wire trace) and the per-request trace
// (LLMRequestTrace: metrics, one info line, the crash handler's ring, the
// stream trace's feed). The file keeps its name (renaming a file in an Xcode
// synchronized folder rewrites the project file).

// BEGIN LLMPoolLogFormat
/// [FEAT-261027-20] The request line's fields, pure: key=value, numbers and enum-like
/// names only. Hosts appear as NetTrail's label (passed in), never a URL,
/// path, query, header or body.
enum LLMPoolLogFormat {
    /// "url-1005" style: the error's domain shortened, and its code.
    static func errorCode(_ error: Error?) -> String {
        guard let error else { return "none" }
        let ns = error as NSError
        let domain: String
        switch ns.domain {
        case NSURLErrorDomain: domain = "url"
        case NSPOSIXErrorDomain: domain = "posix"
        case "kCFErrorDomainCFNetwork": domain = "cf"
        case NSOSStatusErrorDomain: domain = "os"
        default: domain = "other"
        }
        return "\(domain)\(ns.code)"
    }

    static func secs(_ t: TimeInterval?) -> String {
        guard let t, t.isFinite, t >= 0 else { return "-" }
        return String(format: "%.2f", t)
    }

    /// What URLSessionTaskMetrics says about the connection (last transaction).
    struct Metrics: Equatable {
        var dns: TimeInterval?
        var connect: TimeInterval?
        var tls: TimeInterval?
        var reusedConnection: Bool?
        var proto: String?
        var proxy: Bool?
        var cellular: Bool?
        var expensive: Bool?
        var constrained: Bool?
    }

    static func metricsFields(_ m: Metrics?) -> String {
        guard let m else { return "metrics=none" }
        func flag(_ b: Bool?) -> String { b.map { $0 ? "1" : "0" } ?? "-" }
        let proto = (m.proto ?? "-").replacingOccurrences(of: " ", with: "_")
        return "dns=\(secs(m.dns)) conn=\(secs(m.connect)) tls=\(secs(m.tls)) conn_reused=\(flag(m.reusedConnection))"
            + " proto=\(proto) proxy=\(flag(m.proxy)) cell=\(flag(m.cellular)) exp=\(flag(m.expensive)) lowdata=\(flag(m.constrained))"
    }

    enum Outcome: String { case ok, fail, cancel }

    static func outcome(error: Error?) -> Outcome {
        guard let error else { return .ok }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled ? .cancel : .fail
    }

    /// The request's one line at its end. [FIX-261031-03] Every stream has
    /// its own new session (sess=new); the pool's fields are gone. The
    /// "[LLMPool]" prefix stays so existing log searches keep working.
    static func requestLine(id: String, attempt: Int, tag: String, host: String, outcome: Outcome,
                            error: Error?, status: Int?, head: TimeInterval?, first: TimeInterval?, total: TimeInterval,
                            metrics: Metrics?) -> String {
        var line = "[LLMPool] req=\(id) end=\(outcome.rawValue) try=\(attempt) tag=\(tag) host=\(host) sess=new"
            + " status=\(status.map(String.init) ?? "-") head=\(secs(head)) first=\(secs(first)) total=\(secs(total))"
        if outcome != .ok {
            line += " err=\(errorCode(error))"
        }
        return line + " " + metricsFields(metrics)
    }
}
// END LLMPoolLogFormat

/// [FEAT-261027-20] One stream request's trace: when the response head and the
/// first line came, and - from URLSession, as the task's own delegate - the
/// connection's metrics and the task's end. Writes one info line when the task
/// ends; failures also go to the always-on diagnostic log and the crash
/// handler's ring. [FIX-261031-03] No pool lease any more: each stream has its
/// own new session.
///
/// As a task delegate it takes didFinishCollecting / didCompleteWithError
/// from the session's delegate (NetTrail), so it hands both on to it.
final class LLMRequestTrace: NSObject, URLSessionTaskDelegate, NetTrailTagged, @unchecked Sendable {
    private static let nextId = NSLock()
    nonisolated(unsafe) private static var counter = UInt16.random(in: 0 ... .max)

    /// 4 hex digits, shared by both attempts of a request.
    static func newId() -> String {
        nextId.lock()
        counter &+= 1
        let n = counter
        nextId.unlock()
        return String(format: "%04x", n)
    }

    let id: String
    let attempt: Int
    /// The stream's own session (for NetTrail's tag and the crash ring).
    private let session: URLSession
    private let tag: String
    private let hostLabel: String
    private let start = Date()
    private let lock = NSLock()
    private var status: Int?
    private var headAt: Date?
    private var firstAt: Date?
    private var metrics: LLMPoolLogFormat.Metrics?
    private var finished = false
    /// A failure URLSession reported before the head was marked, waiting for
    /// the caller (see urlSession(_:task:didCompleteWithError:)).
    private var parkedEnd: (error: Error?, set: Bool) = (nil, false)
    /// [FEAT-261031-01] The stream's trace, when it runs inside one. Record only.
    let streamTrace = StreamTraceRecorder.current
    init(id: String, attempt: Int, tag: String, host: String, session: URLSession) {
        self.id = id
        self.attempt = attempt
        self.tag = tag
        self.hostLabel = NetTrail.hostLabel(host)
        self.session = session
    }

    var elapsed: TimeInterval { Date().timeIntervalSince(start) }

    /// [FEAT-261030-03] For NetTrail's task lines.
    var trailTag: String {
        NetTrail.requestTag(id: id, attempt: attempt, reused: false, uses: 1, age: 0,
                            session: NetTrail.sessionTag(session))
    }

    func markHead(status: Int) {
        streamTrace?.head(status: status)
        lock.lock()
        self.status = status
        headAt = Date()
        let parked = parkedEnd
        lock.unlock()
        // The task ended between bytes(for:) returning and this call.
        if parked.set { finish(error: parked.error) }
    }

    /// From the stream pump; cheap after the first call.
    func markFirstLine() {
        lock.lock()
        if firstAt == nil { firstAt = Date() }
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        let t = metrics.transactionMetrics.last
        var m = LLMPoolLogFormat.Metrics()
        if let t {
            m.dns = Self.span(t.domainLookupStartDate, t.domainLookupEndDate)
            m.connect = Self.span(t.connectStartDate, t.connectEndDate)
            m.tls = Self.span(t.secureConnectionStartDate, t.secureConnectionEndDate)
            m.reusedConnection = t.isReusedConnection
            m.proto = t.networkProtocolName
            m.proxy = t.isProxyConnection
            m.cellular = t.isCellular
            m.expensive = t.isExpensive
            m.constrained = t.isConstrained
        }
        lock.lock()
        self.metrics = m
        lock.unlock()
        streamTrace?.metrics(m)
        streamTrace?.note("req_bytes", String(t?.countOfRequestBodyBytesSent ?? -1))
        streamTrace?.note("resp_bytes", String(t?.countOfResponseBodyBytesReceived ?? -1))
        (session.delegate as? URLSessionTaskDelegate)?.urlSession?(session, task: task, didFinishCollecting: metrics)
    }

    /// [FEAT-261031-01] Record only: when the request body was all written.
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesExpectedToSend > 0, totalBytesSent >= totalBytesExpectedToSend { streamTrace?.bodySent() }
        (session.delegate as? URLSessionTaskDelegate)?.urlSession?(session, task: task, didSendBodyData: bytesSent,
                                                                   totalBytesSent: totalBytesSent,
                                                                   totalBytesExpectedToSend: totalBytesExpectedToSend)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        // [FIX-261030-01] Before the head, bytes(for:) throws this same error
        // and the caller's catch tears the session down and then calls
        // finish; the line is written once, from there.
        lock.lock()
        let beforeHead = headAt == nil && !finished
        if beforeHead { parkedEnd = (error, true) }
        lock.unlock()
        if !beforeHead { finish(error: error) }
        (session.delegate as? URLSessionTaskDelegate)?.urlSession?(session, task: task, didCompleteWithError: error)
    }

    /// The task's end (once). Also called when bytes(for:) throws before the
    /// delegate heard of an end.
    func finish(error: Error?) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let streamTrace = self.streamTrace
        let status = self.status, head = headAt.map { $0.timeIntervalSince(start) }
        let first = firstAt.map { $0.timeIntervalSince(start) }, metrics = self.metrics
        lock.unlock()
        let outcome = LLMPoolLogFormat.outcome(error: error)
        switch outcome {
        case .ok: minis_netpool_add(.requestsOK, 1)
        case .fail: minis_netpool_add(.requestsFailed, 1)
        case .cancel: minis_netpool_add(.requestsCancelled, 1)
        }
        let line = LLMPoolLogFormat.requestLine(
            id: id, attempt: attempt, tag: tag, host: hostLabel, outcome: outcome, error: error,
            status: status, head: head, first: first, total: elapsed, metrics: metrics)
        if outcome == .fail {
            logger.info(line)
            ISHDiagLog.shared.note(line)
            // [FEAT-261030-03] Into the crash handler's ring of recent failures.
            LLMPoolLogFormat.errorCode(error).withCString { err in
                // The ring's pool fields are fixed: a new session, used once,
                // never pooled.
                minis_netpool_note_fail(UInt32(id, radix: 16) ?? 0, Int32(attempt), err, false, 1,
                                        0, Self.millis(elapsed), false, NetTrail.sessionTag(session))
            }
        } else {
            // Successes and cancels at info too (one line per stream).
            logger.info(line)
        }
        streamTrace?.transportEnded(error: error)
    }

    private static func millis(_ t: TimeInterval) -> Int32 {
        guard t.isFinite, t >= 0 else { return -1 }
        return Int32(clamping: Int64(t * 1000))
    }

    private static func span(_ a: Date?, _ b: Date?) -> TimeInterval? {
        guard let a, let b else { return nil }
        return b.timeIntervalSince(a)
    }
}
