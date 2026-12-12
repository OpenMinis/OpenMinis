import Foundation
import Network

private let logger = AppLogger(category: "NetTrail")

/// [FIX-261024-06] Network crash breadcrumbs for the BoringSSL teardown abort.
///
/// The recurring crash ("pointer being freed was not allocated" in
/// bssl::SSL_HANDSHAKE teardown under nw_endpoint_flow_failed_with_error, no
/// app frames; INV-261018-03, FIX-261020-02, INV-261022-01, INV-261024-01)
/// happens on Network.framework's thread while a TLS flow that FAILED is torn
/// down. Every case seen so far had a VPN / TUN proxy on (Surge), one came 4 s
/// after a path change, and none of the reports could say which connection it
/// was or what the network was doing. This records, as crash breadcrumbs:
///
/// - `net.path` on every network path change: status, interface types, a VPN
///   tunnel up or not, which system proxies are on;
/// - `net.task+` when a request task is created and `net.task-` when it ends
///   (`net.conn` after it when the connection details came in late),
///   each carrying the list of requests still in flight, so the last line
///   before a crash names the flows that were open. The end line adds the
///   error code (-999 = cancelled by the app), duration and the connection:
///   HTTP version, proxy, reused, TLS version, and whether the remote address
///   is a fake-IP (198.18/15, what Surge-style TUN proxies hand out) or
///   loopback (the app's own local entry).
///
/// Privacy (CrashBreadcrumbs' rule): a known provider host is written as its
/// short name, any other host as an 8-hex hash; no URL, path or header.
/// Cost: one line per request start / end and per path change.
///
/// [FEAT-261030-03] Each task line also names the task (`t<taskIdentifier>`)
/// and, for a pooled LLM stream, its request and session (`NetTrailTagged`:
/// "r0a3f/1 R3@63s s1a2b3c" = request 0a3f attempt 1, a Reused session on its
/// 3rd use, 63 s old, session tag 1a2b3c; N for a new one). A failed task
/// (anything but success and -999) gets a `net.fail` line of its own, so the
/// error, the request and the session survive even when the end line is cut at
/// the breadcrumb's 128 bytes. `net.*` lines are never coalesced.
enum NetTrail {
    // MARK: Path

    private static let pathQueue = DispatchQueue(label: "com.minis.netTrail.path", qos: .utility)
    private static var monitor: NWPathMonitor?
    private static var lastPathLine = ""
    private static let pathLock = NSLock()
    private static var sharedPathLine = ""

    /// [FEAT-261031-02] The latest path line ("" before the first), from any
    /// thread: the stream trace's wait lines read it.
    static var currentPathLine: String { pathLock.withLock { sharedPathLine } }

    /// Starts the path monitor. Call once at launch; later calls do nothing.
    static func start() {
        pathQueue.async {
            guard monitor == nil else { return }
            let m = NWPathMonitor()
            m.pathUpdateHandler = { path in
                // [FEAT-261107-06] Every update counts (the cancel gate's
                // path-quiet rule, the warm-up pause, the crash context),
                // including the ones whose summary line did not change.
                let flips = NetPathActivity.noteUpdate()
                CrashDiagState.notePathUpdate(flipsLastMinute: flips)
                let line = pathLine(path, proxy: systemProxySummary())
                guard line != lastPathLine else { return }
                lastPathLine = line
                pathLock.withLock { sharedPathLine = line }
                CrashBreadcrumbs.record("net.path", detail: "\(line) f60=\(flips)")
                // [FEAT-261107-03] For the crash context and the always-on log.
                CrashDiagState.noteNetEnvironment(CrashDiagState.environmentLine(pathLine: line))
                logger.info("[NetTrail] path \(line) f60=\(flips)")
            }
            m.start(queue: pathQueue)
            monitor = m
        }
    }

    // BEGIN pathSummary
    /// "sat if=wifi,other vpn=1 px=http,pac pri=other:utun3" - status,
    /// interface types, whether a VPN tunnel is up, which system proxies are
    /// on, and [FEAT-261107-06] the primary (first) interface, so a flip of
    /// the primary between the tunnel and cellular is a line of its own.
    static func pathLine(_ path: NWPath, proxy: (vpn: Bool, kinds: [String])) -> String {
        let status: String
        switch path.status {
        case .satisfied: status = "sat"
        case .unsatisfied: status = "unsat"
        case .requiresConnection: status = "reqconn"
        @unknown default: status = "?"
        }
        var types: [String] = []
        for i in path.availableInterfaces {
            let t = interfaceTypeName(i.type)
            if !types.contains(t) { types.append(t) }
        }
        var line = "\(status) if=\(types.isEmpty ? "none" : types.joined(separator: ","))"
        line += " vpn=\(proxy.vpn ? 1 : 0) px=\(proxy.kinds.isEmpty ? "none" : proxy.kinds.joined(separator: ","))"
        if path.isExpensive { line += " exp" }
        if path.isConstrained { line += " lowdata" }
        if let first = path.availableInterfaces.first {
            line += " pri=\(primaryLabel(type: interfaceTypeName(first.type), name: first.name))"
        }
        return line
    }

    static func interfaceTypeName(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "wifi"
        case .cellular: return "cell"
        case .wiredEthernet: return "eth"
        case .loopback: return "lo"
        case .other: return "other"
        @unknown default: return "?"
        }
    }

    /// [FEAT-261107-06] "cell:pdp_ip0", "other:utun3": the interface's type
    /// and BSD name (a kernel interface name, never an address), at most 16
    /// characters of the name.
    static func primaryLabel(type: String, name: String) -> String {
        let clean = name.prefix(16).filter { $0.isLetter || $0.isNumber || $0 == "_" }
        return clean.isEmpty ? type : "\(type):\(clean)"
    }

    /// From the system proxy settings: a VPN interface scoped in them
    /// (utun / ipsec / ppp / tun / tap), and which proxy kinds are on.
    static func proxySummary(_ settings: [String: Any]) -> (vpn: Bool, kinds: [String]) {
        let scoped = settings["__SCOPED__"] as? [String: Any] ?? [:]
        let vpn = scoped.keys.contains { name in
            ["utun", "ipsec", "ppp", "tun", "tap"].contains { name.hasPrefix($0) }
        }
        var kinds: [String] = []
        func on(_ key: String) -> Bool { (settings[key] as? NSNumber)?.boolValue ?? false }
        if on("HTTPEnable") { kinds.append("http") }
        if on("HTTPSEnable") { kinds.append("https") }
        if on("ProxyAutoConfigEnable") { kinds.append("pac") }
        if on("SOCKSEnable") { kinds.append("socks") }
        return (vpn, kinds)
    }
    // END pathSummary

    private static func systemProxySummary() -> (vpn: Bool, kinds: [String]) {
        guard let s = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return (false, []) }
        return proxySummary(s)
    }

    // MARK: Tasks

    private static let lock = NSLock()
    /// Tasks run through the async `data(for:)` / `bytes(for:)` APIs report
    /// their end to their own per-task delegate, not to the session's, so the
    /// session delegate never hears of it (found on the iPhone 8: the count
    /// only ever grew). Each task's `state` is observed too, and whichever
    /// of the two arrives first records the end; a task that is gone or no
    /// longer running is also dropped whenever the list is built.
    private struct Open {
        weak var task: URLSessionTask?
        let host: String
        /// "t12" or "t12 r0a3f/1 R3@63s s1a2b3c".
        let label: String
        let start: Date
        var observation: NSKeyValueObservation?
    }
    private static var inFlight: [ObjectIdentifier: Open] = [:]
    private static var connection: [ObjectIdentifier: String] = [:]
    /// [FIX-261107-01] TLS handshake state from each task's metrics
    /// ("done", "open", "reused", "none"), for its end line.
    private static var handshake: [ObjectIdentifier: String] = [:]

    static func taskCreated(_ task: URLSessionTask) {
        let host = hostLabel(task.originalRequest?.url?.host)
        // The per-task delegate of bytes(for:delegate:) is already set here.
        let label = taskLabel(id: task.taskIdentifier, tag: (task.delegate as? NetTrailTagged)?.trailTag)
        let observation = task.observe(\.state) { t, _ in
            if t.state == .completed { taskEnded(t, error: t.error) }
        }
        lock.lock()
        inFlight[ObjectIdentifier(task)] = Open(task: task, host: host, label: label, start: Date(), observation: observation)
        minis_diag_gauge_set(.urlTasks, Int64(inFlight.count))   // [FEAT-261107-03]
        lock.unlock()
        CrashBreadcrumbs.record("net.task+", detail: "\(host) \(label) \(inFlightList())")
    }

    static func taskMetrics(_ task: URLSessionTask, _ metrics: URLSessionTaskMetrics) {
        guard let t = metrics.transactionMetrics.last else { return }
        let base = connectionSummary(protocolName: t.networkProtocolName, proxy: t.isProxyConnection,
                                      reused: t.isReusedConnection,
                                      tls: t.negotiatedTLSProtocolVersion?.rawValue,
                                      remote: t.remoteAddress)
        // [FEAT-261107-06] Cellular or not, when the TLS handshake ran, the local port.
        let summary = base + " " + connectionExtras(cellular: t.isCellular, fetchStart: t.fetchStartDate,
                                                    hsStart: t.secureConnectionStartDate,
                                                    hsEnd: t.secureConnectionEndDate,
                                                    localPort: t.localPort,
                                                    transactions: metrics.transactionMetrics.count)
        let hs = handshakeState(start: t.secureConnectionStartDate, end: t.secureConnectionEndDate,
                                reused: t.isReusedConnection)
        lock.lock()
        let open = inFlight[ObjectIdentifier(task)] != nil
        if open {
            connection[ObjectIdentifier(task)] = summary
            handshake[ObjectIdentifier(task)] = hs
        }
        lock.unlock()
        // The state observer often reports the end before the metrics
        // arrive: the connection then gets a line of its own.
        if !open {
            CrashBreadcrumbs.record("net.conn", detail: "\(hostLabel(task.originalRequest?.url?.host)) \(summary)")
            // [FIX-261107-01] A cancelled or failed task whose end line went out
            // before its metrics: say now whether its TLS handshake finished.
            if let code = (task.error as NSError?)?.code, code != 0 {
                NetCancelLog.emit(tag: "NetEnd+", site: "NetTrail.metrics",
                                  id: "t\(task.taskIdentifier)", host: hostLabel(task.originalRequest?.url?.host),
                                  alive: nil, detail: "err=\(code) hs=\(hs) conn=\(summary)")
            }
        }
    }

    /// [FIX-261107-01] "done" (handshake finished), "open" (started, never
    /// finished), "reused" (an existing connection, no handshake), "none"
    /// (no TLS seen in the metrics).
    static func handshakeState(start: Date?, end: Date?, reused: Bool) -> String {
        if reused { return "reused" }
        guard start != nil else { return "none" }
        return end != nil ? "done" : "open"
    }

    static func taskEnded(_ task: URLSessionTask, error: Error?) {
        let key = ObjectIdentifier(task)
        lock.lock()
        // The delegate and the state observer can both report one end.
        guard let entry = inFlight.removeValue(forKey: key) else {
            lock.unlock()
            return
        }
        minis_diag_gauge_set(.urlTasks, Int64(inFlight.count))   // [FEAT-261107-03]
        let conn = connection.removeValue(forKey: key) ?? "-"
        let hsFromMetrics = handshake.removeValue(forKey: key)
        lock.unlock()
        entry.observation?.invalidate()
        let list = inFlightList()
        let host = entry.host
        let alive = Date().timeIntervalSince(entry.start)
        let secs = String(format: "%.1fs", alive)
        let code = (error as NSError?)?.code ?? 0
        let id = "t\(task.taskIdentifier)"
        CrashBreadcrumbs.record("net.task-", detail: "\(host) \(id) err=\(code) \(secs) \(conn) \(list)")
        // [FIX-261107-01] Every cancelled or failed request (-999 included)
        // gets a line, with whether its TLS handshake had finished: from the
        // metrics when they came first, else inferred from bytes moved (a
        // response or body bytes need a finished handshake), else "?".
        if code != 0 {
            let hs = hsFromMetrics
                ?? ((task.response != nil || task.countOfBytesReceived > 0) ? "done~" : "?")
            NetCancelLog.emit(tag: "NetEnd", site: "NetTrail.taskEnded", id: entry.label, host: host, alive: alive,
                              detail: "err=\(code) \(NetCancelLogFormat.errorName(code)) hs=\(hs) conn=\(conn) inflight=\(list)")
        }
        if code != 0 && code != NSURLErrorCancelled {
            CrashBreadcrumbs.record("net.fail", detail: "\(host) \(entry.label) err=\(code) \(secs) \(conn)")
            logger.info("[NetTrail] task \(host) failed err=\(code) after \(secs) conn=\(conn) inflight=\(list)")
            // [FEAT-261027-15] Counted by domain and code (no host) for the iSH diagnostic log.
            if let error = error as NSError? { ISHDiagLog.shared.noteNetworkFailure(error) }
        }
    }

    /// [FIX-261107-01] A cancel of `task` is about to be issued: one line with
    /// the task's trail label, host and age when NetTrail knows it (sessions
    /// made by NetworkSessionFactory), else its bare id and host.
    static func noteCancel(_ task: URLSessionTask?, reason: NetCancelReason, site: String, detail: String? = nil) {
        guard let task else {
            NetCancelLog.note(reason, site: site, detail: (detail.map { $0 + " " } ?? "") + "task=nil")
            return
        }
        lock.lock()
        let open = inFlight[ObjectIdentifier(task)]
        lock.unlock()
        let state: String
        switch task.state {
        case .running: state = "running"
        case .suspended: state = "suspended"
        case .canceling: state = "canceling"
        case .completed: state = "completed"
        @unknown default: state = "?"
        }
        let moved = task.response != nil || task.countOfBytesReceived > 0 || task.countOfBytesSent > 0
        NetCancelLog.note(reason, site: site,
                          id: open?.label ?? "t\(task.taskIdentifier)",
                          host: open?.host ?? hostLabel(task.originalRequest?.url?.host),
                          alive: open.map { Date().timeIntervalSince($0.start) },
                          detail: "state=\(state) bytes=\(moved ? 1 : 0)" + (detail.map { " " + $0 } ?? ""))
    }

    /// [FIX-261107-01] A whole session is about to be torn down.
    static func noteSessionCancel(_ session: URLSession, reason: NetCancelReason, site: String, detail: String? = nil) {
        NetCancelLog.note(reason, site: site, id: "s\(sessionLabel(sessionTag(session)))", detail: detail)
    }

    /// "n=2[openai,h:1a2b3c4d]" - the requests still open. Takes `lock`
    /// itself, and reads task state / ends observations OUTSIDE it: a state
    /// observer can be called while URLSession holds its own task lock, and
    /// it then waits for `lock` - reading `state` under `lock` would take the
    /// two in the opposite order.
    private static func inFlightList() -> String {
        lock.lock()
        let snapshot = inFlight
        lock.unlock()
        let finished = snapshot.filter { _, open in
            guard let state = open.task?.state else { return true }
            return state != .running && state != .suspended
        }
        lock.lock()
        for key in finished.keys { inFlight.removeValue(forKey: key) }
        minis_diag_gauge_set(.urlTasks, Int64(inFlight.count))   // [FEAT-261107-03]
        if connection.count > 64 { connection.removeAll() }
        if handshake.count > 64 { handshake.removeAll() }
        let hosts = inFlight.values.sorted { $0.start < $1.start }.map(\.host)
        lock.unlock()
        for open in finished.values { open.observation?.invalidate() }
        let shown = hosts.prefix(4).joined(separator: ",")
        return "n=\(hosts.count)[\(shown)\(hosts.count > 4 ? ",..." : "")]"
    }

    // BEGIN taskSummary
    /// [FEAT-261030-03] "t12", or "t12 <tag>" for a task whose delegate tags it.
    static func taskLabel(id: Int, tag: String?) -> String {
        guard let tag, !tag.isEmpty else { return "t\(id)" }
        return "t\(id) \(tag)"
    }

    /// [FEAT-261030-03] The trace's tag: "r0a3f/1 R3@63s s1a2b3c" (request and
    /// attempt, Reused / New, use count @ age in whole seconds, session tag).
    static func requestTag(id: String, attempt: Int, reused: Bool, uses: Int, age: TimeInterval, session: UInt32) -> String {
        let secs = age.isFinite && age >= 0 ? Int(age) : 0
        return "r\(id)/\(attempt) \(reused ? "R" : "N")\(uses)@\(secs)s s\(sessionLabel(session))"
    }

    /// 6 hex digits of a session tag.
    static func sessionLabel(_ tag: UInt32) -> String {
        let hex = String(tag & 0xFFFFFF, radix: 16)
        return String(repeating: "0", count: max(0, 6 - hex.count)) + hex
    }

    private static let knownHosts: [(suffix: String, label: String)] = [
        ("anthropic.com", "anthropic"), ("openai.com", "openai"), ("chatgpt.com", "openai"),
        ("googleapis.com", "google"), ("deepseek.com", "deepseek"), ("openrouter.ai", "openrouter"),
        ("x.ai", "xai"), ("githubcopilot.com", "copilot"), ("github.com", "github"),
        ("moonshot.cn", "moonshot"), ("moonshot.ai", "moonshot"), ("bigmodel.cn", "zhipu"),
        ("z.ai", "zhipu"), ("aliyuncs.com", "aliyun"), ("volces.com", "volc"),
        ("minimax.io", "minimax"), ("minimaxi.com", "minimax"), ("siliconflow.cn", "silicon"),
        ("mistral.ai", "mistral"), ("groq.com", "groq"), ("xiaomimimo.com", "mimo"),
    ]

    /// A known provider host's short name, "lo" for this device, else an
    /// 8-hex hash of the host (never the host itself).
    static func hostLabel(_ host: String?) -> String {
        guard let h = host?.lowercased(), !h.isEmpty else { return "none" }
        if h == "localhost" || h == "127.0.0.1" || h == "::1" { return "lo" }
        for k in knownHosts where h == k.suffix || h.hasSuffix("." + k.suffix) { return k.label }
        return "h:" + CrashBreadcrumbs.hash8(h)
    }

    /// "h2 px0 re1 t13 fake" - HTTP version, through a proxy, reused
    /// connection, TLS version, remote address class.
    static func connectionSummary(protocolName: String?, proxy: Bool, reused: Bool,
                                  tls: UInt16?, remote: String?) -> String {
        let proto = protocolName.map { $0 == "http/1.1" ? "h1" : $0 } ?? "?"
        let tlsText: String
        switch tls {
        case 0x0304: tlsText = "t13"
        case 0x0303: tlsText = "t12"
        case nil: tlsText = "t-"
        default: tlsText = "t?"
        }
        return "\(proto) px\(proxy ? 1 : 0) re\(reused ? 1 : 0) \(tlsText) \(remoteClass(remote))"
    }

    /// [FEAT-261107-06] "c1 hs=35+120ms lp=51234 tx=2": over cellular (c1 / c0),
    /// the TLS handshake's start after the fetch start + its length ("+open"
    /// when it never finished, "hs=-" without one), the local port, and the
    /// number of transactions when more than one (a redirect or retry).
    static func connectionExtras(cellular: Bool, fetchStart: Date?, hsStart: Date?, hsEnd: Date?,
                                 localPort: Int?, transactions: Int) -> String {
        func ms(_ a: Date, _ b: Date) -> Int { max(0, Int((b.timeIntervalSince(a) * 1000).rounded())) }
        var parts = ["c\(cellular ? 1 : 0)"]
        if let hsStart {
            let offset = fetchStart.map { ms($0, hsStart) }.map(String.init) ?? "?"
            parts.append("hs=\(offset)+" + (hsEnd.map { "\(ms(hsStart, $0))ms" } ?? "open"))
        } else {
            parts.append("hs=-")
        }
        if let localPort, localPort > 0 { parts.append("lp=\(localPort)") }
        if transactions > 1 { parts.append("tx=\(transactions)") }
        return parts.joined(separator: " ")
    }

    /// fake = 198.18.0.0/15 (TUN proxies' fake IPs), lo, v4, v6, or "-".
    static func remoteClass(_ address: String?) -> String {
        guard let a = address, !a.isEmpty else { return "-" }
        if a == "127.0.0.1" || a == "::1" || a.hasPrefix("127.") { return "lo" }
        if a.hasPrefix("198.18.") || a.hasPrefix("198.19.") { return "fake" }
        return a.contains(":") ? "v6" : "v4"
    }
    // END taskSummary

    /// [FEAT-261030-03] A short tag for a session, the same in its breadcrumbs,
    /// its pool lines and the crash handler's `[net-fail]` lines: 24 bits of
    /// its address. Two sessions can share one only if the second reuses the
    /// first's memory after it is gone - `net.pool` lines show which.
    static func sessionTag(_ session: AnyObject) -> UInt32 {
        UInt32(truncatingIfNeeded: UInt(bitPattern: ObjectIdentifier(session).hashValue) >> 4) & 0xFFFFFF
    }
}

/// [FEAT-261030-03] A task delegate that names its task for the network trail
/// (LLMRequestTrace). Read once, when the task is created.
protocol NetTrailTagged: AnyObject {
    var trailTag: String { get }
}

/// [FIX-261024-06] The delegate NetworkSessionFactory gives its sessions: it
/// reports task creation, metrics and completion to NetTrail and passes every
/// delegate call on to the caller's own delegate (if any) unchanged -
/// selectors it does not implement go straight to `inner` through ObjC
/// forwarding, the three it does are forwarded explicitly.
final class NetTrailSessionDelegate: NSObject, URLSessionDataDelegate {
    private let inner: URLSessionDelegate?

    init(inner: URLSessionDelegate?) {
        self.inner = inner
    }

    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) { return true }
        return (inner as AnyObject?)?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let inner, (inner as AnyObject).responds(to: aSelector) { return inner }
        return super.forwardingTarget(for: aSelector)
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        NetTrail.taskCreated(task)
        (inner as? URLSessionTaskDelegate)?.urlSession?(session, didCreateTask: task)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        NetTrail.taskMetrics(task, metrics)
        (inner as? URLSessionTaskDelegate)?.urlSession?(session, task: task, didFinishCollecting: metrics)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        NetTrail.taskEnded(task, error: error)
        (inner as? URLSessionTaskDelegate)?.urlSession?(session, task: task, didCompleteWithError: error)
    }
}

// MARK: - [FEAT-261107-06] Path activity and the BoringSSL teardown mitigations

// BEGIN NetPathFlips (NetMitigationTests compiles this block)
/// [FEAT-261107-06] (INV-261107-05) Network path updates in a sliding window:
/// how many in the last `window` seconds, and when the last one came. Pure,
/// so the window and the "unstable" rule can be tested with a fake clock.
struct NetPathFlips {
    /// The sliding window, seconds.
    let window: TimeInterval
    /// Updates kept at most (a path storming faster than this still reads as unstable).
    let maxKept: Int
    private(set) var times: [TimeInterval] = []
    private(set) var last: TimeInterval?

    init(window: TimeInterval = 60, maxKept: Int = 256) {
        self.window = window
        self.maxKept = maxKept
    }

    /// One update at `t`; returns the updates in the window, this one included.
    mutating func note(_ t: TimeInterval) -> Int {
        last = t
        times.append(t)
        if times.count > maxKept { times.removeFirst(times.count - maxKept) }
        return count(at: t)
    }

    /// The updates in the window ending at `t`.
    mutating func count(at t: TimeInterval) -> Int {
        if let cut = times.firstIndex(where: { t - $0 < window }) {
            if cut > 0 { times.removeFirst(cut) }
        } else {
            times.removeAll()
        }
        return times.count
    }

    /// Updates in the last minute at or above this mean the path is flapping.
    static let flappingCount = 3
    /// An update this recent means the path may still be settling.
    static let settlingSeconds: TimeInterval = 5

    /// Why the path counts as unstable at `t` ("flap" / "settling"), or nil when it is calm.
    mutating func unstableReason(at t: TimeInterval) -> String? {
        if count(at: t) >= Self.flappingCount { return "flap" }
        if let last, t - last < Self.settlingSeconds { return "settling" }
        return nil
    }
}
// END NetPathFlips

/// [FEAT-261107-06] The app-wide record of NetTrail's path monitor, readable
/// from any thread (the cancel gate's queue, the main actor). Times are
/// `ProcessInfo.systemUptime`, the cancel gate's clock.
enum NetPathActivity {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var flips = NetPathFlips()

    /// From NetTrail's path monitor, on every update; returns the updates in
    /// the last 60 s.
    @discardableResult
    static func noteUpdate(at t: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        lock.withLock { flips.note(t) }
    }

    /// The uptime of the last path update, or nil before the first.
    static var lastChangeUptime: TimeInterval? { lock.withLock { flips.last } }

    /// Updates in the last 60 s.
    static func flipsLastMinute(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        lock.withLock { flips.count(at: now) }
    }

    /// Milliseconds since the last path update, or -1 before the first.
    static func msSinceLastChange(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Int {
        guard let last = lastChangeUptime else { return -1 }
        return Int(((now - last) * 1000).rounded())
    }

    /// "flap" / "settling" while the path is unstable, else nil.
    static func unstableReason(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> String? {
        lock.withLock { flips.unstableReason(at: now) }
    }
}
