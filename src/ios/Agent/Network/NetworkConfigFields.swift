import Foundation

// [FEAT-261019-01] minis-config for Settings > Network.
//
// Everything the Network Routing, Tailscale and Proxies pages show can be read,
// and everything they let the user change can be set, from the command line:
//
//   network.routingEnabled            master switch
//   network.bonjourEnabled            Local Discovery (minis-bonjour) on/off
//   network.defaultRoute              direct | tailscale | proxy:<id or name>
//   network.routes.<scope>            shell / browser / mcp / backup, + default
//   network.tailscale.enabled|hostname|acceptRoutes|exitNode
//   network.tailscale.controlURL      "" = Tailscale; https self-hosted (Headscale)
//   network.tailscale.loggedIn        false = Sign Out
//   network.tailscale.authKey         write-only: Log In with Auth Key
//   network.tailscale.signOutAndClear write true: Sign Out and Clear
//   network.tailscale.status          read-only: state, login link, devices
//   network.status                    read-only: local entry and last error
//   proxies.<id>.*                    collection: add / remove / edit
//   providers.<id>.networkRoute       ProvidersCollection, uses NetworkConfigRoute
//
// Every write goes through NetworkHub, exactly like the settings pages, so it
// applies at once and the pages update live. Normalizers and validators run
// before the confirmation sheet and read the saved settings (NetworkSettings
// .load()) rather than the main-actor hub, because ConfigField's
// normalize/validate are not main-actor isolated.

extension ConfigRegistry {
    // BEGIN registerNetworkRouting
    @MainActor
    static func registerNetworkRouting(into r: ConfigRegistry) {
        r.register(ClosureField(
            path: "network.routingEnabled",
            displayName: "Network Routing",
            description: "Master switch of Settings › Network. false = everything connects directly, exactly as before the Network settings existed; Tailscale, proxies and routes are paused but kept. Takes effect at once.",
            valueSchema: .bool,
            risk: .sensitive, revertable: true,
            readable: ConfigReadable(.bool()),
            reader: { .bool(NetworkHub.shared.settings.routingEnabled) },
            writer: { v in
                guard case .bool(let on) = v else { throw ConfigError.typeMismatch(expected: "bool") }
                NetworkHub.shared.setRoutingEnabled(on)
            }
        ))
        r.register(ClosureField(
            path: "network.bonjourEnabled",
            displayName: "Local Discovery",
            description: "Whether minis-bonjour may browse, advertise and connect to Bonjour services nearby (Wi-Fi and AWDL). false = those commands fail with code disabled and open advertisements/forwards are closed at once. Default true; independent of network.routingEnabled.",
            valueSchema: .bool,
            risk: .sensitive, revertable: true,
            readable: ConfigReadable(.bool()),
            reader: { .bool(NetworkHub.shared.settings.bonjourEnabled) },
            writer: { v in
                guard case .bool(let on) = v else { throw ConfigError.typeMismatch(expected: "bool") }
                NetworkHub.shared.update { $0.bonjourEnabled = on }
            }
        ))
        r.register(ClosureField(
            path: "network.defaultRoute",
            displayName: "Default Route",
            description: "Route for every part of the app set to follow the default: direct, tailscale, or proxy:<id> (a proxy's name is accepted too, see `minis-config get proxies`). Addresses in the tailnet always go through Tailscale while it is on.",
            valueSchema: .string(maxLength: 128),
            risk: .sensitive, revertable: true,
            readable: ConfigReadable(.custom(NetworkConfigRoute.phrase)),
            reader: { .string(NetworkHub.shared.settings.defaultRoute) },
            writer: { v in
                guard case .string(let raw) = v else { throw ConfigError.typeMismatch(expected: "string") }
                NetworkHub.shared.update { $0.defaultRoute = raw }
            },
            normalizer: { try NetworkConfigRoute.normalize($0) },
            validator: { try NetworkConfigRoute.validate($0, allowFollow: false) }
        ))
        for scope in NetworkScope.allCases {
            r.register(ClosureField(
                path: "network.routes.\(scope.rawValue)",
                displayName: scope.configDisplayName,
                description: "Route for \(scope.configWhat): default (follow network.defaultRoute), direct, tailscale, or proxy:<id or name>.\(scope == .browser ? " The browser can use a route only on iOS 17 or later." : "")",
                valueSchema: .string(maxLength: 128),
                risk: .sensitive, revertable: true,
                readable: ConfigReadable(.custom(NetworkConfigRoute.phrase)),
                reader: { .string(NetworkHub.shared.settings.route(for: scope).raw) },
                writer: { v in
                    guard case .string(let raw) = v else { throw ConfigError.typeMismatch(expected: "string") }
                    NetworkHub.shared.update { $0.scopes[scope.rawValue] = raw }
                },
                normalizer: { try NetworkConfigRoute.normalize($0) },
                validator: { try NetworkConfigRoute.validate($0, allowFollow: true) }
            ))
        }
        r.register(ReadOnlyField(
            path: "network.status",
            displayName: "Network status",
            description: "Read-only: whether the local entry (the SOCKS5 endpoint clients use) is listening, its port, whether settings are being applied, and the last error shown on the Network pages.",
            valueSchema: .json,
            reader: {
                let hub = NetworkHub.shared
                var out: [String: ConfigValue] = [
                    "routingEnabled": .bool(hub.settings.routingEnabled),
                    "bonjourEnabled": .bool(hub.settings.bonjourEnabled),
                    "entryListening": .bool(hub.entryPort != nil),
                    "applying": .bool(hub.isApplying),
                    "lastError": hub.lastError.map { .string($0) } ?? .null,
                ]
                if let port = hub.entryPort { out["entryPort"] = .int(port) }
                return .object(out)
            }
        ))
        registerTailscale(into: r)
        r.register(ProxiesCollection())
    }
    // END registerNetworkRouting

    @MainActor
    private static func registerTailscale(into r: ConfigRegistry) {
        r.register(ClosureField(
            path: "network.tailscale.enabled",
            displayName: "Use Tailscale",
            description: "Run the built-in Tailscale node (inside Minis, no VPN profile). Needs network.routingEnabled. After turning it on, log in with network.tailscale.authKey or open the login link in network.tailscale.status.",
            valueSchema: .bool,
            risk: .sensitive, revertable: true,
            readable: ConfigReadable(.bool()),
            reader: { .bool(NetworkHub.shared.settings.tailscaleEnabled) },
            writer: { v in
                guard case .bool(let on) = v else { throw ConfigError.typeMismatch(expected: "bool") }
                NetworkHub.shared.update { $0.tailscaleEnabled = on }
            }
        ))
        r.register(ClosureField(
            path: "network.tailscale.hostname",
            displayName: "Device Name",
            description: "This device's name in the tailnet. Empty = automatic (derived from the device). Letters, digits and '-' only; changing it restarts the node.",
            valueSchema: .string(maxLength: 63, regex: "^[A-Za-z0-9-]*$"),
            risk: .normal, revertable: true,
            readable: ConfigReadable(.text(empty: "Automatic")),
            reader: { .string(NetworkHub.shared.settings.hostname) },
            writer: { v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                NetworkHub.shared.update { $0.hostname = s }
            },
            normalizer: { v in
                guard case .string(let s) = v else { return v }
                return .string(s.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        ))
        // [FEAT-261108-01] OpenMinis/OpenMinis#508: self-hosted control server.
        r.register(ClosureField(
            path: "network.tailscale.controlURL",
            displayName: "Control Server",
            description: "Coordination server the built-in Tailscale node logs in to. Empty (default) = Tailscale's own server. Set an https URL of a self-hosted server such as Headscale (e.g. https://headscale.example.com) to join its tailnet. Changing it signs out and deletes this device's Tailscale identity; log in again afterwards with network.tailscale.authKey (a pre-auth key from that server) or the login link in network.tailscale.status.",
            valueSchema: .string(maxLength: 512),
            risk: .destructive, revertable: true,
            readable: ConfigReadable(.text(empty: "Tailscale (default)")),
            reader: { .string(NetworkHub.shared.settings.controlURL) },
            writer: { v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                do {
                    try NetworkHub.shared.setControlServer(s)
                } catch let e as NetworkHub.ControlServerError {
                    throw ConfigError.invalidValue(e.errorDescription ?? "invalid control server URL")
                }
            },
            normalizer: { v in
                guard case .string(let s) = v else { return v }
                if case .success(let n) = TailscaleControlServer.normalize(s) { return .string(n) }
                return .string(s.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        ))
        r.register(ClosureField(
            path: "network.tailscale.acceptRoutes",
            displayName: "Use Subnet Routes",
            description: "Let addresses that other tailnet devices share (such as a home network) go through Tailscale.",
            valueSchema: .bool,
            risk: .normal, revertable: true,
            readable: ConfigReadable(.bool()),
            reader: { .bool(NetworkHub.shared.settings.acceptRoutes) },
            writer: { v in
                guard case .bool(let on) = v else { throw ConfigError.typeMismatch(expected: "bool") }
                NetworkHub.shared.update { $0.acceptRoutes = on }
            }
        ))
        r.register(ClosureField(
            path: "network.tailscale.exitNode",
            displayName: "Exit Node",
            description: "Tailnet device that internet traffic sent over Tailscale leaves through. Empty (or none) = no exit node. Accepts the device's Tailscale IPv4, name or MagicDNS name; it must offer itself as an exit node (exitNodeOption in network.tailscale.status). Stored as the IPv4.",
            valueSchema: .string(maxLength: 253),
            risk: .sensitive, revertable: true,
            readable: ConfigReadable(.custom(NetworkConfigTailscale.exitNodePhrase)),
            reader: { .string(NetworkHub.shared.settings.exitNodeIP ?? "") },
            writer: { v in
                guard case .string(let ip) = v else { throw ConfigError.typeMismatch(expected: "string") }
                NetworkHub.shared.update { $0.exitNodeIP = ip.isEmpty ? nil : ip }
            },
            normalizer: { try NetworkConfigTailscale.normalizeExitNode($0) },
            validator: { try NetworkConfigTailscale.validateExitNode($0) }
        ))
        // [T-xnet-stage2] Exit node privacy for the shell (both off by default).
        r.register(ClosureField(
            path: "network.tailscale.exitNodeDNS",
            displayName: "Exit Node DNS",
            description: "With an exit node in use, the shell's DNS lookups of non-tailnet names go through the exit node too. Off (default): they go to this device's own DNS server, as without Tailscale - that server sees the names looked up, but DNS that only works on this device (a VPN app's, a company's) keeps working. Tailnet names always resolve through Tailscale.",
            valueSchema: .bool,
            risk: .normal, revertable: true,
            readable: ConfigReadable(.bool()),
            reader: { .bool(NetworkHub.shared.settings.exitNodeDNS) },
            writer: { v in
                guard case .bool(let on) = v else { throw ConfigError.typeMismatch(expected: "bool") }
                NetworkHub.shared.update { $0.exitNodeDNS = on }
            }
        ))
        r.register(ClosureField(
            path: "network.tailscale.exitNodeFailClosed",
            displayName: "Block Shell Traffic When the Exit Node Is Unreachable",
            description: "With an exit node in use, a shell connection that the app's local network entry cannot take fails instead of going out directly. Off (default): it goes out directly, which shows the destination this device's own address. On: a stopped entry cuts the shell off until it is back.",
            valueSchema: .bool,
            risk: .normal, revertable: true,
            readable: ConfigReadable(.bool()),
            reader: { .bool(NetworkHub.shared.settings.exitNodeFailClosed) },
            writer: { v in
                guard case .bool(let on) = v else { throw ConfigError.typeMismatch(expected: "bool") }
                NetworkHub.shared.update { $0.exitNodeFailClosed = on }
            }
        ))
        r.register(ClosureField(
            path: "network.tailscale.loggedIn",
            displayName: "Tailscale login",
            description: "Whether the node is logged in to a tailnet. Set false to Sign Out (Tailscale stays on and waits for a new login; the device identity is kept). It cannot be set true: log in with network.tailscale.authKey, or have the user open the login link from network.tailscale.status.",
            valueSchema: .bool,
            risk: .sensitive, revertable: false,
            readable: ConfigReadable(.bool(on: "Logged in", off: "Signed out")),
            reader: { .bool(NetworkConfigTailscale.status().isLoggedIn) },
            writer: { v in
                guard case .bool(let on) = v else { throw ConfigError.typeMismatch(expected: "bool") }
                if !on { NetworkHub.shared.logout() }
            },
            validator: { v in
                guard case .bool(true) = v else { return }
                throw ConfigError.invalidValue("Log in with network.tailscale.authKey, or open the login link from network.tailscale.status")
            }
        ))
        r.register(WriteOnlySecretField(
            path: "network.tailscale.authKey",
            displayName: "Tailscale auth key",
            description: "Log In with Auth Key: write a tskey-auth-… key (or a `$$ENV_VAR` reference) to add this device to the tailnet. Used once and not stored; turns Tailscale on if it is off. Cannot be read back.",
            readDenyReason: "Tailscale auth keys are used once and never stored or exposed",
            writer: { v in
                guard case .string(let raw) = v else { throw ConfigError.typeMismatch(expected: "string") }
                let key = try ProvidersCollection.resolveSecret(raw.trimmingCharacters(in: .whitespacesAndNewlines))
                guard key.hasPrefix("tskey-") else {
                    throw ConfigError.invalidValue("A Tailscale auth key starts with tskey-")
                }
                let hub = NetworkHub.shared
                guard hub.settings.routingEnabled else {
                    throw ConfigError.invalidValue("Network routing is off; set network.routingEnabled true first")
                }
                hub.update { $0.tailscaleEnabled = true }
                hub.login(authKey: key)
            }
        ))
        r.register(ClosureField(
            path: "network.tailscale.signOutAndClear",
            displayName: "Sign Out and Clear",
            description: "Write true to sign out, turn Tailscale off and delete the device key: turning Tailscale on again adds this device as a new machine. Always reads false.",
            valueSchema: .bool,
            risk: .destructive, revertable: false,
            readable: ConfigReadable(.bool(on: "Sign out and delete the device key", off: "No change")),
            reader: { .bool(false) },
            writer: { v in
                guard case .bool(true) = v else { return }
                NetworkHub.shared.clearTailscale()
            }
        ))
        r.register(ReadOnlyField(
            path: "network.tailscale.status",
            displayName: "Tailscale status",
            description: "Read-only: state (off / starting / connecting / needsLogin / connected), loginURL (the browser login link while logged out - give it to the user to open), tailnet, this device's IPs and MagicDNS name, and devices[] (name, ips, os, online, exitNodeOption, exitNode).",
            valueSchema: .json,
            reader: { NetworkConfigTailscale.statusValue() }
        ))
    }
}

// MARK: - Routes

/// Route strings as minis-config reads and writes them: the raw NetworkRoute
/// values the settings store ("default", "direct", "tailscale", "proxy:<id>").
enum NetworkConfigRoute {
    /// Keywords are case-insensitive; a proxy is accepted as `proxy:<id>`,
    /// `proxy:<name>` or a bare id / name, and stored as `proxy:<id>`.
    /// Unknown text is passed on unchanged for `validate` to name.
    static func normalize(_ v: ConfigValue) throws -> ConfigValue {
        guard case .string(let input) = v else { throw ConfigError.typeMismatch(expected: "string") }
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        switch s.lowercased() {
        case "default", "follow", "followdefault", "follow-default", "follow default": return .string("default")
        case "direct": return .string("direct")
        case "tailscale": return .string("tailscale")
        default: break
        }
        let ref = s.lowercased().hasPrefix("proxy:") ? String(s.dropFirst("proxy:".count)) : s
        if let id = proxyId(matching: ref) { return .string("proxy:\(id)") }
        return .string(s)
    }

    static func validate(_ v: ConfigValue, allowFollow: Bool) throws {
        guard case .string(let raw) = v else { throw ConfigError.typeMismatch(expected: "string") }
        switch raw {
        case "direct", "tailscale": return
        case "default" where allowFollow: return
        default: break
        }
        let proxies = NetworkSettings.load().proxies
        if raw.hasPrefix("proxy:"), proxies.contains(where: { "proxy:\($0.id)" == raw }) { return }
        var options = ["direct", "tailscale"] + proxies.map { "proxy:\($0.id) (\($0.displayName))" }
        if allowFollow { options.insert("default", at: 0) }
        throw ConfigError.invalidValue("unknown route '\(raw)'; use one of: \(options.joined(separator: ", "))")
    }

    @MainActor static func phrase(_ v: ConfigValue) -> ReadableArg {
        guard case .string(let raw) = v else { return ConfigReadableRenderer.genericPhrase(v) }
        switch NetworkRoute(raw: raw) {
        case .followDefault: return .key("Follow Default")
        case .direct: return .key("Direct")
        case .tailscale: return .text("Tailscale")
        case .proxy(let id):
            return .text(NetworkHub.shared.settings.proxies.first { $0.id == id }?.displayName ?? raw)
        }
    }

    /// Exact id first, then a unique case-insensitive name or host:port.
    private static func proxyId(matching ref: String) -> String? {
        let proxies = NetworkSettings.load().proxies
        if let p = proxies.first(where: { $0.id == ref }) { return p.id }
        let named = proxies.filter { $0.displayName.caseInsensitiveCompare(ref) == .orderedSame }
        return named.count == 1 ? named[0].id : nil
    }
}

private extension NetworkScope {
    var configDisplayName: String {
        switch self {
        case .shell: return "Route for iSH Shell"
        case .browser: return "Route for Browser"
        case .mcp: return "Route for MCP"
        case .backup: return "Route for Backup"
        }
    }

    var configWhat: String {
        switch self {
        case .shell: return "the iSH shell (curl, git, pip, … via ALL_PROXY)"
        case .browser: return "the in-app browser and browser_use"
        case .mcp: return "MCP servers"
        case .backup: return "backups and mounted network folders (rclone)"
        }
    }
}

// MARK: - Tailscale

enum NetworkConfigTailscale {
    /// Fresh node status (the hub's copy is refreshed only while a Network
    /// page polls). An in-process call with a 3 s cap; skipped when the node
    /// is not wanted, so a disabled Tailscale never pays for it.
    static func status() -> TailscaleStatus {
        guard NetworkSettings.load().wantsNode,
              let json = try? TailscaleNode.shared.status() else { return TailscaleStatus() }
        return TailscaleStatus(json: json)
    }

    @MainActor static func statusValue() -> ConfigValue {
        let hub = NetworkHub.shared
        let st = status()
        let state: String
        if !hub.settings.wantsNode { state = "off" }
        else if st.isLoggedIn { state = "connected" }
        else if st.needsLogin { state = "needsLogin" }
        else if st.running { state = "connecting" }
        else { state = "starting" }
        var out: [String: ConfigValue] = [
            "state": .string(state),
            "tailnet": .string(st.tailnet),
            "ips": .array(st.ips.map { .string($0) }),
            "dnsName": .string(st.dnsName),
            "devices": .array(st.peers.map { p in
                .object([
                    "name": .string(p.displayName),
                    "dnsName": .string(p.dnsName),
                    "ips": .array(p.ips.map { .string($0) }),
                    "os": .string(p.os),
                    "online": .bool(p.online),
                    "exitNodeOption": .bool(p.exitNodeOption),
                    "exitNode": .bool(p.exitNode),
                ])
            }),
        ]
        if st.needsLogin, let url = st.authURL { out["loginURL"] = .string(url) }
        if let err = st.error, !err.isEmpty { out["error"] = .string(err) }
        return .object(out)
    }

    static func normalizeExitNode(_ v: ConfigValue) throws -> ConfigValue {
        guard case .string(let input) = v else { throw ConfigError.typeMismatch(expected: "string") }
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty || s.lowercased() == "none" { return .string("") }
        let match = status().peers.filter(\.exitNodeOption).first { p in
            p.ips.contains(s)
                || p.displayName.caseInsensitiveCompare(s) == .orderedSame
                || p.hostName.caseInsensitiveCompare(s) == .orderedSame
                || (!p.dnsName.isEmpty && p.dnsName.caseInsensitiveCompare(s) == .orderedSame)
        }
        if let ip = match.flatMap(ipv4) { return .string(ip) }
        return .string(s)
    }

    static func validateExitNode(_ v: ConfigValue) throws {
        guard case .string(let ip) = v else { throw ConfigError.typeMismatch(expected: "string") }
        if ip.isEmpty { return }
        let st = status()
        guard st.isLoggedIn else {
            throw ConfigError.invalidValue("Tailscale is not connected; an exit node can be chosen once it is (see network.tailscale.status)")
        }
        let options = st.peers.filter(\.exitNodeOption)
        if options.contains(where: { ipv4($0) == ip }) { return }
        let names = options.map { "\($0.displayName) (\(ipv4($0) ?? "?"))" }
        throw ConfigError.invalidValue(names.isEmpty
            ? "no device in this tailnet offers itself as an exit node"
            : "'\(ip)' is not an exit node; choose one of: \(names.joined(separator: ", ")), or none")
    }

    @MainActor static func exitNodePhrase(_ v: ConfigValue) -> ReadableArg {
        guard case .string(let ip) = v else { return ConfigReadableRenderer.genericPhrase(v) }
        if ip.isEmpty { return .key("None") }
        let peer = NetworkHub.shared.tailscale.peers.first { $0.ips.contains(ip) }
        return .text(peer.map { "\($0.displayName) (\(ip))" } ?? ip)
    }

    private static func ipv4(_ p: TailscalePeer) -> String? {
        p.ips.first { !$0.contains(":") }
    }
}

// MARK: - Proxies collection

/// `proxies.<id>.*` — the Proxies page. Passwords go to the Keychain through
/// NetworkHub.saveProxy and are write-only here, like provider API keys.
@MainActor
struct ProxiesCollection: ConfigCollection {
    let basePath = "proxies"
    let displayName = "Proxies"
    let description = "Upstream HTTP, HTTPS or SOCKS5 proxies (Settings › Network › Proxies). Use one as a route with proxy:<id> in network.defaultRoute, network.routes.<scope> or providers.<id>.networkRoute. Removing a proxy sends routes that used it back to direct / default."
    let risk: ConfigRisk = .sensitive

    /// {"type": "socks5|http|https", "host": "…", "port": 1080, "name"?, "username"?, "password"?, "bypass"?: […]}
    let addPayloadSchema: ConfigValueSchema = .json

    func childIds() -> [String] {
        NetworkHub.shared.settings.proxies.map(\.id)
    }

    func fields(for id: String) -> [ConfigField] {
        guard proxy(id) != nil else { return [] }
        return [
            stringField(id, "name", "Name", "Shown in route pickers; empty = host:port.", max: 100,
                        readable: ConfigReadable(.text(empty: "(empty)"))) { p in p.name } set: { p, s in p.name = s },
            ClosureField(
                path: "proxies.\(id).type",
                displayName: "Type",
                description: "socks5, http or https.",
                valueSchema: .stringEnum(ProxyServer.Kind.allCases.map(\.rawValue)),
                risk: .sensitive, revertable: true,
                readable: ConfigReadable(.enumLabels(["socks5": "SOCKS5", "http": "HTTP", "https": "HTTPS"])),
                reader: { [self] in proxy(id).map { .string($0.kind.rawValue) } ?? .null },
                writer: { [self] v in
                    guard case .string(let s) = v, let kind = ProxyServer.Kind(rawValue: s) else {
                        throw ConfigError.invalidValue("expected one of: socks5, http, https")
                    }
                    try mutate(id) { $0.kind = kind }
                }
            ),
            stringField(id, "host", "Server", "Proxy host name or IP address.", max: 253,
                        readable: ConfigReadable(.text())) { p in p.host } set: { p, s in p.host = s },
            ClosureField(
                path: "proxies.\(id).port",
                displayName: "Port",
                description: "1-65535.",
                valueSchema: .int(min: 1, max: 65535),
                risk: .sensitive, revertable: true,
                readable: ConfigReadable(.number()),
                reader: { [self] in proxy(id).map { .int($0.port) } ?? .null },
                writer: { [self] v in
                    guard case .int(let port) = v else { throw ConfigError.typeMismatch(expected: "int") }
                    try mutate(id) { $0.port = port }
                }
            ),
            stringField(id, "username", "Username", "Empty = no authentication.", max: 256,
                        readable: ConfigReadable(.text(empty: "(empty)"))) { p in p.username } set: { p, s in p.username = s },
            WriteOnlySecretField(
                path: "proxies.\(id).password",
                displayName: "Password",
                description: "Write the proxy password (or a `$$ENV_VAR` reference); empty clears it. Kept in the Keychain; cannot be read back.",
                readDenyReason: "Proxy passwords are kept in the Keychain and never exposed to minis-config",
                writer: { [self] v in
                    guard case .string(let raw) = v else { throw ConfigError.typeMismatch(expected: "string") }
                    guard let p = proxy(id) else { throw ConfigError.unknownPath("proxies.\(id)") }
                    let password = raw.isEmpty ? "" : try ProvidersCollection.resolveSecret(raw)
                    NetworkHub.shared.saveProxy(p, password: password)
                }
            ),
            ClosureField(
                path: "proxies.\(id).bypass",
                displayName: "Bypass Hosts",
                description: "Hosts that connect directly instead of through this proxy: exact host, *.example.com (also matches subdomains), CIDR or IP. Accepts a JSON array or one comma/newline-separated list; .append/.remove take one entry. Local addresses always bypass the proxy.",
                valueSchema: .array(.string(maxLength: 253)),
                risk: .normal, revertable: true,
                readable: ConfigReadable(.stringList(ordered: false)),
                reader: { [self] in proxy(id).map { .array($0.bypass.map { .string($0) }) } ?? .null },
                writer: { [self] v in
                    guard case .array(let items) = v else { throw ConfigError.typeMismatch(expected: "array of strings") }
                    let list = items.compactMap { item -> String? in
                        if case .string(let s) = item { return s } else { return nil }
                    }
                    try mutate(id) { $0.bypass = list }
                },
                normalizer: { v in
                    switch v {
                    case .string(let s): return .array(Self.splitList(s).map { .string($0) })
                    case .array(let items):
                        return .array(try items.map { item in
                            guard case .string(let s) = item else { throw ConfigError.typeMismatch(expected: "string") }
                            return .string(s.trimmingCharacters(in: .whitespaces))
                        }.filter { $0 != .string("") })
                    default: throw ConfigError.typeMismatch(expected: "array of strings, or a comma/newline-separated string")
                    }
                }
            ),
        ]
    }

    func add(_ payload: ConfigValue) throws -> String {
        guard case .object(let d) = payload else {
            throw ConfigError.typeMismatch(expected: #"object, e.g. {"type":"socks5","host":"10.0.0.2","port":1080}"#)
        }
        func string(_ key: String) throws -> String? {
            switch d[key] {
            case nil, .null?: return nil
            case .string(let s)?: return s.trimmingCharacters(in: .whitespacesAndNewlines)
            default: throw ConfigError.invalidValue("\(key) must be a string")
            }
        }
        var p = ProxyServer()
        if let t = try string("type") {
            guard let kind = ProxyServer.Kind(rawValue: t.lowercased()) else {
                throw ConfigError.invalidValue("type must be one of: socks5, http, https")
            }
            p.kind = kind
        }
        guard let host = try string("host"), !host.isEmpty else { throw ConfigError.invalidValue("host is required") }
        p.host = host
        switch d["port"] {
        case nil, .null?: p.port = p.kind == .socks5 ? 1080 : (p.kind == .http ? 8080 : 443)
        case .int(let port)? where (1...65535).contains(port): p.port = port
        default: throw ConfigError.invalidValue("port must be an integer 1-65535")
        }
        p.name = try string("name") ?? ""
        p.username = try string("username") ?? ""
        switch d["bypass"] {
        case nil, .null?: break
        case .string(let s)?: p.bypass = Self.splitList(s)
        case .array(let items)?:
            p.bypass = items.compactMap { item -> String? in
                if case .string(let s) = item { return s.trimmingCharacters(in: .whitespaces) } else { return nil }
            }.filter { !$0.isEmpty }
        default: throw ConfigError.invalidValue("bypass must be an array of strings or a comma-separated string")
        }
        let password = try string("password").map { try ProvidersCollection.resolveSecret($0) }
        NetworkHub.shared.saveProxy(p, password: password)
        return p.id
    }

    func remove(id: String) throws {
        guard proxy(id) != nil else { throw ConfigError.unknownPath("proxies.\(id)") }
        NetworkHub.shared.deleteProxy(id)
    }

    // MARK: Readable descriptions

    let readableSubjectFormat = "Proxy “%1$@” – %2$@"

    func entityLabel(id: String) -> String? {
        proxy(id)?.displayName
    }

    /// The payload is already masked: a password shows only as given or not.
    func readableForAdd(_ payload: RedactedConfigValue) -> [ReadableLine] {
        guard case .object(let d) = payload.value else { return [] }
        func text(_ key: String) -> String? {
            if case .string(let s)? = d[key], !s.isEmpty { return s }
            return nil
        }
        let port: String = { if case .int(let p)? = d["port"] { return String(p) }; return "" }()
        let kind = text("type").flatMap { ProxyServer.Kind(rawValue: $0.lowercased()) }?.label ?? ProxyServer.Kind.socks5.label
        let server = port.isEmpty ? (text("host") ?? "?") : "\(text("host") ?? "?"):\(port)"
        var lines = [ReadableLine("Add %1$@ proxy %2$@", [.text(kind), .text(text("name") ?? server)])]
        if text("password") != nil { lines.append(ReadableLine("Password provided (value hidden)")) }
        return lines
    }

    func readableForRemove(id: String) -> [ReadableLine] {
        guard let p = proxy(id) else { return [] }
        return [ReadableLine("Delete proxy “%@”; routes that used it connect directly", [.text(p.displayName)])]
    }

    // MARK: Helpers

    private func proxy(_ id: String) -> ProxyServer? {
        NetworkHub.shared.settings.proxies.first { $0.id == id }
    }

    /// Saves through the hub, keeping the stored password (nil = untouched).
    private func mutate(_ id: String, _ change: (inout ProxyServer) -> Void) throws {
        guard var p = proxy(id) else { throw ConfigError.unknownPath("proxies.\(id)") }
        change(&p)
        NetworkHub.shared.saveProxy(p, password: nil)
    }

    private func stringField(_ id: String, _ leaf: String, _ displayName: String, _ description: String,
                             max: Int, readable: ConfigReadable,
                             get: @escaping (ProxyServer) -> String,
                             set: @escaping (inout ProxyServer, String) -> Void) -> ConfigField {
        ClosureField(
            path: "proxies.\(id).\(leaf)",
            displayName: displayName,
            description: description,
            valueSchema: .string(maxLength: max),
            risk: .sensitive, revertable: true,
            readable: readable,
            reader: { [self] in proxy(id).map { .string(get($0)) } ?? .null },
            writer: { [self] v in
                guard case .string(let s) = v else { throw ConfigError.typeMismatch(expected: "string") }
                let value = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if leaf == "host", value.isEmpty { throw ConfigError.invalidValue("host cannot be empty") }
                try mutate(id) { set(&$0, value) }
            }
        )
    }

    nonisolated private static func splitList(_ s: String) -> [String] {
        s.split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
