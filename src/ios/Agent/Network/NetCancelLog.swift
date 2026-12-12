import Foundation

// [FIX-261107-01] Diagnostics only: a log line on every path that cancels or
// tears down a network request or connection, and on every request that ends
// cancelled or failed, so the next TLS teardown crash can be read against a
// timeline of who cancelled which connection.
//
// TestFlight 1.16 (21) and (22): three crashes with one signature, all on
// iOS 27.3 - SSL_free -> bssl::SSL_HANDSHAKE::~SSL_HANDSHAKE -> free:
// POINTER_BEING_FREED_WAS_NOT_ALLOCATED, on a Network.framework thread
// (nw_endpoint_flow_failed_with_error -> nw_protocol_remove_input_handler),
// no Minis frame. Users were running sub-agent tasks or had the app in the
// background. Nothing here changes when or how anything is cancelled.
//
// Lines go to the app log (category NetCancel), the always-on diagnostic log
// (ISHDiagLog, diag-probes.log) and the crash handler's breadcrumb ring, which
// is what survives an abort. Hosts are NetTrail labels; never a URL, query,
// header, key or body. Requests are named by NetTrail's task label
// ("t12 r0a3f/1 N1@0s s1a2b3c"), the same id the request's own [LLMPool] and
// [NetTrail] lines carry, so creation, cancel and end can be joined.

// BEGIN NetCancelLogFormat
/// Why a request or connection is being cancelled or torn down.
enum NetCancelReason: String, CaseIterable {
    /// The user pressed Stop, switched model, or closed what was running.
    case userStop
    /// A watchdog or timeout gave up on it.
    case timeout
    /// The app went to the background.
    case background
    /// The chat session or view that owned it went away.
    case sessionEnd
    /// A sub-agent job finished, was cancelled, or timed out.
    case subagentEnd
    /// Torn down so the request can be sent again.
    case retry
    /// Cleanup in a deinit.
    case deinitCleanup
    /// The stream ended (finished, failed, or its consumer stopped reading)
    /// and its connection is being released.
    case streamEnd
    /// The consumer of an async stream cancelled it.
    case streamCancelled
    /// The request failed (HTTP error, failed open) and its session is torn down.
    case failure
    /// Replaced by a new session or connection (rebuild, reset).
    case superseded
    case other

    /// The reason a cancel gate `source` stands for ("openai.stream.end",
    /// "registry.reset.network", "anthropic.oauth.stopLoading", ...).
    static func from(source: String) -> NetCancelReason {
        let s = source.lowercased()
        if s.contains("stop-button") || s.contains("user") || s.contains("model-switch") { return .userStop }
        if s.contains("timeout") || s.contains("watchdog") || s.contains("stall") { return .timeout }
        if s.contains("background") { return .background }
        if s.contains("deinit") { return .deinitCleanup }
        if s.contains("retry") { return .retry }
        if s.contains("error") || s.contains("fail") { return .failure }
        if s.contains("rebuild") || s.contains("reset") { return .superseded }
        if s.hasSuffix(".end") || s.contains("stoploading") { return .streamEnd }
        return .other
    }
}

enum NetCancelLogFormat {
    /// "[NetCancel] reason=userStop site=AIChatViewModel.cancelStreaming id=t12 r0a3f/1 host=openai
    ///  alive=12.34s main=1 app=active detail=…" - fields that are nil are left out.
    static func line(tag: String = "NetCancel", reason: NetCancelReason?, site: String, id: String?, host: String?,
                     alive: TimeInterval?, main: Bool, app: String, detail: String?) -> String {
        var parts = ["[\(tag)]"]
        if let reason { parts.append("reason=\(reason.rawValue)") }
        parts.append("site=\(site)")
        if let id, !id.isEmpty { parts.append("id=\(id)") }
        if let host, !host.isEmpty { parts.append("host=\(host)") }
        if let alive, alive.isFinite, alive >= 0 { parts.append(String(format: "alive=%.2fs", alive)) }
        parts.append("main=\(main ? 1 : 0)")
        parts.append("app=\(app)")
        if let detail, !detail.isEmpty { parts.append(detail) }
        return parts.joined(separator: " ")
    }

    /// Whether a cancel gate teardown is worth a line: a live task being
    /// cancelled, or a session torn down for anything but a normal stream end
    /// (every finished stream releases its session; that is not news).
    static func gateShouldLog(source: String, taskRunning: Bool?) -> Bool {
        if let taskRunning { return taskRunning }
        return NetCancelReason.from(source: source) != .streamEnd
    }

    /// The URL error codes worth naming in an end line.
    static func errorName(_ code: Int) -> String {
        switch code {
        case NSURLErrorCancelled: return "cancelled"
        case NSURLErrorNetworkConnectionLost: return "connectionLost"
        case NSURLErrorTimedOut: return "timedOut"
        case NSURLErrorNotConnectedToInternet: return "offline"
        case NSURLErrorSecureConnectionFailed: return "tlsFailed"
        case NSURLErrorCannotConnectToHost: return "cannotConnect"
        default: return "other"
        }
    }
}
// END NetCancelLogFormat

enum NetCancelLog {
    private static let logger = AppLogger(category: "NetCancel")
    private static let lock = NSLock()
    nonisolated(unsafe) private static var state = "unknown"
    nonisolated(unsafe) private static var observers: [NSObjectProtocol] = []

    /// The app's state as last seen on the main thread, readable from any
    /// thread ("active", "inactive", "background"). Cancels happen on network
    /// and gate queues, where UIApplication cannot be asked.
    static var appState: String { lock.withLock { state } }

    /// Once, at launch, on the main thread.
    static func start() {
        let center = NotificationCenter.default
        func set(_ s: String) {
            lock.withLock { state = s }
            CrashDiagState.noteAppState(s)   // [FEAT-261107-03]
        }
        set(AppLifecycle.stateName)
        let pairs: [(Notification.Name, String)] = [
            (AppLifecycle.didBecomeActive, "active"),
            (AppLifecycle.willResignActive, "inactive"),
            (AppLifecycle.didEnterBackground, "background"),
            (AppLifecycle.willEnterForeground, "inactive"),
        ]
        let tokens = pairs.map { name, value in
            center.addObserver(forName: name, object: nil, queue: nil) { _ in set(value) }
        }
        lock.withLock { observers = tokens }
    }

    /// One line, cheap enough for a cancel path: string formatting, an async
    /// file append (ISHDiagLog's queue) and a ring write.
    static func note(_ reason: NetCancelReason, site: String, id: String? = nil, host: String? = nil,
                     alive: TimeInterval? = nil, detail: String? = nil) {
        emit(NetCancelLogFormat.line(reason: reason, site: site, id: id, host: host, alive: alive,
                                     main: Thread.isMainThread, app: appState, detail: detail))
    }

    /// A line in NetCancel's format with another tag ("NetEnd"), no reason.
    static func emit(tag: String, site: String, id: String?, host: String?, alive: TimeInterval?, detail: String?) {
        emit(NetCancelLogFormat.line(tag: tag, reason: nil, site: site, id: id, host: host, alive: alive,
                                     main: Thread.isMainThread, app: appState, detail: detail))
    }

    private static func emit(_ line: String) {
        logger.info(line)
        ISHDiagLog.shared.note(line)
        CrashBreadcrumbs.record("net.cancel", detail: String(line.dropFirst(line.hasPrefix("[NetCancel] ") ? 12 : 0)))
        // [FEAT-261107-03] The crash handler's ring of the last 32, and a
        // canary check at most every 10 s.
        CrashDiagState.noteNetEvent(line)
    }

    /// "AIChatViewModel+Cancel.cancelStreaming(scope:)" from #fileID / #function.
    static func site(_ fileID: String, _ function: String) -> String {
        let file = fileID.split(separator: "/").last.map { $0.replacingOccurrences(of: ".swift", with: "") } ?? fileID
        return "\(file).\(function)"
    }
}
