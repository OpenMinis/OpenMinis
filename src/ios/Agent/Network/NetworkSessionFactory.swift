import Foundation
import Network

private let logger = AppLogger(category: "Network")

/// A thread-safe snapshot of what URLSession builders need from Settings >
/// Network: whether the local entry listens, its credentials, and which
/// route each policy tag resolves to. NetworkHub (main actor) publishes it;
/// sessions are built on any thread.
final class NetworkRuntime: @unchecked Sendable {
    static let shared = NetworkRuntime()

    struct Snapshot: Equatable {
        var port: Int?
        var password = ""
        /// [FEAT-261020-04] The entry's HTTP proxy front; nil = not listening.
        var httpPort: Int?
        /// Tailscale is on AND its node can reach the tailnet (NetworkHub
        /// publishes false while it is logged out, see TailscaleStatus.tailnetUsable).
        var tailscaleEnabled = false
        var defaultRoute = "direct"
        /// tag -> raw route ("default" = follow defaultRoute)
        var tagRoutes: [String: String] = [:]
        /// Bumped on every change; cached sessions built for an older value are replaced.
        var generation = 0

        /// The concrete route for `tag` (never "default").
        func route(for tag: String) -> NetworkRoute {
            let r = NetworkRoute(raw: tagRoutes[tag] ?? "default")
            return r == .followDefault ? NetworkRoute(raw: defaultRoute) : r
        }

        /// The entry is used when the route is not plain direct, or when
        /// Tailscale is on (tailnet destinations must be split off whatever
        /// the route). Otherwise — and whenever the entry is not listening —
        /// sessions are exactly as before the Network module existed.
        func endpoint(for tag: String) -> SocksEndpoint? {
            guard let port, !password.isEmpty, route(for: tag) != .direct || tailscaleEnabled else { return nil }
            return SocksEndpoint(port: port, tag: tag, password: password, httpPort: httpPort)
        }
    }

    private let lock = NSLock()
    private var value = Snapshot()

    var snapshot: Snapshot {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func publish(_ next: Snapshot) {
        lock.lock()
        var n = next
        // Compare without the generation (callers pass 0): only a real change
        // bumps it, so a no-op apply does not rebuild every cached session.
        var current = value
        current.generation = 0
        n.generation = 0
        n.generation = value.generation + (n == current ? 0 : 1)
        let changed = n.generation != value.generation
        value = n
        lock.unlock()
        if changed {
            logger.info("[Net][Session] runtime gen=\(n.generation) entry=\(n.port.map { "127.0.0.1:\($0)" } ?? "off") tailscale=\(n.tailscaleEnabled) default=\(n.defaultRoute) tags=\(n.tagRoutes.count) — cached sessions of older generations are rebuilt on next use")
        }
    }
}

/// Builds URLSessions whose connections follow Settings > Network.
///
/// Every session for traffic that a route can apply to is made here. For a
/// tag whose route is plain direct (the default) with Tailscale off, or when
/// the local entry is not listening, the configuration is left untouched —
/// identical to the app before the Network module. Otherwise the session's proxy is the local
/// SOCKS5 entry (127.0.0.1, per-process password), with the tag as username,
/// and the Go core decides tailnet / upstream proxy / direct per connection.
///
/// iOS 17+ only (URLSessionConfiguration.proxyConfigurations). On iOS 16
/// sessions stay direct.
enum NetworkSessionFactory {

    /// Policy tag of a provider instance.
    static func tag(forProvider instanceId: String) -> String { "prov:\(instanceId)" }

    /// Points `config` at the local entry for `tag` if the route needs it.
    /// Returns the endpoint applied, nil if the session stays direct.
    @discardableResult
    static func apply(_ config: URLSessionConfiguration, tag: String) -> SocksEndpoint? {
        guard let ep = NetworkRuntime.shared.snapshot.endpoint(for: tag) else { return nil }
        guard #available(iOS 17.0, *) else {
            logOnce("ios16:\(tag)", "[Net][Session] tag=\(tag): iOS < 17 has no URLSession proxy API → this session stays direct")
            return nil
        }
        guard let port = NWEndpoint.Port(rawValue: UInt16(ep.port)) else { return nil }
        let proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: NWEndpoint.Host(ep.host), port: port))
        proxy.applyCredential(username: ep.tag, password: ep.password)
        config.proxyConfigurations = [proxy]
        return ep
    }

    // MARK: - Cached sessions

    private struct Key: Hashable { let purpose: String; let tag: String }
    private struct Entry { let session: URLSession; let generation: Int }
    private static let lock = NSLock()
    private static var cache: [Key: Entry] = [:]

    /// A long-lived session for `purpose` (e.g. "openai-shared") and `tag`.
    /// Rebuilt when Settings > Network changes; the replaced session finishes
    /// its running tasks and is then invalidated. `onCreate` runs once per
    /// new session (e.g. LLMSessionRegistry registration).
    static func session(_ purpose: String, tag: String,
                        make: () -> URLSessionConfiguration,
                        onCreate: (URLSession) -> Void = { _ in }) -> URLSession {
        let gen = NetworkRuntime.shared.snapshot.generation
        let key = Key(purpose: purpose, tag: tag)
        lock.lock()
        if let e = cache[key], e.generation == gen {
            lock.unlock()
            return e.session
        }
        let config = make()
        let ep = apply(config, tag: tag)
        // [FIX-261024-06] NetTrail records the session's tasks.
        let session = URLSession(configuration: config, delegate: NetTrailSessionDelegate(inner: nil), delegateQueue: nil)
        let old = cache[key]?.session
        cache[key] = Entry(session: session, generation: gen)
        lock.unlock()
        // [FIX-261103-11] Through LLMCancelGate: these are the long-lived LLM
        // sessions (gemini-stream, openai-shared, voice, ...), torn down one at
        // a time like every other LLM teardown.
        if let old { LLMCancelGate.shared.finishAndInvalidate(old, source: "netfactory.rebuild.\(purpose)") }
        onCreate(session)
        logger.info("[Net][Session] \(old == nil ? "create" : "rebuild") \(purpose) tag=\(tag) gen=\(gen) via=\(ep.map { "entry 127.0.0.1:\($0.port) route=\(NetworkRuntime.shared.snapshot.route(for: tag).raw)" } ?? "direct")\(old == nil ? "" : " (previous session finishes its tasks, then is invalidated)")")
        return session
    }

    /// Stand-in for URLSession.shared: returns URLSession.shared itself when
    /// the route for `tag` is direct (no behaviour change), else a cached
    /// default-configured session through the local entry.
    static func plain(tag: String) -> URLSession {
        guard NetworkRuntime.shared.snapshot.endpoint(for: tag) != nil else { return URLSession.shared }
        return session("plain", tag: tag, make: { URLSessionConfiguration.default })
    }

    /// A one-off session (caller owns and invalidates it).
    static func makeSession(tag: String, config: URLSessionConfiguration,
                            delegate: URLSessionDelegate? = nil, delegateQueue: OperationQueue? = nil) -> URLSession {
        if let ep = apply(config, tag: tag) {
            // One-off sessions (one per stream): log once per tag and generation.
            let gen = NetworkRuntime.shared.snapshot.generation
            logOnce("oneoff:\(tag):\(gen)", "[Net][Session] per-request sessions tag=\(tag) gen=\(gen) via=entry 127.0.0.1:\(ep.port) route=\(NetworkRuntime.shared.snapshot.route(for: tag).raw)")
        }
        // [FIX-261024-06] NetTrail records the session's tasks and passes
        // every delegate call on to `delegate` unchanged.
        return URLSession(configuration: config, delegate: NetTrailSessionDelegate(inner: delegate),
                          delegateQueue: delegateQueue)
    }

    // Separate from `lock`: session() holds `lock` while calling apply(),
    // which may log; NSLock is not recursive.
    private static let logLock = NSLock()
    private static var logged = Set<String>()
    private static func logOnce(_ key: String, _ line: String) {
        logLock.lock()
        let first = logged.insert(key).inserted
        if logged.count > 512 { logged.removeAll() }
        logLock.unlock()
        if first { logger.info(line) }
    }

    /// Header that carries the tag from an outer session to the inner session
    /// a URLProtocol opens (Anthropic HTTP clients); stripped before sending.
    static let tagHeader = "X-Minis-Net-Tag"

    // MARK: - Ambient tag

    /// [FEAT-261021-14] The tag for requests whose call site does not know
    /// which provider it serves: model lists, OAuth refresh and quota helpers
    /// are shared code called from many places. The entry point that does
    /// know (fetchModelsForInstance, validAccessToken(instanceId:), the quota
    /// store) runs them under `withProvider(_:)`; everything else - app
    /// downloads, first OAuth sign-in - stays on "default". Child tasks
    /// inherit it; `Task.detached` does not, and falls back to "default".
    @TaskLocal static var ambientTag: String = "default"

    /// Runs `operation` with `prov:<instanceId>` as the ambient tag.
    nonisolated(nonsending)
    static func withProvider<R>(_ instanceId: String,
                                _ operation: nonisolated(nonsending) () async throws -> R) async rethrows -> R {
        try await $ambientTag.withValue(tag(forProvider: instanceId), operation: operation)
    }

    /// `URLSession.shared` stand-in for the ambient tag: the shared session
    /// itself while that route is direct (no behaviour change).
    static func plain() -> URLSession { plain(tag: ambientTag) }
}
