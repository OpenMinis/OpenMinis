//
//  StreamTrace.swift
//  Minis
//
//  [FEAT-261031-01] Stream tracing for every LLM stream (OpenAI Chat /
//  Responses, official, third-party and Codex; Anthropic OAuth and API key;
//  Gemini): when the request went out, when the head, the first byte, the
//  first event, the first meta event, the first thinking / text / tool came,
//  the byte silences per phase, and how the stream ended - one
//  "[StreamTrace]" line per stream, in the log and the always-on diagnostic
//  log (ISHDiagLog), Release builds included.
//
//  RECORD ONLY. Nothing here is read by the stall watchdog, the retry, the
//  cancel or the session handling; every call takes a lock for a few
//  assignments and never throws. Privacy as LLMPoolLogFormat: numbers, enum
//  names, NetTrail host labels, status and error codes, ids cut to 8
//  characters - never a URL, path, query, header (but request-id), body or
//  model output.
//
//  The question it answers: during the silence after a meta event (OpenAI
//  Responses `response.created`, Anthropic `message_start`), which already
//  switched the watchdog from its first-answer wait to the 120 s idle limit,
//  does anything reach the device while the model thinks - and where do dead
//  connections show up. `scripts/stream_trace_stats.py` reads the lines back.
//

import Foundation

private let logger = AppLogger(category: "StreamTrace")

// BEGIN StreamTraceState
/// One stream's timeline, pure: times are milliseconds from any monotonic
/// clock, passed in.
///
/// Phases: pre-event (nothing parsed yet) -> meta-only (a meta event, no
/// content yet) -> thinking / text / tool (the latest content kind). A byte
/// gap is the time between two arrivals (the first one from the head, or from
/// the request with no head), counted against the phase it happened in. The
/// gap still open when a stream ends counts too, unless it finished (its end
/// is its last byte).
///
/// Shadow verdicts (`would60` / `would90`): would a rule "in a content phase,
/// N seconds without a byte is dead" have fired, and when. Only recorded.
struct StreamTraceState {
    enum Phase: String { case preEvent = "pre-event", metaOnly = "meta-only", thinking, text, tool }
    enum Raw: Equatable { case meta(String), think, text, toolStart, toolArg(chars: Int) }
    enum End: String { case finished, failed, stall, userstop, cancel }
    struct Context: Equatable {
        var id: String
        var prov: String
        var ep: String
        var tag: String
        var host: String
        /// The watchdog's limits in seconds: before any event / after one.
        var stallFirst: Double
        var stallIdle: Double
    }

    static let shadowLimits: [Double] = [60_000, 90_000]
    private static let phaseOrder: [Phase] = [.preEvent, .metaOnly, .thinking, .text, .tool]

    var context: Context
    let t0: Double
    private(set) var phase: Phase = .preEvent
    private(set) var bodySentAt: Double?
    private(set) var headAt: Double?
    private(set) var status: Int?
    private(set) var firstByte: Double?
    private(set) var lastByte: Double?
    private(set) var firstEvent: Double?
    private(set) var lastEvent: Double?
    private(set) var metaName: String?
    private(set) var metaAt: Double?
    private(set) var firstThink: Double?
    private(set) var firstText: Double?
    private(set) var firstToolStart: Double?
    private(set) var firstToolArg: Double?
    private(set) var bytesIn = 0
    private(set) var events = 0
    private(set) var pings = 0
    private(set) var reasoningEvents = 0
    private(set) var toolArgChars = 0
    private(set) var byteGapMax: [Phase: Double] = [:]
    private(set) var silentAfterMetaMax: Double = 0
    private(set) var eventGapMax: Double = 0
    private(set) var marks: [String: Double] = [:]
    private(set) var notes: [String: String] = [:]
    private(set) var counts: [String: Int] = [:]
    private(set) var wouldAt: [Double: Double] = [:]
    private(set) var endAt: Double?
    private(set) var endReason: End?

    init(context: Context, t0: Double) {
        self.context = context
        self.t0 = t0
    }

    /// For the STALL line: the last byte, in ms since the request.
    var lastByteMs: Double? { lastByte.map { $0 - t0 } }

    mutating func bodySent(at t: Double) { if bodySentAt == nil { bodySentAt = t } }

    mutating func head(at t: Double, status: Int) {
        if headAt == nil { headAt = t }
        self.status = status
    }

    /// Bytes reached the device (`ping`: a keepalive / comment / ping event).
    mutating func bytes(at t: Double, count: Int, ping: Bool) {
        gap(until: t)
        if firstByte == nil { firstByte = t }
        lastByte = t
        bytesIn += max(0, count)
        if ping { pings += 1 }
    }

    /// A provider event, by what it carries.
    mutating func raw(at t: Double, _ kind: Raw) {
        switch kind {
        case .meta(let name):
            if metaAt == nil { metaAt = t; metaName = name }
            if phase == .preEvent { phase = .metaOnly }
        case .think:
            if firstThink == nil { firstThink = t }
            reasoningEvents += 1
            phase = .thinking
        case .text:
            if firstText == nil { firstText = t }
            phase = .text
        case .toolStart:
            if firstToolStart == nil { firstToolStart = t }
            phase = .tool
        case .toolArg(let chars):
            if firstToolArg == nil { firstToolArg = t }
            toolArgChars += max(0, chars)
            phase = .tool
        }
    }

    /// An event reached the agent loop (the watchdog's own unit).
    mutating func consumerEvent(at t: Double) {
        if firstEvent == nil { firstEvent = t }
        eventGapMax = max(eventGapMax, t - (lastEvent ?? t0))
        lastEvent = t
        events += 1
    }

    /// The first arrival of a named event (e.g. `response.created`).
    mutating func mark(_ name: String, at t: Double) { if marks[name] == nil { marks[name] = t } }
    mutating func note(_ key: String, _ value: String) { notes[key] = value }
    mutating func count(_ key: String) { counts[key, default: 0] += 1 }

    mutating func end(at t: Double, reason: End) {
        guard endAt == nil else { return }
        if reason != .finished { gap(until: t) }
        endAt = t
        endReason = reason
    }

    private mutating func gap(until t: Double) {
        let from = lastByte ?? headAt ?? t0
        let g = max(0, t - from)
        byteGapMax[phase] = max(byteGapMax[phase] ?? 0, g)
        if phase == .metaOnly { silentAfterMetaMax = max(silentAfterMetaMax, g) }
        if phase == .thinking || phase == .text || phase == .tool {
            for limit in Self.shadowLimits where g >= limit && wouldAt[limit] == nil {
                wouldAt[limit] = from + limit - t0
            }
        }
    }

    private func ms(_ t: Double?) -> String { t.map { String(Int(($0 - t0).rounded())) } ?? "none" }
    private func span(_ a: Double?, _ b: Double?) -> String {
        guard let a, let b else { return "none" }
        return String(Int((b - a).rounded()))
    }

    /// Only plain tokens go into the line: anything else becomes "?".
    static func clean(_ s: String) -> String {
        let ok = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.:,@%{}-+/")
        guard !s.isEmpty, s.count <= 40, s.unicodeScalars.allSatisfy({ ok.contains($0) }),
              !s.contains("//"), !s.lowercased().hasPrefix("http") else { return "?" }
        return s
    }

    /// The stream's one line. `extra`: connection fields (session,
    /// metrics, wire), already plain.
    func summary(extra: [(String, String)]) -> String {
        let firstContent = [firstText, firstToolStart].compactMap { $0 }.min()
        let firstAny = [firstThink, firstText, firstToolStart].compactMap { $0 }.min()
        let gaps = Self.phaseOrder.map { String(Int((byteGapMax[$0] ?? 0).rounded())) }.joined(separator: ",")
        func would(_ limit: Double) -> (String, String) {
            wouldAt[limit].map { ("1", String(Int($0.rounded()))) } ?? ("0", "none")
        }
        let (w60, w60at) = would(60_000), (w90, w90at) = would(90_000)
        // [FEAT-261031-02] Shadow head timeouts passed by the time the head
        // came - or, with no head, by the stream's end.
        let headWait = (headAt ?? endAt).map { $0 - t0 }
        let wouldHead = headWait.map { HeadTimeoutShadow.fired(waitedMs: $0) } ?? []
        var fields: [(String, String)] = [
            ("id", context.id), ("prov", context.prov), ("ep", context.ep), ("tag", context.tag), ("host", context.host),
            ("phase_end", phase.rawValue), ("end", endReason?.rawValue ?? "open"),
            ("status", status.map(String.init) ?? "none"),
            ("ttfb", ms(firstByte)), ("head", ms(headAt)), ("body_sent", ms(bodySentAt)), ("first_event", ms(firstEvent)),
            ("meta", metaName.map { "\($0)@\(ms(metaAt))" } ?? "none"),
            ("first_think", ms(firstThink)), ("first_text", ms(firstText)),
            ("first_tool", ms(firstToolStart)), ("first_tool_arg", ms(firstToolArg)),
            ("meta_to_content", span(metaAt, firstContent)),
            ("created_to_first_output", span(marks["response.created"], firstAny)),
            ("think_gap", span(metaAt, firstThink)),
            ("silent_after_meta_max", String(Int(silentAfterMetaMax.rounded()))),
            ("byte_gap_max", gaps), ("event_gap_max", String(Int(eventGapMax.rounded()))),
            ("bytes", String(bytesIn)), ("events", String(events)), ("pings", String(pings)),
            ("reasoning_events", String(reasoningEvents)), ("tool_arg_chars", String(toolArgChars)),
            ("stall_limit", "\(Int(context.stallFirst))/\(Int(context.stallIdle))s"),
            ("would60", w60), ("would60_at", w60at), ("would90", w90), ("would90_at", w90at),
            ("would_head", wouldHead.isEmpty ? "none" : wouldHead.map(String.init).joined(separator: ",")),
            ("total", ms(endAt)),
        ]
        fields += counts.sorted { $0.key < $1.key }.map { ($0.key, String($0.value)) }
        fields += notes.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        fields += marks.sorted { $0.value < $1.value }.prefix(12).map { ("m." + $0.key, ms($0.value)) }
        fields += extra
        return "[StreamTrace] " + fields.map { "\(Self.clean($0.0))=\(Self.clean($0.1))" }.joined(separator: " ")
    }

    // MARK: [FEAT-261031-02] Waiting for the head

    /// A stream with no response head yet logs a wait line every 15 s, at
    /// most 40 of them (10 minutes); none after its head or its end.
    static let waitBeatMs: Double = 15_000
    static let waitBeatMax = 40

    /// Which wait line is due after `waitedMs` (1 at 15 s, 2 at 30 s, ...),
    /// nil before the first and after the last.
    static func waitBeatIndex(waitedMs: Double) -> Int? {
        let n = Int(waitedMs / waitBeatMs)
        return n >= 1 && n <= waitBeatMax ? n : nil
    }

    /// `body_sent`: 0, or 1@<ms after the request> once the whole body went
    /// out. `path` / `iface` / `vpn` from NetTrail's path line (netFields).
    static func waitLine(id: String, prov: String, ep: String, waitedMs: Double, bodySentMs: Double?, bytesIn: Int,
                         app: String, path: String, iface: String, vpn: String, inflight: Int) -> String {
        let fired = HeadTimeoutShadow.fired(waitedMs: waitedMs)
        let fields: [(String, String)] = [
            ("id", id), ("prov", prov), ("ep", ep), ("elapsed", "\(Int(waitedMs / 1000))s"),
            ("body_sent", bodySentMs.map { "1@\(Int($0.rounded()))" } ?? "0"), ("bytes_in", String(bytesIn)),
            ("app", app), ("if", iface), ("vpn", vpn), ("path", path), ("inflight", String(inflight)),
            ("would_head", fired.isEmpty ? "none" : fired.map(String.init).joined(separator: ",")),
        ]
        return "[StreamTrace.wait] " + fields.map { "\($0.0)=\(clean($0.1))" }.joined(separator: " ")
    }

    /// NetTrail's path line ("sat if=wifi,other vpn=1 px=...") as status, the
    /// first interface type and the VPN flag; "?" for what it does not say.
    static func netFields(_ line: String) -> (status: String, iface: String, vpn: String) {
        let parts = line.split(separator: " ").map(String.init)
        guard let status = parts.first, !status.contains("=") else { return ("?", "?", "?") }
        func value(_ key: String) -> String? {
            parts.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
        }
        let iface = value("if")?.split(separator: ",").first.map(String.init) ?? "?"
        return (status, iface, value("vpn") ?? "?")
    }
}

/// [FEAT-261031-02] SHADOW ONLY: how long a stream may wait for its response
/// head before a head timeout would end it. Nothing reads these to cancel,
/// retry or fall back; they only fill `would_head` on the wait lines and the
/// stream's summary.
///
/// Turn one into a real timeout only when all of these hold:
/// - the device data (STREAM-OPEN / head time per provider and endpoint,
///   bucketed by request size) shows no successful head that late, or the
///   few that are cost less than the waits they would cut;
/// - `body_sent` tells "never sent" from "sent, no answer", and only the
///   first is resent automatically - a sent body may already be billed and
///   running on the server (see the FIX-261031-04 report);
/// - the timeout runs in the background too (where the long waits happened)
///   without breaking background keep-alive;
/// - it ends the request the way a stall does (an LLMError the router can
///   fall back on), never the way a user Stop does.
enum HeadTimeoutShadow {
    /// Off: never enforced.
    static let enforced = false
    static let limitsSeconds: [Double] = [60, 90, 120, 180]

    /// The limits (seconds) a wait of `waitedMs` has reached.
    static func fired(waitedMs: Double) -> [Int] {
        limitsSeconds.filter { waitedMs >= $0 * 1000 }.map { Int($0) }
    }
}
// END StreamTraceState

/// Milliseconds on a monotonic clock.
enum StreamTraceClock {
    static func now() -> Double { ProcessInfo.processInfo.systemUptime * 1000 }
}

/// [FEAT-261031-01] One stream's trace at runtime: a lock around
/// StreamTraceState. Made around the provider's stream creation (Fallback),
/// visible to the provider's pumps through the task-local (their `Task {}`
/// inherits it), and claimed by the agent loop that reads the stream.
final class StreamTraceRecorder: @unchecked Sendable {
    @TaskLocal static var current: StreamTraceRecorder?

    private let lock = NSLock()
    private var state: StreamTraceState
    private var extras: [String: String] = [:]
    private var stallFired = false
    private var emitted = false
    private var finishedAt: Double?
    private var lastWaitBeat = 0
    /// The route tag as set by the provider, unprinted: StreamTraceRegistry
    /// matches an Anthropic wire to this stream by it.
    private var routeTag = "default"
    var rawTag: String { lock.withLock { routeTag } }
    let startedAt: Double

    init() {
        let id = String(format: "%08x", UInt32.random(in: 0 ... .max))
        startedAt = StreamTraceClock.now()
        state = StreamTraceState(context: .init(id: id, prov: "unknown", ep: "unknown", tag: "default", host: "none",
                                                stallFirst: 0, stallIdle: 0), t0: startedAt)
    }

    var id: String { lock.withLock { state.context.id } }

    // MARK: Ownership (Fallback -> agent loop)

    /// A new trace for a stream about to be created by `owner` (the chat's
    /// view model); the agent loop claims it with `claim(owner:)`.
    static func start(owner: ObjectIdentifier) -> StreamTraceRecorder {
        let trace = StreamTraceRecorder()
        StreamTraceRegistry.shared.park(trace, owner: owner)
        // [FEAT-261031-02] In flight from the request on: an Anthropic or
        // Gemini stream exists only after its head, and the wait before it is
        // what the wait lines show.
        StreamTraceRegistry.shared.begin(trace)
        return trace
    }

    /// [FEAT-261031-02] The provider threw before any stream existed (no
    /// head, an error status, a Stop): the trace ends here, with its line.
    func abandon(error: Error, userStopped: Bool) {
        StreamTraceRegistry.shared.unpark(self)
        note("open_err", LLMPoolLogFormat.errorCode(error))
        finish(reason: userStopped ? .userstop : .failed)
    }

    /// The trace parked for `owner`, or a new one (a stream made elsewhere).
    static func claim(owner: ObjectIdentifier, stallFirst: Double, stallIdle: Double) -> StreamTraceRecorder {
        let trace = StreamTraceRegistry.shared.takeParked(owner: owner) ?? StreamTraceRecorder()
        trace.lock.withLock {
            trace.state.context.stallFirst = stallFirst
            trace.state.context.stallIdle = stallIdle
        }
        StreamTraceRegistry.shared.begin(trace)
        return trace
    }

    // MARK: Provider side

    /// Which provider, endpoint class, route tag and host label.
    func configure(prov: String, ep: String, rawTag: String, host: String?) {
        let tag = rawTag == "default" ? "default" : "t:" + CrashBreadcrumbs.hash8(rawTag)
        lock.withLock {
            routeTag = rawTag
            state.context.prov = prov
            state.context.ep = ep
            state.context.tag = tag
            state.context.host = NetTrail.hostLabel(host)
        }
    }

    /// [FIX-261031-03] The OpenAI request: every stream has a new session of
    /// its own (no pool), so only which attempt this is.
    func request(attempt: Int) {
        lock.withLock {
            extras["sess"] = "new"
            if attempt > 1 { extras["retry"] = String(attempt - 1) }
        }
    }

    func bodySent() { let t = StreamTraceClock.now(); lock.withLock { state.bodySent(at: t) } }
    func head(status: Int) { let t = StreamTraceClock.now(); lock.withLock { state.head(at: t, status: status) } }

    /// An SSE line read off the wire; ":" lines are comments (keepalive).
    func bytes(_ line: String) {
        let t = StreamTraceClock.now()
        let n = line.utf8.count + 1
        let ping = line.hasPrefix(":")
        lock.withLock { state.bytes(at: t, count: n, ping: ping) }
    }

    /// A decoded SSE event where the bytes are not visible (Anthropic's SDK).
    func wireEvent(ping: Bool) {
        let t = StreamTraceClock.now()
        lock.withLock { state.bytes(at: t, count: 0, ping: ping) }
    }

    func raw(_ kind: StreamTraceState.Raw) { let t = StreamTraceClock.now(); lock.withLock { state.raw(at: t, kind) } }
    func mark(_ name: String) { let t = StreamTraceClock.now(); lock.withLock { state.mark(name, at: t) } }
    func note(_ key: String, _ value: String) { lock.withLock { state.note(key, value) } }
    func count(_ key: String) { lock.withLock { state.count(key) } }

    /// The connection, from URLSessionTaskMetrics.
    func metrics(_ m: LLMPoolLogFormat.Metrics, requestBytes: Int64? = nil, responseBytes: Int64? = nil) {
        lock.withLock {
            extras["h"] = (m.proto ?? "-") == "http/1.1" ? "h1" : (m.proto ?? "-")
            extras["conn_reused"] = m.reusedConnection.map { $0 ? "1" : "0" } ?? "-"
            extras["px"] = m.proxy.map { $0 ? "1" : "0" } ?? "-"
            extras["if"] = m.cellular.map { $0 ? "cell" : "wifi" } ?? "-"
            if let requestBytes { extras["req_bytes"] = String(requestBytes) }
            if let responseBytes { extras["resp_bytes"] = String(responseBytes) }
        }
    }

    /// The URLSession task ended (completed, failed or was cancelled). After
    /// the summary went out, its own line: how long after the stream's end.
    func transportEnded(error: Error?) {
        let t = StreamTraceClock.now()
        let code = LLMPoolLogFormat.errorCode(error)
        let late: (String, String)? = lock.withLock {
            extras["wire_end"] = code
            guard emitted, let end = finishedAt else { return nil }
            return (state.context.id, String(Int((t - end).rounded())))
        }
        if let (id, after) = late {
            emit("[StreamTrace.wire] id=\(id) kind=openai end=\(StreamTraceState.clean(code)) end_to_complete=\(after)")
        }
    }

    /// An Anthropic wire matched to this stream (see StreamTraceRegistry).
    func attachWire(_ fields: [String: String]) { lock.withLock { fields.forEach { extras[$0.key] = $0.value } } }

    // MARK: Agent loop side

    /// An AgentStreamEvent reached the loop.
    func consumerEvent() { let t = StreamTraceClock.now(); lock.withLock { state.consumerEvent(at: t) } }

    /// The watchdog is about to give up on this stream.
    func markStall() { lock.withLock { stallFired = true } }

    /// The fields the STALL line gains.
    func stallFields() -> String {
        lock.withLock {
            let last = state.lastByteMs.map { String(Int($0.rounded())) } ?? "none"
            return "trace=\(state.context.id) phase=\(state.phase.rawValue) last_byte=\(last) bytes_in=\(state.bytesIn)"
                + " body_sent=\(state.bodySentAt == nil ? 0 : 1) msg=\(StreamTraceState.clean(state.notes["msg"] ?? "none"))"
        }
    }

    /// The loop is done with the stream. The line goes out a second later, so
    /// the connection's metrics (they arrive when the task ends) can join it.
    func finish(reason: StreamTraceState.End) {
        let t = StreamTraceClock.now()
        let first = lock.withLock { () -> Bool in
            guard finishedAt == nil else { return false }
            finishedAt = t
            state.end(at: t, reason: stallFired ? .stall : reason)
            return true
        }
        guard first else { return }
        StreamTraceRegistry.shared.end(self)
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) { [self] in
            StreamTraceRegistry.shared.matchWire(for: self)
            let line = lock.withLock { () -> String in
                emitted = true
                return state.summary(extra: extras.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
            }
            emit(line)
        }
    }

    var phaseName: String { lock.withLock { state.phase.rawValue } }

    /// [FEAT-261031-02] The wait line due at `now`, if one is: no head yet,
    /// not finished, a new 15 s beat.
    struct Wait {
        var id, prov, ep, rawTag: String
        var waitedMs: Double
        var bodySentMs: Double?
        var bytesIn: Int
    }

    func dueWait(now: Double) -> Wait? {
        lock.withLock {
            guard state.headAt == nil, finishedAt == nil,
                  let beat = StreamTraceState.waitBeatIndex(waitedMs: now - startedAt), beat > lastWaitBeat else { return nil }
            lastWaitBeat = beat
            return Wait(id: state.context.id, prov: state.context.prov, ep: state.context.ep, rawTag: routeTag,
                        waitedMs: now - startedAt, bodySentMs: state.bodySentAt.map { $0 - startedAt },
                        bytesIn: state.bytesIn)
        }
    }

    /// [FIX-261031-04] Where the stream is: "pre-head" until the response head
    /// came, then its phase (meta-only / thinking / text / tool).
    var stage: String { lock.withLock { state.headAt == nil ? "pre-head" : state.phase.rawValue } }

    /// Milliseconds since the request went out.
    var waitedMs: Int { Int((StreamTraceClock.now() - startedAt).rounded()) }

    private func emit(_ line: String) {
        logger.info(line)
        ISHDiagLog.shared.note(line)
    }
}

/// [FEAT-261031-01] The Anthropic URLProtocols' view of one request:
/// timestamps and counts only, set from URL-loading callbacks. Matched to the
/// stream it carried by route tag and start time (StreamTraceRegistry), and
/// logged on its own when it completes - which, after a cancel, can be long
/// after the stream ended (the cancel -> complete time is the point).
final class StreamWireTrace: @unchecked Sendable {
    private let lock = NSLock()
    let kind: String
    let rawTag: String
    let startedAt = StreamTraceClock.now()
    private var status: Int?
    private var requestId: String?
    private var firstByte: Double?
    private var lastByte: Double?
    private var maxGap: Double = 0
    private var bytes = 0
    private var bodySentAt: Double?
    private var stoppedAt: Double?
    private var completed = false
    private(set) var traceId: String?

    init(kind: String, rawTag: String) {
        self.kind = kind
        self.rawTag = rawTag
        StreamTraceRegistry.shared.addWire(self)
    }

    func didReceiveResponse(_ response: URLResponse) {
        let http = response as? HTTPURLResponse
        let rid = http?.value(forHTTPHeaderField: "request-id").map { String($0.prefix(8)) }
        lock.withLock {
            status = http?.statusCode
            requestId = rid
        }
    }

    func didReceiveData(_ count: Int) {
        let t = StreamTraceClock.now()
        lock.withLock {
            maxGap = max(maxGap, t - (lastByte ?? startedAt))
            if firstByte == nil { firstByte = t }
            lastByte = t
            bytes += count
        }
    }

    func didSendBody(sent: Int64, expected: Int64) {
        guard expected > 0, sent >= expected else { return }
        let t = StreamTraceClock.now()
        lock.withLock { if bodySentAt == nil { bodySentAt = t } }
    }

    /// stopLoading: the outer request was cancelled or finished. [FEAT-261031-02]
    /// Stopped before it completed (a cancel): one line at once - whether the
    /// body went out, what came back, how long it waited - since the
    /// completion line can come much later, or not at all.
    func stopped() {
        let t = StreamTraceClock.now()
        let line = lock.withLock { () -> String? in
            guard stoppedAt == nil else { return nil }
            stoppedAt = t
            guard !completed else { return nil }
            var f = fieldsLocked()
            f["waited"] = String(Int((t - startedAt).rounded()))
            return "[StreamTrace.wire] id=\(traceId ?? "-") kind=\(kind) event=stop "
                + f.sorted { $0.key < $1.key }.map { "\($0.key)=\(StreamTraceState.clean($0.value))" }.joined(separator: " ")
        }
        guard let line else { return }
        logger.info(line)
        ISHDiagLog.shared.note(line)
    }

    /// [FEAT-261031-02] For the wait lines: when the body went out, bytes in.
    func progress() -> (bodySentAt: Double?, bytes: Int, claimed: Bool) {
        lock.withLock { (bodySentAt, bytes, traceId != nil) }
    }

    func claim(by traceId: String) -> [String: String]? {
        lock.withLock {
            guard self.traceId == nil else { return nil }
            self.traceId = traceId
            return fieldsLocked()
        }
    }

    func didComplete(error: Error?) {
        let t = StreamTraceClock.now()
        let line = lock.withLock { () -> String in
            completed = true
            var f = fieldsLocked()
            f["end"] = LLMPoolLogFormat.errorCode(error)
            f["stop_to_complete"] = stoppedAt.map { String(Int((t - $0).rounded())) } ?? "none"
            f["total"] = String(Int((t - startedAt).rounded()))
            let head = "[StreamTrace.wire] id=\(traceId ?? "-") kind=\(kind)"
            return head + " " + f.sorted { $0.key < $1.key }.map { "\($0.key)=\(StreamTraceState.clean($0.value))" }.joined(separator: " ")
        }
        StreamTraceRegistry.shared.removeWire(self)
        logger.info(line)
        ISHDiagLog.shared.note(line)
    }

    private func fieldsLocked() -> [String: String] {
        func ms(_ t: Double?) -> String { t.map { String(Int(($0 - startedAt).rounded())) } ?? "none" }
        return ["wire_status": status.map(String.init) ?? "none", "wire_rid": requestId ?? "none",
                "wire_first_byte": ms(firstByte), "wire_bytes": String(bytes),
                "wire_gap_max": String(Int(maxGap.rounded())), "wire_body_sent": ms(bodySentAt)]
    }
}

/// [FEAT-261031-01] Traces parked between Fallback and the agent loop, the
/// streams in flight (for path changes), and the Anthropic wires waiting to
/// be matched. One lock; only dictionary and array edits under it.
final class StreamTraceRegistry: @unchecked Sendable {
    static let shared = StreamTraceRegistry()

    private let lock = NSLock()
    private var parked: [ObjectIdentifier: StreamTraceRecorder] = [:]
    private var inflight: [String: StreamTraceRecorder] = [:]
    private var wires: [StreamWireTrace] = []
    /// [FEAT-261031-02] One 1 s timer for every stream's wait lines, running
    /// only while a stream is in flight.
    private var timer: DispatchSourceTimer?
    private let tickQueue = DispatchQueue(label: "com.minis.streamTrace.tick", qos: .utility)
    private var appState = "?"
    private var observing = false

    func park(_ trace: StreamTraceRecorder, owner: ObjectIdentifier) {
        let replaced = lock.withLock { parked.updateValue(trace, forKey: owner) }
        // A trace parked and never claimed (its request went another way).
        if let replaced, replaced !== trace { end(replaced) }
    }
    func takeParked(owner: ObjectIdentifier) -> StreamTraceRecorder? { lock.withLock { parked.removeValue(forKey: owner) } }
    func unpark(_ trace: StreamTraceRecorder) {
        lock.withLock {
            if let owner = parked.first(where: { $0.value === trace })?.key { parked.removeValue(forKey: owner) }
        }
    }

    func begin(_ trace: StreamTraceRecorder) {
        let id = trace.id
        let started = lock.withLock { () -> Bool in
            inflight[id] = trace
            guard timer == nil else { return false }
            let t = DispatchSource.makeTimerSource(queue: tickQueue)
            t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
            t.setEventHandler { [weak self] in self?.tick() }
            // Resumed before anyone can cancel it: a source released while
            // suspended traps.
            t.resume()
            timer = t
            return true
        }
        if started { observeAppState() }
    }

    func end(_ trace: StreamTraceRecorder) {
        let id = trace.id
        let stop = lock.withLock { () -> DispatchSourceTimer? in
            _ = inflight.removeValue(forKey: id)
            guard inflight.isEmpty, let t = timer else { return nil }
            timer = nil
            return t
        }
        stop?.cancel()
    }

    /// Every second: the wait lines that are due. A trace older than 30
    /// minutes that never finished is dropped (its owner went away).
    private func tick() {
        let now = StreamTraceClock.now()
        let (traces, app) = lock.withLock { (Array(inflight.values), appState) }
        for stale in traces where now - stale.startedAt > 1_800_000 { end(stale) }
        let due = traces.compactMap { t in t.dueWait(now: now).map { (trace: t, wait: $0) } }
        guard !due.isEmpty else { return }
        let pathLine = NetTrail.currentPathLine
        let pf = StreamTraceState.netFields(pathLine)
        for (trace, w) in due {
            var bodySent = w.bodySentMs
            var bytes = w.bytesIn
            // Anthropic: the body and the bytes are the URLProtocol's.
            if bodySent == nil, let p = wireProgress(tag: w.rawTag, start: trace.startedAt) {
                bodySent = p.bodySentAt.map { $0 - trace.startedAt }
                bytes = max(bytes, p.bytes)
            }
            let line = StreamTraceState.waitLine(id: w.id, prov: w.prov, ep: w.ep, waitedMs: w.waitedMs,
                                                 bodySentMs: bodySent, bytesIn: bytes, app: app, path: pf.status,
                                                 iface: pf.iface, vpn: pf.vpn, inflight: traces.count)
            logger.info(line)
            ISHDiagLog.shared.note(line)
        }
    }

    /// The latest unclaimed wire on the stream's route, started after it.
    private func wireProgress(tag: String, start: Double) -> (bodySentAt: Double?, bytes: Int)? {
        let candidates = lock.withLock { wires.filter { $0.rawTag == tag && $0.startedAt >= start - 50 } }
        for wire in candidates.sorted(by: { $0.startedAt > $1.startedAt }) {
            let p = wire.progress()
            if !p.claimed { return (p.bodySentAt, p.bytes) }
        }
        return nil
    }

    // MARK: App state

    private func observeAppState() {
        let first = lock.withLock { () -> Bool in
            guard !observing else { return false }
            observing = true
            return true
        }
        guard first else { return }
        DispatchQueue.main.async { [self] in
            let names: [(Notification.Name, String, String)] = [
                (AppLifecycle.didEnterBackground, "bg", "background"),
                (AppLifecycle.willEnterForeground, "inactive", "foreground"),
                (AppLifecycle.didBecomeActive, "fg", "active"),
                (AppLifecycle.willResignActive, "inactive", "resign"),
            ]
            // Kept for the app's lifetime, like the registry.
            for (name, state, event) in names {
                _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    self?.noteAppState(state, event: event)
                }
            }
            let now = Self.appStateName(AppLifecycle.stateName)
            lock.withLock { appState = now }
        }
    }

    static func appStateName(_ lifecycle: String) -> String {
        switch lifecycle {
        case "active": return "fg"
        case "background": return "bg"
        case "inactive": return "inactive"
        default: return "?"
        }
    }

    /// [FEAT-261031-02] An app state change: the streams in flight, each with
    /// its stage and wait. Logged only while one is in flight.
    private func noteAppState(_ state: String, event: String) {
        let traces = lock.withLock { () -> [StreamTraceRecorder] in
            appState = state
            return Array(inflight.values)
        }
        guard !traces.isEmpty else { return }
        let streams = traces.map { "\($0.id):\($0.stage):\($0.waitedMs)" }.sorted().joined(separator: ",")
        let line = "[StreamTrace] app_state event=\(event) app=\(state) inflight=\(traces.count) streams=\(streams)"
        logger.info(line)
        ISHDiagLog.shared.note(line)
    }

    func addWire(_ wire: StreamWireTrace) {
        lock.withLock {
            wires.append(wire)
            if wires.count > 32 { wires.removeFirst(wires.count - 32) }
        }
    }

    func removeWire(_ wire: StreamWireTrace) { lock.withLock { wires.removeAll { $0 === wire } } }

    /// The earliest unclaimed wire on the stream's route that started after
    /// the stream did (an Anthropic request starts inside its stream).
    func matchWire(for trace: StreamTraceRecorder) {
        // The trace's own lock is never taken under this one.
        let tag = trace.rawTag, start = trace.startedAt
        let candidates = lock.withLock { wires.filter { $0.rawTag == tag && $0.startedAt >= start - 50 } }
        for wire in candidates.sorted(by: { $0.startedAt < $1.startedAt }) {
            if let fields = wire.claim(by: trace.id) {
                trace.attachWire(fields)
                return
            }
        }
    }

    /// [FIX-261031-04] A user Stop (`at`: "stop" when it is pressed; "route" /
    /// "retry" / "midstream" where the router then declined to go on), the
    /// streams in flight with their stage and wait, and what the router did.
    func noteUserStop(fallback: String, at: String) {
        let traces = lock.withLock { Array(inflight.values) }
        let streams = traces.map { "\($0.id):\($0.stage):\($0.waitedMs)" }.sorted().joined(separator: ",")
        let line = "[StreamTrace] user_stop at=\(StreamTraceState.clean(at)) inflight=\(traces.count)"
            + " streams=\(streams.isEmpty ? "none" : streams) fallback=\(StreamTraceState.clean(fallback))"
        logger.info(line)
        ISHDiagLog.shared.note(line)
    }

    /// A network path change: how many streams are in flight, in which phase.
    func notePathChange(_ description: String) {
        let phases = lock.withLock { Array(inflight.values) }.map(\.phaseName)
        let byPhase = Dictionary(grouping: phases, by: { $0 }).map { "\($0.key):\($0.value.count)" }.sorted().joined(separator: ",")
        let line = "[StreamTrace] path_change if=\(StreamTraceState.clean(description)) inflight=\(phases.count) phases=\(byPhase.isEmpty ? "none" : byPhase)"
        logger.info(line)
        ISHDiagLog.shared.note(line)
    }
}
