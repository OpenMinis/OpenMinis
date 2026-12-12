import Foundation
import WebKit
import Network

private let logger = AppLogger(category: "Network")

// BEGIN tailscale-status (Foundation only; compiled by MinisTests/Standalone/TailnetGateTests.swift)
/// One Tailscale peer as shown in Settings.
struct TailscalePeer: Identifiable, Hashable {
    var id: String { dnsName.isEmpty ? hostName + (ips.first ?? "") : dnsName }
    let hostName: String
    let dnsName: String
    let os: String
    let ips: [String]
    let online: Bool
    let exitNodeOption: Bool
    let exitNode: Bool

    /// MagicDNS short name, else the host name.
    var displayName: String {
        let label = dnsName.split(separator: ".").first.map(String.init) ?? ""
        return label.isEmpty ? hostName : label
    }
}

/// Parsed MinisTsStatus.
struct TailscaleStatus: Equatable {
    var running = false
    var backendState = ""
    var authURL: String?
    var ips: [String] = []
    var dnsName = ""
    var tailnet = ""
    var peers: [TailscalePeer] = []
    var error: String?

    var isLoggedIn: Bool { backendState == "Running" }
    var needsLogin: Bool { backendState == "NeedsLogin" }

    /// [FIX-261019-29] Whether tailnet destinations can be reached through
    /// the node, now or once it finishes starting. False when the node is not
    /// running or sits in a state that reaches no peer at all (never logged
    /// in, waiting for admin approval, stopped). Only then does traffic whose
    /// route is direct skip the local entry; transient states keep it so a
    /// logged-in node is not bypassed while it reconnects.
    var tailnetUsable: Bool {
        running && !["NeedsLogin", "NeedsMachineAuth", "Stopped"].contains(backendState)
    }

    init() {}

    init(json: [String: Any]) {
        running = json["running"] as? Bool ?? false
        backendState = json["backendState"] as? String ?? ""
        authURL = (json["authURL"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        ips = json["tailscaleIPs"] as? [String] ?? []
        dnsName = (json["dnsName"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "."))
        tailnet = json["tailnet"] as? String ?? ""
        error = json["error"] as? String
        peers = (json["peers"] as? [[String: Any]] ?? []).map { p in
            TailscalePeer(hostName: p["hostName"] as? String ?? "",
                          dnsName: (p["dnsName"] as? String ?? "").trimmingCharacters(in: CharacterSet(charactersIn: ".")),
                          os: p["os"] as? String ?? "",
                          ips: p["tailscaleIPs"] as? [String] ?? [],
                          online: p["online"] as? Bool ?? false,
                          exitNodeOption: p["exitNodeOption"] as? Bool ?? false,
                          exitNode: p["exitNode"] as? Bool ?? false)
        }.sorted { ($0.online ? 0 : 1, $0.displayName.lowercased()) < ($1.online ? 0 : 1, $1.displayName.lowercased()) }
    }
}

// END tailscale-status

/// Settings > Network at runtime: applies the settings to the embedded
/// Tailscale node and the local SOCKS5 entry (both in Go, see
/// deps/rclone-mobile/{tsnet,nethub}), and hands clients their endpoint.
///
/// Failure policy: if the entry is not listening, `endpoint(for:)` returns
/// nil and every client goes direct. A broken network setting must never
/// take the app's requests down with it.
@MainActor
final class NetworkHub: ObservableObject {
    static let shared = NetworkHub()

    @Published private(set) var settings = NetworkSettings.load()
    @Published private(set) var tailscale = TailscaleStatus() {
        didSet {
            // [FEAT-261020-07] Peers, subnet routes or the exit node may have
            // changed what the shell's transparent forwarding must hook.
            if oldValue != tailscale { ShellTransparentNet.shared.syncSoon(reason: "tailscale status") }
            guard oldValue.tailnetUsable != tailscale.tailnetUsable else { return }
            logger.info("[Net][TS] tailnet \(tailscale.tailnetUsable ? "reachable" : "NOT reachable") (state=\(tailscale.backendState.isEmpty ? "-" : tailscale.backendState) running=\(tailscale.running)) → direct-routed traffic \(tailscale.tailnetUsable ? "goes through the local entry again" : "no longer goes through the local entry")")
            publishRuntime()
        }
    }
    @Published private(set) var entryPort: Int?
    /// [FEAT-261020-04] The entry's HTTP proxy front (iSH HTTP(S)_PROXY).
    @Published private(set) var entryHTTPPort: Int?
    @Published private(set) var lastError: String?
    @Published private(set) var isApplying = false

    private var entryPassword = ""
    private var pollTimer: Timer?
    private var pendingProtectedData = false
    private var applyGeneration = 0

    private init() {
        // [FIX-261019-19] `settings` is a UserDefaults value: read before the
        // first unlock after a reboot it comes back as the defaults (no
        // routing, no proxies), and the next update{} saved those over the
        // user's setup. Read it again once it can be read.
        if !ProtectedDataGate.isAvailable {
            ProtectedDataGate.whenAvailable("network settings") { [weak self] in
                guard let self else { return }
                let stored = NetworkSettings.load()
                guard stored != self.settings else { return }
                logger.info("[Net] settings read again after the unlock")
                self.settings = stored
                if stored.wantsNode || stored.needsEntry || self.entryPort != nil { self.apply() }
            }
        }
    }

    // MARK: - Lifecycle

    /// Called once at launch. Does nothing at all unless the user turned
    /// something on (the unconfigured app is exactly the app before the
    /// Network module).
    func bootstrap() {
        guard settings.wantsNode || settings.needsEntry else { return }
        apply()
    }

    func update(_ change: (inout NetworkSettings) -> Void) {
        guard ProtectedDataGate.isAvailable else {
            logger.error("[Net] update refused: the stored settings cannot be read before the first unlock, saving now would replace them")
            return
        }
        var s = settings
        change(&s)
        guard s != settings else { return }
        let restartNode = s.hostname != settings.hostname && s.wantsNode && settings.wantsNode
        let discoveryTurnedOff = settings.bonjourEnabled && !s.bonjourEnabled
        if s.routingEnabled != settings.routingEnabled {
            logger.warning(s.routingEnabled
                ? "[Net] routing re-enabled by the user"
                : "[Net] routing DISABLED by the user (emergency direct): node and entry stop; sessions, shell, browser and backup go back to direct")
        }
        settings = s
        s.save()
        if discoveryTurnedOff {
            logger.warning("[Net] local discovery (minis-bonjour) turned OFF by the user")
            PeerBridge.shared.closeAll(reason: "local discovery turned off")
        }
        apply(restartNode: restartNode)
    }

    /// Master switch (also debug.net.killSwitch).
    func setRoutingEnabled(_ on: Bool) { update { $0.routingEnabled = on } }

    /// Re-applies everything; cheap when nothing changed (all calls are idempotent).
    ///
    /// The local entry (proxies, routes) never waits for anything. Only the
    /// Tailscale node waits for the device to be unlocked, because its state
    /// file is NSFileProtectionComplete; until then tailnet destinations just
    /// follow their route and everything else is unaffected.
    func apply(restartNode: Bool = false, authKey: String? = nil) {
        applyGeneration += 1
        let generation = applyGeneration
        let s = settings
        let wantNode = s.wantsNode
        let nodeDeferred = wantNode && !AppLifecycle.isProtectedDataAvailable
        if nodeDeferred { waitForProtectedData() }
        let wantEntry = s.needsEntry
        let config = routingConfig(for: s)
        isApplying = true
        Task.detached(priority: .userInitiated) {
            var failure: String?
            var port: Int?
            var httpPort: Int?
            var password = ""
            let node = TailscaleNode.shared
            if wantNode && !nodeDeferred {
                do {
                    if restartNode || authKey != nil { try? node.stop() }
                    try node.start(authKey: authKey, hostname: Self.hostname(for: s))
                    try node.setAcceptRoutes(s.acceptRoutes)
                    try? node.setExitNode(s.exitNodeIP ?? "")
                } catch {
                    failure = "Tailscale: " + error.localizedDescription
                }
            } else if !wantNode {
                try? node.stop()
            }
            if wantEntry {
                do {
                    let r = try node.configureEntry(config)
                    port = r.port
                    password = r.password
                    httpPort = r.httpPort
                } catch {
                    // Entry down = every client stays direct (see NetworkRuntime).
                    failure = (failure.map { $0 + "; " } ?? "") + "local entry: " + error.localizedDescription
                    logger.error("[Net][Entry] could not start: \(error.localizedDescription) — all clients stay direct")
                }
            } else {
                try? node.stopEntry()
            }
            let status = (try? node.status()).map(TailscaleStatus.init(json:)) ?? TailscaleStatus()
            let (finalPort, finalHTTPPort, finalPassword, finalFailure) = (port, httpPort, password, failure)
            await MainActor.run {
                guard generation == self.applyGeneration else { return }
                self.entryPort = finalPort
                self.entryHTTPPort = finalPort == nil ? nil : finalHTTPPort
                self.entryPassword = finalPassword
                self.lastError = finalFailure
                self.tailscale = status
                self.isApplying = false
                self.publishRuntime()
                self.updateHealthMonitoring()
                // A just-started node reports NoState before it knows whether
                // it is logged in; look again so a logged-out node stops
                // pulling direct traffic through the entry within seconds.
                if wantNode && !nodeDeferred {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { NetworkHub.shared.refreshStatus() }
                }
                if let finalFailure { logger.error("[Net] apply failed: \(finalFailure)") }
                logger.info("[Net] applied routing=\(s.routingEnabled ? "on" : "OFF") tailscale=\(wantNode ? (nodeDeferred ? "waiting-unlock" : "on") : "off") entry=\(finalPort.map(String.init) ?? "off") default=\(s.defaultRoute) proxies=\(s.proxies.count) providerRoutes=\(s.providerRoutes.count)")
            }
        }
    }

    private func waitForProtectedData() {
        guard !pendingProtectedData else { return }
        pendingProtectedData = true
        logger.info("[Net][TS] waiting for the device to be unlocked before starting (state file is NSFileProtectionComplete); proxies and direct traffic are unaffected")
        NotificationCenter.default.addObserver(forName: AppLifecycle.protectedDataDidBecomeAvailable,
                                               object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.pendingProtectedData else { return }
                self.pendingProtectedData = false
                self.apply()
            }
        }
    }

    // MARK: - Entry health

    /// [T-net-hardening] The entry lives in this process, but iOS can reclaim
    /// a suspended app's listening socket. Checked when the app becomes
    /// active and every 30 s while it is; a dead entry is restarted (new
    /// port, new generation, so every routed session is rebuilt). Until then
    /// clients get "connection refused" on loopback, which fails fast.
    private var healthTimer: Timer?
    private var healthObservers: [NSObjectProtocol] = []
    @Published private(set) var lastHealth: [String: Any] = [:]

    private func updateHealthMonitoring() {
        let wanted = entryPort != nil
        if wanted && healthObservers.isEmpty {
            let nc = NotificationCenter.default
            healthObservers.append(nc.addObserver(forName: AppLifecycle.didBecomeActive, object: nil, queue: .main) { _ in
                Task { @MainActor in NetworkHub.shared.checkHealth(reason: "foreground", probe: true) ; NetworkHub.shared.startHealthTimer() }
            })
            healthObservers.append(nc.addObserver(forName: AppLifecycle.willResignActive, object: nil, queue: .main) { _ in
                Task { @MainActor in NetworkHub.shared.healthTimer?.invalidate(); NetworkHub.shared.healthTimer = nil }
            })
            startHealthTimer()
        } else if !wanted {
            healthTimer?.invalidate()
            healthTimer = nil
            healthObservers.forEach { NotificationCenter.default.removeObserver($0) }
            healthObservers = []
        }
    }

    private func startHealthTimer() {
        guard healthTimer == nil, entryPort != nil else { return }
        healthTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { @MainActor in NetworkHub.shared.checkHealth(reason: "periodic") }
        }
    }

    /// `probe`: also connect to the entry. [FIX-261019-29] When iOS reclaims
    /// the listener of a suspended app, Go's Accept may never return an
    /// error, so "alive" stays true while every loopback connect is refused
    /// (seen 10-19: all providers failed with -1004 and nothing was logged).
    /// Only on foreground: that is when a reclaim can have happened, and each
    /// probe costs the entry one rate-limited "handshake error" line.
    func checkHealth(reason: String, probe: Bool = false) {
        if settings.wantsNode { refreshStatus() }
        ShellTransparentNet.shared.sync(reason: "health check (\(reason))")
        guard let port = entryPort else { return }
        let httpPort = entryHTTPPort
        Task.detached {
            var h = (try? TailscaleNode.shared.entryHealth()) ?? [:]
            var alive = h["alive"] as? Bool ?? false
            if alive && probe && !Self.entryAnswers(port: port) {
                alive = false
                h["alive"] = false
                h["probe"] = "refused"
                logger.error("[Net][Entry] health check (\(reason)): Go reports the entry alive but 127.0.0.1:\(port) does not answer a SOCKS greeting — listener reclaimed while suspended")
                try? TailscaleNode.shared.stopEntry()
            }
            // [FEAT-261020-04] The HTTP front can be reclaimed on its own.
            // Gone from Go's view: apply() reopens it. Still "listening" but
            // refusing: stop the entry first, so the restart opens a new one.
            if alive, let httpPort {
                if (h["httpAddr"] as? String ?? "").isEmpty {
                    alive = false
                    h["probe"] = "http front gone"
                    logger.error("[Net][Entry] health check (\(reason)): the http front on 127.0.0.1:\(httpPort) stopped listening - restarting it; the shell's wget / apk / pip fail until then")
                } else if probe && !Self.httpFrontAnswers(port: httpPort) {
                    alive = false
                    h["probe"] = "http refused"
                    logger.error("[Net][Entry] health check (\(reason)): Go reports the http front alive but 127.0.0.1:\(httpPort) does not answer - listener reclaimed while suspended")
                    try? TailscaleNode.shared.stopEntry()
                }
                h["alive"] = alive
            }
            let (result, isAlive) = (h, alive)
            await MainActor.run {
                self.lastHealth = result
                guard !isAlive, self.entryPort == port else { return }
                logger.error("[Net][Entry] health check (\(reason)): local entry is DEAD — restarting it; routed clients fail fast (loopback refused) until then")
                self.apply()
            }
        }
    }

    /// Sends a SOCKS5 greeting (username/password method) to the entry and
    /// expects its method choice back. Loopback, so it answers at once or not
    /// at all; the 1 s timeouts only bound a wedged peer.
    nonisolated private static func entryAnswers(port: Int) -> Bool {
        loopbackAnswers(port: port, send: [0x05, 0x01, 0x02]) { $0.count == 2 && $0[0] == 0x05 }
    }

    /// Sends a CONNECT without credentials to the HTTP front and expects an
    /// HTTP status line back (407). No password is sent, so none can leak.
    nonisolated private static func httpFrontAnswers(port: Int) -> Bool {
        let request = Array("CONNECT 127.0.0.1:9 HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n".utf8)
        return loopbackAnswers(port: port, send: request) { $0.starts(with: Array("HTTP/".utf8)) }
    }

    nonisolated private static func loopbackAnswers(port: Int, send: [UInt8], expect: ([UInt8]) -> Bool) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return true }   // cannot tell: do not restart on our own failure
        defer { close(fd) }
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return false }
        guard write(fd, send, send.count) == send.count else { return false }
        var reply = [UInt8](repeating: 0, count: 16)
        let n = read(fd, &reply, reply.count)
        return n > 0 && expect(Array(reply.prefix(n)))
    }

    nonisolated private static func hostname(for s: NetworkSettings) -> String {
        let raw = s.hostname.isEmpty ? "minis-" + UIDeviceModelName.current : s.hostname
        let allowed = raw.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
        let name = String(allowed).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return name.isEmpty ? "minis" : String(name.prefix(63))
    }

    /// The JSON the Go routing core reads (nethub.Config). Proxy passwords
    /// come from the Keychain here and are never logged.
    private func routingConfig(for s: NetworkSettings) -> [String: Any] {
        let tags = s.tagRoutes
        let upstreams: [[String: Any]] = s.proxies.map { p in
            ["id": p.id, "name": p.displayName, "type": p.kind.rawValue, "host": p.host, "port": p.port,
             "username": p.username, "password": NetworkKeychain.password(for: p.id), "bypass": p.bypass]
        }
        return ["defaultRoute": s.defaultRoute, "tags": tags, "upstreams": upstreams, "tailscale": s.wantsNode,
                "exitNodeDNS": s.exitNodeDNS]
    }

    /// Publishes what URLSession builders read (NetworkRuntime). Called after
    /// every apply: a new generation makes cached sessions rebuild.
    private func publishRuntime() {
        let s = settings
        // [FIX-261019-29] A node that cannot reach the tailnet (e.g. never
        // logged in) must not pull direct traffic through the entry.
        NetworkRuntime.shared.publish(.init(port: entryPort, password: entryPassword, httpPort: entryHTTPPort,
                                            tailscaleEnabled: s.wantsNode && tailscale.tailnetUsable,
                                            defaultRoute: s.defaultRoute, tagRoutes: s.tagRoutes))
        applyBrowserProxy()
        ShellTransparentNet.shared.setExitNodePrivacy(failClosed: s.exitNodeFailClosed, dns: s.exitNodeDNS)
        ShellTransparentNet.shared.sync(reason: "runtime gen=\(NetworkRuntime.shared.snapshot.generation)")
        Task.detached { RcloneBridge.applyNetworkProxyIfInitialised() }
    }

    /// [T-net-ios-phase3] The "Browser" scope: the in-app browser (BrowserUse)
    /// and web previews share WKWebsiteDataStore.default(); its
    /// proxyConfigurations (iOS 17+) points them at the local entry, or is
    /// cleared when the route is direct / the entry is down. iOS 16: direct.
    private var lastBrowserState = ""
    private var lastBrowserKey = ""

    private func logBrowser(_ state: String) {
        guard state != lastBrowserState else { return }
        lastBrowserState = state
        logger.info("[Net][Browser] \(state)")
    }

    private func applyBrowserProxy() {
        guard #available(iOS 17.0, *) else {
            if NetworkRuntime.shared.snapshot.endpoint(for: NetworkScope.browser.tag) != nil {
                logBrowser("iOS < 17: WebKit proxy unavailable → browser stays direct")
            }
            return
        }
        let store = WKWebsiteDataStore.default()
        guard let ep = NetworkRuntime.shared.snapshot.endpoint(for: NetworkScope.browser.tag),
              let port = NWEndpoint.Port(rawValue: UInt16(ep.port)) else {
            if !store.proxyConfigurations.isEmpty {
                store.proxyConfigurations = []
            }
            lastBrowserKey = ""
            if lastBrowserState != "" {
                logBrowser("WKWebsiteDataStore.default → direct (no proxy)")
            }
            return
        }
        // Rewrite the WebKit proxy only when it really changes: setting it
        // again on every apply could disturb pages that are loading.
        let key = "\(ep.port)|\(ep.password)"
        if key != lastBrowserKey || store.proxyConfigurations.isEmpty {
            let proxy = ProxyConfiguration(socksv5Proxy: .hostPort(host: NWEndpoint.Host(ep.host), port: port))
            proxy.applyCredential(username: ep.tag, password: ep.password)
            store.proxyConfigurations = [proxy]
            lastBrowserKey = key
        }
        logBrowser("WKWebsiteDataStore.default → local entry 127.0.0.1:\(ep.port) tag=browser route=\(NetworkRuntime.shared.snapshot.route(for: ep.tag).raw)")
    }

    /// Route of one provider instance (Provider detail page).
    func providerRoute(_ instanceId: String) -> NetworkRoute { settings.route(forProvider: instanceId) }

    func setProviderRoute(_ route: NetworkRoute, for instanceId: String) {
        update { s in
            if route == .followDefault { s.providerRoutes.removeValue(forKey: instanceId) }
            else { s.providerRoutes[instanceId] = route.raw }
        }
    }

    // MARK: - Clients

    /// Where a client of `tag` should send its connections; nil = go direct
    /// (entry not listening, or the route is plain direct anyway).
    func endpoint(for tag: String) -> SocksEndpoint? {
        guard let port = entryPort, !entryPassword.isEmpty else { return nil }
        return SocksEndpoint(port: port, tag: tag, password: entryPassword)
    }

    func endpoint(for scope: NetworkScope) -> SocksEndpoint? {
        NetworkRuntime.shared.snapshot.endpoint(for: scope.tag)
    }

    // MARK: - Tailscale actions

    func refreshStatus() {
        Task.detached {
            let st = (try? TailscaleNode.shared.status()).map(TailscaleStatus.init(json:)) ?? TailscaleStatus()
            await MainActor.run { self.tailscale = st }
        }
    }

    /// Polls the node every 2 s while a screen needs live status.
    func startPolling() {
        guard pollTimer == nil else { return }
        refreshStatus()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in NetworkHub.shared.refreshStatus() }
        }
    }

    func stopPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    /// Starts the node with an auth key (used once; tsnet keeps the login).
    func login(authKey: String) {
        apply(restartNode: true, authKey: authKey.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Signs out; the node stays enabled and waits for a new login.
    func logout() {
        Task.detached {
            try? TailscaleNode.shared.logout()
            await MainActor.run { self.apply() }
        }
    }

    /// [FEAT-261108-01] Switches the Tailscale coordination server ("" =
    /// Tailscale's own). The node's identity belongs to one server, so a real
    /// change signs out, deletes the node's state and restarts it against the
    /// new server, which then needs a new login (browser or auth key). A
    /// value equal to the current one (after normalizing) changes nothing.
    /// Returns false when nothing changed.
    @discardableResult
    func setControlServer(_ raw: String) throws -> Bool {
        let normalized: String
        switch TailscaleControlServer.normalize(raw) {
        case .success(let v): normalized = v
        case .failure(let p): throw ControlServerError(problem: p)
        }
        guard normalized != settings.controlURL else { return false }
        logger.info("[Net][TS] control server → \(normalized.isEmpty ? "Tailscale (default)" : normalized); signing out and clearing the node state")
        Task.detached {
            // Old server's identity first: sign out, stop, forget the state.
            try? TailscaleNode.shared.logout()
            try? TailscaleNode.shared.stop()
            try? FileManager.default.removeItem(at: TailscaleNode.stateDirectory)
            await MainActor.run {
                self.update { $0.controlURL = normalized; $0.exitNodeIP = nil }
                self.apply(restartNode: true)
            }
        }
        return true
    }

    struct ControlServerError: LocalizedError {
        let problem: TailscaleControlServer.Problem
        var errorDescription: String? {
            switch problem {
            case .invalid: return AppLocalized("Not a valid address. Example: https://headscale.example.com")
            case .notHTTPS: return AppLocalized("The control server must use https://")
            case .extraParts: return AppLocalized("The address must not contain a user name, password, query or fragment.")
            }
        }
    }

    /// Signs out and deletes the node's state (a new device identity next time).
    func clearTailscale() {
        update { $0.tailscaleEnabled = false; $0.exitNodeIP = nil }
        Task.detached {
            try? TailscaleNode.shared.logout()
            try? FileManager.default.removeItem(at: TailscaleNode.stateDirectory)
            await MainActor.run { self.refreshStatus() }
        }
    }

    // MARK: - Proxies

    func saveProxy(_ proxy: ProxyServer, password: String?) {
        if let password { NetworkKeychain.setPassword(password, for: proxy.id) }
        update { s in
            if let i = s.proxies.firstIndex(where: { $0.id == proxy.id }) { s.proxies[i] = proxy }
            else { s.proxies.append(proxy) }
        }
        if password != nil { apply() }   // the password is not part of settings equality
    }

    func deleteProxy(_ id: String) {
        NetworkKeychain.remove(for: id)
        update { s in
            s.proxies.removeAll { $0.id == id }
            // Routes that named it fall back to direct (the Go core would too).
            if s.defaultRoute == "proxy:\(id)" { s.defaultRoute = "direct" }
            for (k, v) in s.scopes where v == "proxy:\(id)" { s.scopes[k] = "default" }
        }
    }

    /// [FIX-261019-30] Keeps the proxy but sends everything routed through it
    /// direct: the default route, scopes and provider overrides that named it.
    func stopUsingProxy(_ id: String) {
        let route = "proxy:\(id)"
        update { s in
            if s.defaultRoute == route { s.defaultRoute = "direct" }
            for (k, v) in s.scopes where v == route { s.scopes[k] = "default" }
            for (k, v) in s.providerRoutes where v == route { s.providerRoutes.removeValue(forKey: k) }
        }
        logger.warning("[Net] stopped using proxy \(id.prefix(8)) - its routes now connect directly")
    }

    /// Connects through `proxy` to a well-known host; returns milliseconds.
    nonisolated func testProxy(_ proxy: ProxyServer, password: String) async throws -> Int {
        let json: [String: Any] = ["id": proxy.id, "type": proxy.kind.rawValue, "host": proxy.host,
                                   "port": proxy.port, "username": proxy.username, "password": password]
        return try await Task.detached { try TailscaleNode.shared.testUpstream(json, target: "www.apple.com:443") }.value
    }
}

/// "iphone" / "ipad" / "mac" for default node names.
enum UIDeviceModelName {
    nonisolated static var current: String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { buf in
            String(decoding: buf.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        if machine.hasPrefix("iPad") { return "ipad" }
        if machine.hasPrefix("iPhone") { return "iphone" }
        return DeviceInfo.isNativeMac ? "mac" : "ios"
    }
}
