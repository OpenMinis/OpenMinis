import Foundation
import Network

private let logger = AppLogger(category: "Tailscale")

/// Login links (login.tailscale.com/a/<token>) are bearer-like: whoever opens
/// one can claim this node. tsnet prints the link every 5 s while waiting.
private let tailscaleLoginLinkPattern = try! NSRegularExpression(pattern: #"(login\.tailscale\.com/a/)[A-Za-z0-9]+"#)

/// Log lines from the Go node (tailscale + our tsnet wrapper). A C function
/// pointer, so it cannot capture anything; it only touches globals.
private let tailscaleLogCallback: @convention(c) (UnsafePointer<CChar>?) -> Void = { line in
    guard let line else { return }
    let text = String(cString: line)
    let range = NSRange(text.startIndex..., in: text)
    logger.info(tailscaleLoginLinkPattern.stringByReplacingMatches(in: text, range: range, withTemplate: "$1<redacted>"))
    // [FIX-261019-30] A proxy or the node failing again and again -> banner.
    NetworkAlertCenter.ingest(logLine: text)
}

/// Swift side of the embedded Tailscale node.
///
/// The node lives in Go (deps/rclone-mobile/tsnet) and is linked through
/// Rclone.xcframework: one process cannot link two Go c-archives, so rclone
/// and tsnet share one Go runtime. Every C entry point returns a JSON string
/// `{"ok":true[,"result":...]}` / `{"ok":false,"error":"..."}` that must be
/// freed with MinisTsFreeString; `call` does both.
///
/// The Go calls block (Start waits for the control server, Dial for the
/// peer), so callers run them off the main thread.
final class TailscaleNode: @unchecked Sendable {
    static let shared = TailscaleNode()

    struct NodeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private let lock = NSLock()
    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "com.openminis.tailscale.path")
    private var lastDefaultInterface: String?

    private init() {
        MinisTsSetLogger(tailscaleLogCallback)
    }

    // MARK: - State directory

    /// Application Support/Tailscale: the node key and login state
    /// (tailscaled.state). Excluded from iCloud / iTunes backups — a restored
    /// node key on another device would impersonate this one.
    static var stateDirectory: URL {
        let base = AppDirectories.applicationSupport
        return base.appendingPathComponent("Tailscale", isDirectory: true)
    }

    /// The node key is a credential: the directory and every file in it are
    /// NSFileProtectionComplete, unreadable while the device is locked. New
    /// files inherit the directory's class; files written by an earlier build
    /// are upgraded here. Consequence: the node can only START while the
    /// device is unlocked (a running node keeps its key in memory).
    private static func prepareStateDirectory() throws -> URL {
        var dir = stateDirectory
        let fm = FileManager.default
        let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: protection)
        } else {
            try? fm.setAttributes(protection, ofItemAtPath: dir.path)
            for name in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                try? fm.setAttributes(protection, ofItemAtPath: dir.appendingPathComponent(name).path)
            }
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }

    // MARK: - Calls

    /// cgo exports take `char *` (not const), so Swift needs a mutable copy.
    private static func withCStrings<T>(_ strings: [String], _ body: ([UnsafeMutablePointer<CChar>]) throws -> T) rethrows -> T {
        let ptrs = strings.map { strdup($0)! }
        defer { ptrs.forEach { free($0) } }
        return try body(ptrs)
    }

    /// Runs one C entry point and decodes its JSON envelope.
    @discardableResult
    private static func call(_ raw: UnsafeMutablePointer<CChar>?) throws -> Any? {
        guard let raw else { throw NodeError(message: "tsnet returned NULL") }
        defer { MinisTsFreeString(raw) }
        let text = String(cString: raw)
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NodeError(message: "tsnet returned invalid JSON")
        }
        if obj["ok"] as? Bool == true { return obj["result"] }
        throw NodeError(message: obj["error"] as? String ?? "tsnet call failed")
    }

    /// Starts the node. `authKey` nil/empty = interactive login (the status
    /// then carries `authURL`). Never logs the key.
    func start(authKey: String?, hostname: String) throws {
        let dir = try Self.prepareStateDirectory()
        startPathMonitor()
        do {
            // [FEAT-261108-01] The coordination server for this start: ""
            // (the default) = Tailscale's own, exactly as before the setting.
            // Read on every start; a running node keeps the one it started
            // with (NetworkHub.setControlServer restarts it on a change).
            let control = NetworkSettings.load().controlURL
            _ = try Self.withCStrings([control]) { try Self.call(MinisTsSetControlURL($0[0])) }
            // Idempotent: a running node returns at once. The Go side logs a
            // real start ("[Net][TS] started in Nms") or its failure.
            _ = try Self.withCStrings([authKey ?? "", hostname, dir.path]) { try Self.call(MinisTsStart($0[0], $0[1], $0[2])) }
            // Tailscale accepts peers' subnet routes by default; ours is off
            // until the user turns it on (a peer advertising the user's own
            // LAN would otherwise pull it into the tailnet).
            try setAcceptRoutes(Self.acceptRoutesSetting)
        } catch {
            logger.error("[Net][TS] start FAILED: \(error.localizedDescription)")
            throw error
        }
    }

    /// Settings: accept subnet routes advertised by peers (default off).
    /// Source of truth is Settings > Network (NetworkSettings).
    static var acceptRoutesSetting: Bool { NetworkSettings.load().acceptRoutes }

    /// Applies the subnet-route setting to the running node.
    /// Applied only when the value changes (each apply() calls this); the Go
    /// side logs the change. Forgotten when the node stops.
    func setAcceptRoutes(_ on: Bool) throws {
        lock.lock(); let same = appliedAcceptRoutes == on; lock.unlock()
        guard !same else { return }
        try Self.call(MinisTsSetAcceptRoutes(on ? 1 : 0))
        lock.lock(); appliedAcceptRoutes = on; lock.unlock()
    }

    /// Uses the peer with Tailscale IP `ip` as exit node ("" = none).
    func setExitNode(_ ip: String) throws {
        lock.lock(); let same = appliedExitNode == ip; lock.unlock()
        guard !same else { return }
        _ = try Self.withCStrings([ip]) { try Self.call(MinisTsSetExitNode($0[0])) }
        lock.lock(); appliedExitNode = ip; lock.unlock()
    }

    private var appliedAcceptRoutes: Bool?
    private var appliedExitNode: String?

    private func forgetAppliedPrefs() {
        lock.lock(); appliedAcceptRoutes = nil; appliedExitNode = nil; lock.unlock()
    }

    // MARK: - Local SOCKS5 entry (nethub)

    /// Applies the routing configuration and makes sure the entry listens.
    /// The JSON carries proxy passwords and is never logged.
    /// `httpPort` is the entry's HTTP proxy front, nil when it could not listen.
    func configureEntry(_ config: [String: Any]) throws -> (port: Int, password: String, httpPort: Int?) {
        let data = try JSONSerialization.data(withJSONObject: config)
        let json = String(decoding: data, as: UTF8.self)
        let r = try Self.withCStrings([json]) { try Self.call(MinisNetConfigure($0[0])) } as? [String: Any]
        guard let port = (r?["port"] as? NSNumber)?.intValue, let password = r?["password"] as? String, port > 0 else {
            throw NodeError(message: "local entry did not report its port")
        }
        let httpPort = (r?["httpPort"] as? NSNumber)?.intValue
        return (port, password, (httpPort ?? 0) > 0 ? httpPort : nil)
    }

    func stopEntry() throws { try Self.call(MinisNetStop()) }

    /// Debug fault injection: stops only the entry's HTTP front.
    func stopHTTPFront() throws { try Self.call(MinisNetStopHTTP()) }

    /// {alive, addr, active, connections, failures, goroutines, heapMB}
    func entryHealth() throws -> [String: Any] {
        (try Self.call(MinisNetHealth()) as? [String: Any]) ?? [:]
    }

    /// Go-side diagnose: {checks: [{name, status, detail, ms}], runtime: {...}}.
    func diagnose(timeoutMs: Int32 = 8000) throws -> [String: Any] {
        (try Self.call(MinisNetDiagnose(timeoutMs)) as? [String: Any]) ?? [:]
    }

    /// {listening, addr, connections, failures}
    func entryStatus() throws -> [String: Any] {
        (try Self.call(MinisNetStatus()) as? [String: Any]) ?? [:]
    }

    /// Where a connection from `tag` to `host` would go: {kind, route}.
    func decide(tag: String, host: String) throws -> [String: Any] {
        (try Self.withCStrings([tag, host]) { try Self.call(MinisNetDecide($0[0], $0[1])) } as? [String: Any]) ?? [:]
    }

    /// [FEAT-261020-07] What iSH's transparent forwarding hooks for `tag`
    /// (nethub.HookRoutes): {route, tailnet, everything, hook, exempt, self}.
    /// `localNetworks`: the device's current networks as CIDRs (exempt).
    func hookRoutes(tag: String, localNetworks: [String]) throws -> [String: Any] {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: localNetworks), as: UTF8.self)
        return (try Self.withCStrings([tag, json]) { try Self.call(MinisNetHookRoutes($0[0], $0[1])) } as? [String: Any]) ?? [:]
    }

    /// [T-xnet-stage2] hookRoutes plus "udpHook", "resolvers" and
    /// "dnsIntercept", given the shell's nameservers.
    func hookRoutes(tag: String, localNetworks: [String], resolvers: [String]) throws -> [String: Any] {
        let local = String(decoding: try JSONSerialization.data(withJSONObject: localNetworks), as: UTF8.self)
        let dns = String(decoding: try JSONSerialization.data(withJSONObject: resolvers), as: UTF8.self)
        return (try Self.withCStrings([tag, local, dns]) { try Self.call(MinisNetHookRoutes2($0[0], $0[1], $0[2])) } as? [String: Any]) ?? [:]
    }

    /// [T-xnet-stage2] The shell's UDP and DNS paths, checked from the app:
    /// {"udp":{"ms"|"error"},"dns":[{name,via,rule,rcode,answers,ms,error}]}.
    func shellProbe(resolver: String, names: [String], timeoutMs: Int32 = 5000) throws -> [String: Any] {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: names), as: UTF8.self)
        return (try Self.withCStrings([resolver, json]) { try Self.call(MinisNetShellProbe($0[0], $0[1], timeoutMs)) } as? [String: Any]) ?? [:]
    }

    /// Dials `address` for `tag` exactly as an entry client would be routed:
    /// {kind, route, ms}.
    func probe(tag: String, address: String, timeoutMs: Int32 = 8000) throws -> [String: Any] {
        (try Self.withCStrings([tag, address]) { try Self.call(MinisNetProbe($0[0], $0[1], timeoutMs)) } as? [String: Any]) ?? [:]
    }

    /// Connects through one upstream proxy to `target`; milliseconds.
    func testUpstream(_ upstream: [String: Any], target: String, timeoutMs: Int32 = 8000) throws -> Int {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: upstream), as: UTF8.self)
        let r = try Self.withCStrings([json, target]) { try Self.call(MinisNetTestUpstream($0[0], $0[1], timeoutMs)) } as? [String: Any]
        return (r?["ms"] as? NSNumber)?.intValue ?? -1
    }

    func stop() throws {
        forgetAppliedPrefs()
        try Self.call(MinisTsStop())   // the Go side logs "[Net][TS] stopped" when it was running
    }

    func logout() throws {
        forgetAppliedPrefs()
        try Self.call(MinisTsLogout())
        logger.info("[Net][TS] logged out")
    }

    /// Node status: running, backendState, authURL, tailscaleIPs, dnsName,
    /// tailnet, magicDNSSuffix, peers[], socks, error.
    func status() throws -> [String: Any] {
        (try Self.call(MinisTsStatus()) as? [String: Any]) ?? [:]
    }

    /// Prefixes reachable through the tailnet now (peers, accepted subnet
    /// routes, 0.0.0.0/0 while an exit node is used) and the MagicDNS suffix.
    func routes() throws -> [String: Any] {
        (try Self.call(MinisTsRoutes()) as? [String: Any]) ?? [:]
    }

    /// Dials `address` ("host:port") through the tailnet; returns milliseconds.
    func dialTest(address: String, timeoutMs: Int32 = 8000) throws -> Int {
        let r = try Self.withCStrings([address]) { try Self.call(MinisTsDialTest($0[0], timeoutMs)) } as? [String: Any]
        return (r?["ms"] as? NSNumber)?.intValue ?? -1
    }

    // MARK: - Default route

    /// Tailscale's network monitor on Darwin prefers the interface the OS
    /// reports over its own routing-table guess (netmon.UpdateLastKnown-
    /// DefaultRouteInterface); without it a Wi-Fi <-> cellular switch is
    /// noticed late.
    private func startPathMonitor() {
        lock.lock(); defer { lock.unlock() }
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self, path.status == .satisfied,
                  let iface = path.availableInterfaces.first(where: { $0.type != .loopback && $0.type != .other })
            else { return }
            self.lock.lock()
            let changed = self.lastDefaultInterface != iface.name
            self.lastDefaultInterface = iface.name
            self.lock.unlock()
            guard changed else { return }
            Self.withCStrings([iface.name]) { MinisTsSetDefaultRouteInterface($0[0]) }
            logger.info("[Net][TS] default interface → \(iface.name) (\(iface.type))")
        }
        monitor.start(queue: monitorQueue)
        pathMonitor = monitor
    }
}
