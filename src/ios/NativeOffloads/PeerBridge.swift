//
//  PeerBridge.swift
//  MinisApp
//
//  [FEAT-261018-12] Bonjour / AWDL bridge behind `minis-bonjour`.
//
//  Programs in the iSH guest can only use BSD sockets. On iOS those cannot
//  send or receive multicast without the managed
//  `com.apple.developer.networking.multicast` entitlement (Minis does not
//  have it), and AWDL (awdl0) is a restricted interface that a third-party
//  app reaches only through Network.framework with `includePeerToPeer`.
//  So the app does the Bonjour work here and hands the guest plain TCP on
//  127.0.0.1, which iSH maps straight onto host sockets:
//
//    browse     NWBrowser (includePeerToPeer) for one declared service type
//    advertise  NWListener + NWListener.Service; each inbound connection is
//               piped to the guest's 127.0.0.1:<port>
//    connect    a loopback NWListener on 127.0.0.1:<ephemeral>; each local
//               connection is piped to an NWConnection to the remote service
//    resolve    one connection to the service to report the path it took
//               (remote address and interface), then closed
//
//  iOS only lets an app browse or advertise the types listed in Info.plist
//  NSBonjourServices. That list is read at run time and is the only list:
//  adding a type means adding one line to Info.plist (and, for a category
//  and description in `minis-bonjour types`, a row in
//  PeerBridgeRules.typeCatalog; without one the type is listed as "other").
//
//  Lifecycle: when iOS suspends the app its listeners and connections fail.
//  Every item that failed while the app was in the background is started
//  again when the app returns to the foreground, on the same 127.0.0.1 port
//  for a forward, so a guest that saved the port keeps working. Items that
//  failed in the foreground stay failed (with the reason) until `stop`. A
//  failed or stopped item always cancels its listener and connections, so
//  no loopback port is left open with nothing behind it.
//

import Foundation
import Network
#if canImport(UIKit)
import UIKit
#endif

// BEGIN peer-bridge-rules
/// Pure rules for `minis-bonjour`: argument parsing, service type checks,
/// TXT records and the item state machine. No Network.framework here, so
/// MinisTests/Standalone/PeerBridgeRulesTests.swift compiles this block on
/// the host.
enum PeerBridgeRules {
    struct Failure: Error, Equatable {
        /// One of the NativeOffloadUtils error codes, or `not_declared`.
        let code: String
        let message: String
        let exitCode: Int32
    }

    static func invalid(_ message: String) -> Failure {
        Failure(code: "invalid_args", message: message, exitCode: 2)
    }

    /// [FEAT-261019-10] Settings › Network › Local Discovery is off.
    static let disabled = Failure(
        code: "disabled",
        message: "Local discovery is turned off in Minis (Settings › Network › Local Discovery, minis://settings/network). Ask the user to turn it on; nothing was browsed, published or connected.",
        exitCode: 3)

    /// What still runs while local discovery is off: reading the type list,
    /// listing and closing items. Nothing that touches the network.
    static func allowedWhileDisabled(_ cmd: Command) -> Bool {
        switch cmd {
        case .types, .list, .stop: return true
        case .browse, .advertise, .connect, .resolve: return false
        }
    }

    // ── Service types ──

    /// `_name._tcp` / `_name._udp`, the name letters, digits or hyphens.
    /// RFC 6335 caps new names at 15 characters, but Apple's own types are
    /// longer (`_remotepairing-pairable-host`), so the DNS label limit of 63
    /// applies. A trailing dot is accepted and dropped; case is folded.
    static func normalizeType(_ raw: String) -> String? {
        var t = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if t.hasSuffix(".") { t.removeLast() }
        if t == "_services._dns-sd._udp" { return t }
        let parts = t.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2,
              parts[1] == "_tcp" || parts[1] == "_udp",
              parts[0].hasPrefix("_") else { return nil }
        let name = parts[0].dropFirst()
        guard (1...62).contains(name.count),
              name.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }),
              name.first != "-", name.last != "-" else { return nil }
        return t
    }

    /// The types in an Info.plist NSBonjourServices value, normalized.
    static func declaredTypes(_ plistValue: Any?) -> [String] {
        guard let list = plistValue as? [String] else { return [] }
        return list.compactMap(normalizeType)
    }

    /// Checks a type the guest asked for against the declared list.
    /// `tcpOnly` is set for advertise / connect / resolve, which forward TCP.
    static func checkType(_ raw: String, declared: [String], tcpOnly: Bool) -> Result<String, Failure> {
        guard let t = normalizeType(raw) else {
            return .failure(invalid("'\(raw)' is not a Bonjour service type. Use the form _name._tcp or _name._udp, e.g. _ictrl._tcp."))
        }
        guard declared.contains(t) else {
            let list = declared.isEmpty ? "(none)" : declared.joined(separator: ", ")
            return .failure(Failure(
                code: "not_declared",
                message: "iOS only lets Minis use the Bonjour types listed in its Info.plist (NSBonjourServices), and \(t) is not one of them. Declared types: \(list). Run `minis-bonjour types` to see them.",
                exitCode: 4))
        }
        if tcpOnly && !t.hasSuffix("._tcp") {
            return .failure(invalid("\(t) is not a TCP service. Only browse works for _udp types; advertise, connect and resolve forward TCP."))
        }
        return .success(t)
    }

    // ── Type catalog (`minis-bonjour types`) ──

    /// Category and English description of each type Minis declares, for
    /// `types`. Info.plist decides what is declared; this table only names
    /// things. A declared type missing here is listed as "other" with an
    /// empty description, never dropped.
    static let typeCatalog: [(type: String, category: String, description: String)] = [
        ("_ictrl._tcp", "remote-control", "iCTRL device control"),
        ("_remotepairing-pairable-host._tcp", "apple-devices", "Apple devices offering to pair (Remote Pairing)"),
        ("_remotepairing._tcp", "apple-devices", "Paired Apple devices (Remote Pairing)"),
        ("_remoted._tcp", "apple-devices", "Apple device services (remoted)"),
        ("_hap._tcp", "smart-home", "HomeKit accessories"),
        ("_matter._tcp", "smart-home", "Matter devices on the network"),
        ("_matterc._udp", "smart-home", "Matter devices waiting to be set up (browse only)"),
        ("_hue._tcp", "smart-home", "Philips Hue bridges"),
        ("_airplay._tcp", "media", "AirPlay receivers (Apple TV, AirPlay speakers and TVs)"),
        ("_googlecast._tcp", "media", "Google Cast devices (Chromecast, Nest speakers)"),
        ("_raop._tcp", "media", "AirPlay audio receivers (RAOP)"),
        ("_spotify-connect._tcp", "media", "Spotify Connect speakers"),
        ("_daap._tcp", "media", "Shared music libraries (DAAP)"),
        ("_dpap._tcp", "media", "Shared photo libraries (DPAP)"),
        ("_companion-link._tcp", "media", "Apple TV, HomePod and other Apple devices (Companion Link)"),
        ("_ipp._tcp", "printing", "Printers (IPP)"),
        ("_ipps._tcp", "printing", "Printers (IPP over TLS)"),
        ("_printer._tcp", "printing", "Printers (LPD)"),
        ("_uscan._tcp", "printing", "Scanners (eSCL / AirScan)"),
        ("_scanner._tcp", "printing", "Scanners (Bonjour scanning)"),
        ("_smb._tcp", "file-sharing", "SMB file shares"),
        ("_afpovertcp._tcp", "file-sharing", "AFP file shares (older Macs, Time Capsule)"),
        ("_nfs._tcp", "file-sharing", "NFS exports"),
        ("_webdav._tcp", "file-sharing", "WebDAV servers"),
        ("_http._tcp", "general", "Web servers and device web pages"),
        ("_https._tcp", "general", "Web servers over TLS"),
        ("_ssh._tcp", "general", "SSH servers"),
        ("_sftp-ssh._tcp", "general", "SFTP servers"),
        ("_workstation._tcp", "general", "Computers announcing themselves"),
    ]

    /// The categories `types --category` takes: the catalog's, then "other".
    static var typeCategories: [String] {
        var seen: [String] = []
        for row in typeCatalog where !seen.contains(row.category) { seen.append(row.category) }
        return seen + ["other"]
    }

    /// The `types` data. `types` and `source` are the original shape, kept
    /// for scripts that read them; `restricted` says the list is an
    /// allow-list (iOS refuses every other type); `entries` names each
    /// type. `category` narrows both lists.
    static func typesData(declared: [String], category: String?) -> Result<[String: Any], Failure> {
        let wanted = category.map { $0.lowercased() }
        if let w = wanted, !typeCategories.contains(w) {
            return .failure(invalid("Unknown category '\(category ?? "")'. Categories: \(typeCategories.joined(separator: ", "))."))
        }
        var types: [String] = []
        var entries: [[String: Any]] = []
        for t in declared {
            let row = typeCatalog.first { $0.type == t }
            let cat = row?.category ?? "other"
            if let w = wanted, w != cat { continue }
            types.append(t)
            entries.append(["type": t, "category": cat, "description": row?.description ?? "", "declared": true])
        }
        var data: [String: Any] = [
            "types": types, "source": "Info.plist NSBonjourServices", "restricted": true, "entries": entries,
        ]
        if let w = wanted { data["category"] = w }
        return .success(data)
    }

    // ── Names, ports, TXT ──

    /// Bonjour instance names are at most 63 bytes of UTF-8.
    static func checkName(_ name: String) -> Failure? {
        if name.isEmpty { return invalid("The service name is empty.") }
        if name.utf8.count > 63 { return invalid("The service name is \(name.utf8.count) bytes; Bonjour allows at most 63.") }
        return nil
    }

    static func parsePort(_ raw: String) -> UInt16? {
        guard let n = Int(raw), (1...65535).contains(n) else { return nil }
        return UInt16(n)
    }

    /// `key=value` entries (or a bare `key`, which Bonjour stores with an
    /// empty value). Keys are printable ASCII without `=`; each entry is at
    /// most 255 bytes, as one TXT string holds.
    static func parseTXT(_ entries: [String]) -> Result<[String: String], Failure> {
        var out: [String: String] = [:]
        for e in entries {
            let key: String
            let value: String
            if let eq = e.firstIndex(of: "=") {
                key = String(e[..<eq]); value = String(e[e.index(after: eq)...])
            } else {
                key = e; value = ""
            }
            guard !key.isEmpty, key.allSatisfy({ $0.isASCII && $0 != "=" && ($0.asciiValue ?? 0) >= 0x20 && ($0.asciiValue ?? 0) < 0x7f }) else {
                return .failure(invalid("TXT entry '\(e)' needs a printable ASCII key before '='."))
            }
            guard e.utf8.count <= 255 else {
                return .failure(invalid("TXT entry '\(key)=…' is \(e.utf8.count) bytes; one entry holds at most 255."))
            }
            guard out[key] == nil else { return .failure(invalid("TXT key '\(key)' is given twice.")) }
            out[key] = value
        }
        return .success(out)
    }

    // ── Commands ──

    enum Command: Equatable {
        /// `category`: only that category's types (nil = all).
        case types(category: String?)
        case list
        case browse(type: String, domain: String, timeout: Double, p2pOnly: Bool)
        case advertise(type: String, name: String, guestPort: UInt16, txt: [String: String])
        /// `name` with an optional type, or `host`+`port` for an address.
        case connect(target: Target, p2pOnly: Bool)
        case resolve(target: Target, timeout: Double, p2pOnly: Bool)
        case stop(id: String?) // nil = all
    }

    enum Target: Equatable {
        case service(name: String, type: String?, domain: String)
        case address(host: String, port: UInt16)
    }

    static let valueOptions: Set<String> = ["--timeout", "--domain", "--type", "--host", "--port", "--category"]
    static let flagOptions: Set<String> = ["--p2p-only", "--compact", "-q", "--quiet", "--all", "--help", "-h"]

    /// Parses argv after the tool name. Types are only shape-checked here;
    /// the declared-list check needs the bundle and runs in PeerBridge.
    static func parse(_ args: [String]) -> Result<Command, Failure> {
        var positional: [String] = []
        var opts: [String: String] = [:]
        var flags: Set<String> = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if valueOptions.contains(a) {
                guard i + 1 < args.count else { return .failure(invalid("\(a) needs a value.")) }
                opts[a] = args[i + 1]; i += 2; continue
            }
            if flagOptions.contains(a) { flags.insert(a); i += 1; continue }
            if a.hasPrefix("-") && a.count > 1 && Double(a) == nil {
                return .failure(invalid("Unknown option '\(a)'. Use --help for details."))
            }
            positional.append(a); i += 1
        }
        guard let sub = positional.first else { return .success(.list) }
        let rest = Array(positional.dropFirst())
        let p2p = flags.contains("--p2p-only")
        let domain = opts["--domain"] ?? "local."

        func timeout(_ dflt: Double) -> Result<Double, Failure> {
            guard let raw = opts["--timeout"] else { return .success(dflt) }
            guard let v = Double(raw), v > 0, v <= 60 else {
                return .failure(invalid("--timeout must be a number of seconds between 0 and 60."))
            }
            return .success(v)
        }
        func target() -> Result<Target, Failure> {
            if let host = opts["--host"] {
                guard rest.isEmpty else { return .failure(invalid("Give either a service name or --host/--port, not both.")) }
                guard let raw = opts["--port"], let port = parsePort(raw) else {
                    return .failure(invalid("--host needs --port <1-65535>."))
                }
                guard !host.isEmpty else { return .failure(invalid("--host is empty.")) }
                return .success(.address(host: host, port: port))
            }
            guard rest.count == 1 else {
                return .failure(invalid("\(sub) needs one service name (quote names with spaces), or --host <addr> --port <n>."))
            }
            return .success(.service(name: rest[0], type: opts["--type"], domain: domain))
        }

        switch sub {
        case "types":
            guard rest.isEmpty else { return .failure(invalid("types takes no arguments; use --category <name> to narrow it.")) }
            if let c = opts["--category"], c.isEmpty { return .failure(invalid("--category is empty.")) }
            return .success(.types(category: opts["--category"]))
        case "list":
            return .success(.list)
        case "browse":
            guard rest.count == 1 else { return .failure(invalid("browse needs one service type, e.g. browse _ictrl._tcp.")) }
            return timeout(3).map { .browse(type: rest[0], domain: domain, timeout: $0, p2pOnly: p2p) }
        case "advertise":
            if p2p {
                return .failure(invalid("advertise has no --p2p-only: a published service is always offered on every link, AWDL included. Use --p2p-only with browse, connect or resolve."))
            }
            guard rest.count >= 3 else {
                return .failure(invalid("advertise needs <type> <name> <port> [key=value ...]."))
            }
            if let f = checkName(rest[1]) { return .failure(f) }
            guard let port = parsePort(rest[2]) else {
                return .failure(invalid("'\(rest[2])' is not a port (1-65535). It is the port your server listens on in the shell."))
            }
            return parseTXT(Array(rest.dropFirst(3))).map {
                .advertise(type: rest[0], name: rest[1], guestPort: port, txt: $0)
            }
        case "connect":
            return target().map { .connect(target: $0, p2pOnly: p2p) }
        case "resolve":
            return target().flatMap { t in timeout(5).map { .resolve(target: t, timeout: $0, p2pOnly: p2p) } }
        case "stop":
            if flags.contains("--all") { return .success(.stop(id: nil)) }
            guard rest.count == 1 else { return .failure(invalid("stop needs an id from `minis-bonjour list`, or --all.")) }
            return .success(.stop(id: rest[0]))
        default:
            return .failure(invalid("Unknown command '\(sub)'. Valid commands: browse, advertise, connect, resolve, list, stop, types. Use --help for details."))
        }
    }

    // ── Item lifecycle ──

    /// State of one advertisement or forward.
    enum ItemState: Equatable {
        case starting
        case ready
        /// `revivable`: it failed while the app was in the background, so it
        /// is started again when the app returns to the foreground.
        case failed(reason: String, revivable: Bool)
        case stopped

        var label: String {
            switch self {
            case .starting: return "starting"
            case .ready: return "ready"
            case .failed: return "failed"
            case .stopped: return "stopped"
            }
        }
        /// Whether the item's listener should be open in this state.
        var holdsListener: Bool { self == .starting || self == .ready }
    }

    enum ItemEvent: Equatable {
        case listenerReady
        case listenerFailed(String)
        case enteredForeground
        case stop
    }

    /// How long after returning to the foreground a failure still counts as
    /// caused by the suspension. On resume, iOS delivers the callbacks that
    /// piled up while the app was suspended, in no fixed order with the
    /// foreground notification; a listener's failure that lands just after
    /// it must not leave the item failed for good.
    static let resumeGrace: TimeInterval = 5

    /// Whether a failure seen now was caused by the app being suspended.
    static func failureFromSuspension(inBackground: Bool, secondsSinceForeground: TimeInterval?) -> Bool {
        if inBackground { return true }
        guard let s = secondsSinceForeground else { return false }
        return s >= 0 && s < resumeGrace
    }

    static func next(_ s: ItemState, _ e: ItemEvent, inBackground: Bool) -> ItemState {
        switch (s, e) {
        case (.stopped, _): return .stopped
        case (_, .stop): return .stopped
        case (.starting, .listenerReady), (.ready, .listenerReady): return .ready
        case (.starting, .listenerFailed(let r)), (.ready, .listenerFailed(let r)):
            return .failed(reason: r, revivable: inBackground)
        case (.failed(_, true), .enteredForeground): return .starting
        default: return s
        }
    }
}
// END peer-bridge-rules

// MARK: - Bridge

/// Owns every browser, listener and forwarded connection. All state lives on
/// `queue`; the ObjC handler blocks its guest thread until `run` answers.
final class PeerBridge {
    static let shared = PeerBridge()
    private static let logger = AppLogger(category: "PeerBridge")

    private let queue = DispatchQueue(label: "minis.peer-bridge")
    private var adverts: [String: Advert] = [:]
    private var forwards: [String: Forward] = [:]
    private var nextId = 1
    private var inBackground = false
    private var foregroundedAt: Date?
    private var suspensionCaused: Bool {
        PeerBridgeRules.failureFromSuspension(inBackground: inBackground,
                                              secondsSinceForeground: foregroundedAt.map { Date().timeIntervalSince($0) })
    }
    /// Endpoints from the latest browse of each type, so `connect <name>`
    /// can find a service without its type.
    private var seen: [String: (type: String, endpoint: NWEndpoint)] = [:]
    /// The AWDL interface, as last reported on a browse result. iOS hands
    /// out no other way to name it, so --p2p-only needs a browse first.
    private var p2pInterface: NWInterface?

    static let maxItems = 32
    /// kDNSServiceErr_PolicyDenied: local network access is off (or the
    /// first-use prompt has not been answered yet).
    static let dnsPolicyDenied: Int32 = -65570
    /// kDNSServiceErr_NoAuth: the type is missing from NSBonjourServices.
    static let dnsNoAuth: Int32 = -65555
    /// kDNSServiceErr_BadParam.
    static let dnsBadParam: Int32 = -65540

    private init() {
        #if canImport(UIKit) // also builds for a macOS harness, which has no app lifecycle
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async {
                guard let self else { return }
                self.inBackground = true
                let open = self.adverts.count + self.forwards.count
                if open > 0 { Self.logger.info("[PeerBridge] app entered background with \(open) advertisement(s)/forward(s) open") }
            }
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.queue.async { self?.enteredForeground() }
        }
        DispatchQueue.main.async { [weak self] in
            let bg = UIApplication.shared.applicationState == .background
            self?.queue.async { self?.inBackground = bg }
        }
        #endif
    }

    var declaredTypes: [String] {
        PeerBridgeRules.declaredTypes(Bundle.main.object(forInfoDictionaryKey: "NSBonjourServices"))
    }

    typealias Reply = Result<[String: Any], PeerBridgeRules.Failure>

    /// Runs one command and calls `done` exactly once, on the bridge queue.
    func run(_ cmd: PeerBridgeRules.Command, done: @escaping (Reply) -> Void) {
        queue.async { [self] in
            switch cmd {
            case .types(let category):
                done(PeerBridgeRules.typesData(declared: declaredTypes, category: category))
            case .list:
                done(.success(listData()))
            case let .browse(type, domain, timeout, p2p):
                switch PeerBridgeRules.checkType(type, declared: declaredTypes, tcpOnly: false) {
                case .failure(let f): done(.failure(f))
                case .success(let t): browse(type: t, domain: domain, timeout: timeout, p2pOnly: p2p, done: done)
                }
            case let .advertise(type, name, port, txt):
                switch PeerBridgeRules.checkType(type, declared: declaredTypes, tcpOnly: true) {
                case .failure(let f): done(.failure(f))
                case .success(let t): advertise(type: t, name: name, guestPort: port, txt: txt, done: done)
                }
            case let .connect(target, p2p):
                switch endpoint(for: target, p2pOnly: p2p) {
                case .failure(let f): done(.failure(f))
                case .success(let r): connect(r, done: done)
                }
            case let .resolve(target, timeout, p2p):
                switch endpoint(for: target, p2pOnly: p2p) {
                case .failure(let f): done(.failure(f))
                case .success(let r): resolve(r, timeout: timeout, done: done)
                }
            case .stop(let id):
                done(stop(id))
            }
        }
    }

    // MARK: Parameters and errors

    /// `p2p` pins the connection to that peer-to-peer interface. Prohibiting
    /// interface types cannot do this: awdl0 reports its type as `.wifi`, so
    /// prohibiting Wi-Fi also shuts out AWDL (measured on macOS).
    private static func remoteParameters(p2p: NWInterface? = nil) -> NWParameters {
        let p = NWParameters.tcp
        p.includePeerToPeer = true
        if let p2p { p.requiredInterface = p2p }
        return p
    }

    static func isPeerToPeer(_ i: NWInterface) -> Bool { i.name.hasPrefix("awdl") || i.name.hasPrefix("llw") }

    private static func loopbackParameters(port: NWEndpoint.Port) -> NWParameters {
        let p = NWParameters.tcp
        p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        p.allowLocalEndpointReuse = true
        return p
    }

    private static func failure(_ error: NWError, while action: String) -> PeerBridgeRules.Failure {
        if case .dns(let code) = error {
            if code == dnsPolicyDenied {
                return .init(code: "authorization_denied",
                             message: "Local network access is off for Minis, or the permission prompt has not been answered yet. If iOS just asked, allow it and run the command again; otherwise turn it on in Settings > Privacy & Security > Local Network > Minis.",
                             exitCode: 3)
            }
            if code == dnsNoAuth {
                return .init(code: "not_declared",
                             message: "iOS refused to \(action): the service type is not in Minis's NSBonjourServices list.",
                             exitCode: 4)
            }
        }
        return .init(code: "not_available", message: "Could not \(action): \(error.localizedDescription) (\(error))", exitCode: 4)
    }

    private static func describe(_ interfaces: [NWInterface]) -> [[String: Any]] {
        interfaces.map { ["name": $0.name, "type": typeName($0.type), "peer_to_peer": isPeerToPeer($0)] }
    }

    private static func typeName(_ t: NWInterface.InterfaceType) -> String {
        switch t {
        case .wifi: return "wifi"
        case .cellular: return "cellular"
        case .wiredEthernet: return "wired"
        case .loopback: return "loopback"
        case .other: return "other"
        @unknown default: return "unknown"
        }
    }

    private static func describe(_ ep: NWEndpoint?) -> String? {
        guard let ep else { return nil }
        return "\(ep)"
    }

    /// What a connected path actually used: the honest answer to "was this AWDL".
    private static func pathInfo(_ c: NWConnection) -> [String: Any] {
        var d: [String: Any] = [:]
        guard let path = c.currentPath else { return d }
        d["remote"] = describe(path.remoteEndpoint)
        d["local"] = describe(path.localEndpoint)
        d["interfaces"] = describe(path.availableInterfaces)
        d["interface"] = path.availableInterfaces.first?.name
        d["uses_peer_to_peer"] = path.availableInterfaces.first.map(isPeerToPeer) ?? false
        return d
    }

    private func newId(_ prefix: String) -> String {
        defer { nextId += 1 }
        return "\(prefix)-\(nextId)"
    }

    private func roomForItem() -> PeerBridgeRules.Failure? {
        let live = adverts.values.filter { $0.state != .stopped }.count + forwards.values.filter { $0.state != .stopped }.count
        guard live >= Self.maxItems else { return nil }
        return .init(code: "not_available", message: "Minis already has \(live) Bonjour advertisements and forwards open. Stop some with `minis-bonjour stop <id>` first.", exitCode: 4)
    }

    // MARK: Browse

    private func browse(type: String, domain: String, timeout: Double, p2pOnly: Bool, done: @escaping (Reply) -> Void) {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: type, domain: domain), using: Self.remoteParameters())
        var results: Set<NWBrowser.Result> = []
        var lastError: NWError?
        var finished = false
        let started = Date()

        func finish(_ reply: Reply) {
            guard !finished else { return }
            finished = true
            browser.cancel()
            done(reply)
        }

        browser.stateUpdateHandler = { state in
            switch state {
            case .failed(.dns(Self.dnsBadParam)) where type == "_services._dns-sd._udp":
                // NWBrowser does not take the DNS-SD type enumeration (measured
                // on macOS); say so instead of passing the bare error through.
                finish(.failure(.init(code: "not_available",
                                      message: "Network.framework cannot browse the DNS-SD type enumeration (_services._dns-sd._udp): BadParam. Browse a specific type instead (see `minis-bonjour types`).",
                                      exitCode: 4)))
            case .failed(let e): finish(.failure(Self.failure(e, while: "browse \(type)")))
            case .waiting(let e): lastError = e
            default: break
            }
        }
        browser.browseResultsChangedHandler = { r, _ in results = r }
        browser.start(queue: queue)

        queue.asyncAfter(deadline: .now() + timeout) { [self] in
            if results.isEmpty, let e = lastError {
                finish(.failure(Self.failure(e, while: "browse \(type)")))
                return
            }
            var items: [[String: Any]] = []
            for r in results {
                guard case let .service(name, rType, rDomain, _) = r.endpoint else { continue }
                if let i = r.interfaces.first(where: Self.isPeerToPeer) { p2pInterface = i }
                // --p2p-only keeps services seen on a peer-to-peer link; their
                // interface list is still reported in full.
                if p2pOnly && !r.interfaces.contains(where: Self.isPeerToPeer) { continue }
                var d: [String: Any] = ["name": name, "type": rType, "domain": rDomain,
                                        "interfaces": Self.describe(r.interfaces)]
                if case .bonjour(let txt) = r.metadata { d["txt"] = txt.dictionary }
                items.append(d)
                seen[name] = (type, r.endpoint)
            }
            items.sort { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
            var data: [String: Any] = ["type": type, "domain": domain, "services": items, "count": items.count,
                                       "p2p_only": p2pOnly, "waited_seconds": Date().timeIntervalSince(started)]
            if let e = lastError { data["warning"] = "browser reported: \(e)" }
            finish(.success(data))
        }
    }

    // MARK: Advertise

    private final class Advert {
        let id: String, type: String, requestedName: String, guestPort: UInt16, txt: [String: String]
        var registeredName: String?
        var listener: NWListener?
        var state: PeerBridgeRules.ItemState = .starting
        var pipes: [ObjectIdentifier: Pipe] = [:]
        var accepted = 0, failedInbound = 0
        var lastError: String?
        var lastPeer: [String: Any]?
        init(id: String, type: String, name: String, guestPort: UInt16, txt: [String: String]) {
            self.id = id; self.type = type; requestedName = name; self.guestPort = guestPort; self.txt = txt
        }
    }

    private func advertise(type: String, name: String, guestPort: UInt16, txt: [String: String], done: @escaping (Reply) -> Void) {
        if let f = roomForItem() { done(.failure(f)); return }
        let a = Advert(id: newId("adv"), type: type, name: name, guestPort: guestPort, txt: txt)
        adverts[a.id] = a
        startAdvert(a, done: done)
    }

    private func startAdvert(_ a: Advert, done: ((Reply) -> Void)?) {
        var done = done
        func answer(_ r: Reply) {
            guard let d = done else { return }
            done = nil
            // The guest never got this id, so do not keep the item around.
            if case .failure = r { transition(a, .stop); adverts[a.id] = nil }
            d(r)
        }
        let listener: NWListener
        do {
            listener = try NWListener(using: Self.remoteParameters())
        } catch {
            transition(a, .listenerFailed("could not create listener: \(error)"))
            answer(.failure(.init(code: "not_available", message: "Could not create the listener: \(error)", exitCode: 4)))
            return
        }
        a.listener = listener
        listener.service = NWListener.Service(name: a.requestedName, type: a.type, txtRecord: NWTXTRecord(a.txt))
        listener.serviceRegistrationUpdateHandler = { [self] change in
            if case .add(let ep) = change, case let .service(n, _, _, _) = ep {
                a.registeredName = n
                if a.state == .ready { answer(.success(advertData(a))) }
            }
        }
        listener.stateUpdateHandler = { [self] state in
            guard a.listener === listener else { return }
            switch state {
            case .ready:
                transition(a, .listenerReady)
                if a.registeredName != nil { answer(.success(advertData(a))) }
            case .failed(let e):
                transition(a, .listenerFailed("\(e)"))
                answer(.failure(Self.failure(e, while: "advertise \(a.type)")))
                restartIfResumed(a)
            case .waiting(let e):
                a.lastError = "\(e)"
                if case .dns = e { answer(.failure(Self.failure(e, while: "advertise \(a.type)"))) }
            default: break
            }
        }
        listener.newConnectionHandler = { [self] inbound in
            a.accepted += 1
            let local = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: a.guestPort)!, using: .tcp)
            let p = Pipe(inbound, "peer", local, "guest 127.0.0.1:\(a.guestPort)", queue: queue) { pipe, error in
                a.pipes[ObjectIdentifier(pipe)] = nil
                if let error { a.failedInbound += 1; a.lastError = error }
            }
            p.onReady = { a.lastPeer = Self.pathInfo(inbound) }
            a.pipes[ObjectIdentifier(p)] = p
            p.start()
        }
        listener.start(queue: queue)
        // Registration normally lands well within this; answer anyway so the
        // guest is never left waiting, and say what is still pending.
        queue.asyncAfter(deadline: .now() + 8) { [self] in
            var d = advertData(a)
            if a.registeredName == nil { d["warning"] = "listener is \(a.state.label) but iOS has not confirmed the Bonjour registration yet" }
            answer(.success(d))
        }
    }

    private func advertData(_ a: Advert) -> [String: Any] {
        var d: [String: Any] = ["id": a.id, "kind": "advertise", "type": a.type, "name": a.registeredName ?? a.requestedName,
                                "requested_name": a.requestedName, "guest_port": Int(a.guestPort), "txt": a.txt,
                                "state": a.state.label, "accepted": a.accepted,
                                "open_connections": a.pipes.count, "failed_connections": a.failedInbound]
        if let port = a.listener?.port?.rawValue, a.state.holdsListener { d["listener_port"] = Int(port) }
        if case let .failed(r, revivable) = a.state { d["failed_reason"] = r; d["restarts_on_foreground"] = revivable }
        if let e = a.lastError { d["last_error"] = e }
        if let p = a.lastPeer { d["last_peer"] = p }
        return d
    }

    // MARK: Connect

    private final class Forward {
        let id: String, desc: [String: Any], endpoint: NWEndpoint, p2p: NWInterface?
        var localPort: UInt16 = 0
        var listener: NWListener?
        var state: PeerBridgeRules.ItemState = .starting
        var pipes: [ObjectIdentifier: Pipe] = [:]
        var accepted = 0, failedRemote = 0
        var lastError: String?
        var lastPath: [String: Any]?
        init(id: String, desc: [String: Any], endpoint: NWEndpoint, p2p: NWInterface?) {
            self.id = id; self.desc = desc; self.endpoint = endpoint; self.p2p = p2p
        }
    }

    typealias Resolved = (endpoint: NWEndpoint, desc: [String: Any], p2p: NWInterface?)

    private func endpoint(for target: PeerBridgeRules.Target, p2pOnly: Bool) -> Result<Resolved, PeerBridgeRules.Failure> {
        var p2p: NWInterface?
        if p2pOnly {
            guard let i = p2pInterface else {
                return .failure(.init(code: "not_available",
                                      message: "No AWDL (peer-to-peer) interface has been seen yet. Run `minis-bonjour browse <type>` first; if no service lists an awdl interface, no AWDL peer is in reach right now.",
                                      exitCode: 4))
            }
            p2p = i
        }
        switch endpoint(for: target, interface: p2p) {
        case .failure(let f): return .failure(f)
        case .success(let (ep, desc)):
            var d = desc
            if let p2p { d["required_interface"] = p2p.name }
            return .success((ep, d, p2p))
        }
    }

    private func endpoint(for target: PeerBridgeRules.Target, interface: NWInterface?) -> Result<(NWEndpoint, [String: Any]), PeerBridgeRules.Failure> {
        switch target {
        case let .address(host, port):
            return .success((.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!),
                             ["host": host, "port": Int(port)]))
        case let .service(name, type, domain):
            if let type {
                switch PeerBridgeRules.checkType(type, declared: declaredTypes, tcpOnly: true) {
                case .failure(let f): return .failure(f)
                case .success(let t):
                    return .success((.service(name: name, type: t, domain: domain, interface: interface),
                                     ["service": name, "type": t, "domain": domain]))
                }
            }
            guard let s = seen[name] else {
                return .failure(PeerBridgeRules.invalid("No service named '\(name)' was found by an earlier browse. Run `minis-bonjour browse <type>` first, or pass --type."))
            }
            if case .failure(let f) = PeerBridgeRules.checkType(s.type, declared: declaredTypes, tcpOnly: true) { return .failure(f) }
            var ep = s.endpoint
            if let interface, case let .service(n, t, d, _) = ep { ep = .service(name: n, type: t, domain: d, interface: interface) }
            return .success((ep, ["service": name, "type": s.type, "domain": domain]))
        }
    }

    private func connect(_ r: Resolved, done: @escaping (Reply) -> Void) {
        if let f = roomForItem() { done(.failure(f)); return }
        let f = Forward(id: newId("fwd"), desc: r.desc, endpoint: r.endpoint, p2p: r.p2p)
        forwards[f.id] = f
        startForward(f, port: .any, done: done)
    }

    private func startForward(_ f: Forward, port: NWEndpoint.Port, done: ((Reply) -> Void)?) {
        var done = done
        func answer(_ r: Reply) {
            guard let d = done else { return }
            done = nil
            if case .failure = r { transition(f, .stop); forwards[f.id] = nil }
            d(r)
        }
        let listener: NWListener
        do {
            listener = try NWListener(using: Self.loopbackParameters(port: port))
        } catch {
            transition(f, .listenerFailed("could not open 127.0.0.1:\(port): \(error)"))
            answer(.failure(.init(code: "not_available", message: "Could not open a loopback port: \(error)", exitCode: 4)))
            return
        }
        f.listener = listener
        listener.stateUpdateHandler = { [self] state in
            guard f.listener === listener else { return }
            switch state {
            case .ready:
                if let p = listener.port?.rawValue { f.localPort = p }
                transition(f, .listenerReady)
                answer(.success(forwardData(f)))
            case .failed(let e):
                transition(f, .listenerFailed("\(e)"))
                answer(.failure(.init(code: "not_available", message: "The loopback port failed: \(e)", exitCode: 4)))
                restartIfResumed(f)
            default: break
            }
        }
        listener.newConnectionHandler = { [self] local in
            f.accepted += 1
            let remote = NWConnection(to: f.endpoint, using: Self.remoteParameters(p2p: f.p2p))
            let p = Pipe(local, "guest", remote, "remote", queue: queue) { pipe, error in
                f.pipes[ObjectIdentifier(pipe)] = nil
                if let error { f.failedRemote += 1; f.lastError = error }
            }
            p.onReady = { f.lastPath = Self.pathInfo(remote) }
            f.pipes[ObjectIdentifier(p)] = p
            p.start()
        }
        listener.start(queue: queue)
    }

    private func forwardData(_ f: Forward) -> [String: Any] {
        var d: [String: Any] = ["id": f.id, "kind": "connect", "target": f.desc, "state": f.state.label,
                                "p2p_only": f.p2p != nil, "accepted": f.accepted, "open_connections": f.pipes.count,
                                "failed_connections": f.failedRemote]
        if f.localPort != 0 {
            d["local_port"] = Int(f.localPort)
            if f.state.holdsListener { d["address"] = "127.0.0.1:\(f.localPort)" }
        }
        if case let .failed(r, revivable) = f.state { d["failed_reason"] = r; d["restarts_on_foreground"] = revivable }
        if let e = f.lastError { d["last_error"] = e }
        if let p = f.lastPath { d["last_path"] = p }
        return d
    }

    // MARK: Resolve

    private func resolve(_ r: Resolved, timeout: Double, done: @escaping (Reply) -> Void) {
        let (desc, p2pOnly) = (r.desc, r.p2p != nil)
        let c = NWConnection(to: r.endpoint, using: Self.remoteParameters(p2p: r.p2p))
        var finished = false
        var lastError: NWError?
        let started = Date()
        func finish(_ r: Reply) {
            guard !finished else { return }
            finished = true
            c.cancel()
            done(r)
        }
        c.stateUpdateHandler = { state in
            switch state {
            case .ready:
                var d: [String: Any] = ["target": desc, "connected": true, "p2p_only": p2pOnly,
                                        "seconds": Date().timeIntervalSince(started)]
                d["path"] = Self.pathInfo(c)
                finish(.success(d))
            case .waiting(let e):
                lastError = e
                if case .posix(.ECONNREFUSED) = e { finish(.failure(Self.failure(e, while: "connect"))) }
            case .failed(let e): finish(.failure(Self.failure(e, while: "connect")))
            default: break
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + timeout) {
            if let e = lastError { finish(.failure(Self.failure(e, while: "connect"))); return }
            finish(.failure(.init(code: "not_available", message: "No connection within \(timeout) s.", exitCode: 4)))
        }
    }

    // MARK: Lifecycle

    private func transition(_ a: Advert, _ e: PeerBridgeRules.ItemEvent) {
        let before = a.state
        a.state = PeerBridgeRules.next(a.state, e, inBackground: suspensionCaused)
        logChange(a.id, "\(a.type) '\(a.requestedName)' -> 127.0.0.1:\(a.guestPort)", before, a.state)
        if case .failed(let r, _) = a.state { a.lastError = r }
        if !a.state.holdsListener {
            let (l, open) = (a.listener, Array(a.pipes.values))
            a.listener = nil
            a.pipes = [:]
            teardown(l, open)
        }
    }

    private func transition(_ f: Forward, _ e: PeerBridgeRules.ItemEvent) {
        let before = f.state
        f.state = PeerBridgeRules.next(f.state, e, inBackground: suspensionCaused)
        let target = (f.desc["service"] as? String).map { "'\($0)' (\(f.desc["type"] as? String ?? "?"))" }
            ?? "\(f.desc["host"] as? String ?? "?"):\(f.desc["port"] as? Int ?? 0)"
        logChange(f.id, "127.0.0.1:\(f.localPort) -> \(target)\(f.p2p.map { " via \($0.name)" } ?? "")", before, f.state)
        if case .failed(let r, _) = f.state { f.lastError = r }
        if !f.state.holdsListener {
            let (l, open) = (f.listener, Array(f.pipes.values))
            f.listener = nil
            f.pipes = [:]
            teardown(l, open)
        }
    }

    private func logChange(_ id: String, _ what: String, _ before: PeerBridgeRules.ItemState, _ after: PeerBridgeRules.ItemState) {
        guard before != after else { return }
        let bg = inBackground ? " (app in background)" : ""
        switch after {
        case let .failed(reason, revivable):
            Self.logger.warning("[PeerBridge] \(id) \(what): \(before.label) -> failed\(bg): \(reason)\(revivable ? "; restarts on foreground" : "")")
        default:
            Self.logger.info("[PeerBridge] \(id) \(what): \(before.label) -> \(after.label)\(bg)")
        }
    }

    /// The caller has already detached `listener` and `pipes` from the item:
    /// a nil `listener` makes the cancelled listener's state callback a
    /// no-op, and each pipe's close callback removes itself from the item's
    /// `pipes`, which must not be mid-mutation here.
    private func teardown(_ listener: NWListener?, _ pipes: [Pipe]) {
        if listener != nil {   // [FIX-261107-01] Diagnostics only.
            NetCancelLog.note(.sessionEnd, site: "PeerBridge.teardown", detail: "nwlistener pipes=\(pipes.count)")
        }
        listener?.cancel()
        pipes.forEach { $0.close(nil) }
    }

    private func enteredForeground() {
        inBackground = false
        foregroundedAt = Date()
        adverts.values.forEach(restart)
        forwards.values.forEach(restart)
    }

    /// A failure that arrives after the foreground notification but was
    /// caused by the suspension (see `resumeGrace`) restarts at once, since
    /// no further foreground event will come for it.
    private func restartIfResumed(_ a: Advert) {
        guard !inBackground, adverts[a.id] === a else { return }
        restart(a)
    }

    private func restartIfResumed(_ f: Forward) {
        guard !inBackground, forwards[f.id] === f else { return }
        restart(f)
    }

    private func restart(_ a: Advert) {
        let before = a.state
        transition(a, .enteredForeground)
        if before != a.state, a.state == .starting { startAdvert(a, done: nil) }
    }

    private func restart(_ f: Forward) {
        let before = f.state
        transition(f, .enteredForeground)
        if before != f.state, f.state == .starting {
            // Same port, so a guest that saved the address keeps using it.
            startForward(f, port: NWEndpoint.Port(rawValue: f.localPort) ?? .any, done: nil)
        }
    }

    /// [FEAT-261019-10] Local discovery was turned off: close every
    /// advertisement and forward now.
    func closeAll(reason: String) {
        queue.async { [self] in
            guard !adverts.isEmpty || !forwards.isEmpty else { return }
            if case .success(let d) = stop(nil) {
                Self.logger.info("[PeerBridge] \(reason): closed \(d["count"] ?? 0) advertisement(s)/forward(s)")
            }
        }
    }

    private func stop(_ id: String?) -> Reply {
        let ids = id.map { [$0] } ?? Array(adverts.keys) + Array(forwards.keys)
        var stopped: [String] = []
        for i in ids {
            if let a = adverts.removeValue(forKey: i) { transition(a, .stop); stopped.append(i) }
            else if let f = forwards.removeValue(forKey: i) { transition(f, .stop); stopped.append(i) }
        }
        if let id, stopped.isEmpty {
            return .failure(PeerBridgeRules.invalid("No advertisement or forward has id '\(id)'. Run `minis-bonjour list`."))
        }
        return .success(["stopped": stopped.sorted(), "count": stopped.count])
    }

    private func listData() -> [String: Any] {
        let a = adverts.values.sorted { $0.id < $1.id }.map(advertData)
        let f = forwards.values.sorted { $0.id < $1.id }.map(forwardData)
        return ["advertisements": a, "forwards": f, "declared_types": declaredTypes, "app_in_background": inBackground]
    }

    // MARK: Pipe

    /// Copies bytes both ways between two connections, one read at a time
    /// (the next read waits for the previous send, so a slow side slows the
    /// other instead of buffering without bound).
    ///
    /// Ending: an orderly end on one side (a FIN, `isComplete`) is passed on
    /// as an orderly end to the other, after every byte before it. Bytes that
    /// arrive together with an error are still delivered first. The pair is
    /// cancelled only after both directions have ended and both final sends
    /// were processed, plus a short linger: cancelling while the last bytes
    /// were still queued cut the tail off (measured: 3 MB through a slow
    /// reader arrived as ~1 MB, and 300 KB over AWDL as 260 KB).
    final class Pipe {
        private let a: NWConnection, b: NWConnection
        private let aName: String, bName: String
        private let queue: DispatchQueue
        private var onClose: ((Pipe, String?) -> Void)?
        var onReady: (() -> Void)?
        private var endedDirections = 0
        private var readyCount = 0
        private var lastWaiting: String?

        /// `aName` / `bName` label the two sides in error messages.
        init(_ a: NWConnection, _ aName: String, _ b: NWConnection, _ bName: String,
             queue: DispatchQueue, onClose: @escaping (Pipe, String?) -> Void) {
            self.a = a; self.b = b; self.aName = aName; self.bName = bName
            self.queue = queue; self.onClose = onClose
        }

        /// How long the far side may take to connect, including time spent
        /// in `waiting` (refused, no route), before the pair is closed.
        static let connectTimeout: TimeInterval = 15
        /// Time given to the last bytes and FINs after both directions ended.
        static let linger: TimeInterval = 2
        /// How long a connection whose state failed may keep handing out
        /// buffered bytes before the pair is closed anyway.
        static let failedGrace: TimeInterval = 10

        private func name(_ c: NWConnection) -> String { c === a ? aName : bName }

        func start() {
            for c in [a, b] {
                c.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        self.readyCount += 1
                        if self.readyCount == 2 {
                            self.onReady?()
                            self.pump(self.a, self.b)
                            self.pump(self.b, self.a)
                        }
                    case .failed(let e):
                        // The state can turn failed while bytes the peer sent
                        // before closing are still unread (measured: ENETDOWN
                        // from a loopback server that closed while the guest
                        // read slowly). Closing here dropped them, so leave
                        // it to the pending receive/send on this connection,
                        // which still return those bytes and then the error;
                        // close only if nothing does.
                        let reason = "\(self.name(c)): \(e)"
                        self.queue.asyncAfter(deadline: .now() + Self.failedGrace) { [weak self] in
                            guard let self, self.endedDirections < 2 else { return }
                            self.close(reason)
                        }
                    case .waiting(let e):
                        self.lastWaiting = "\(self.name(c)): \(e)"
                        // Refused is a definite answer, unlike no route yet.
                        if case .posix(.ECONNREFUSED) = e { self.close(self.lastWaiting) }
                    default: break
                    }
                }
                c.start(queue: queue)
            }
            // `waiting` retries forever on its own; give up so the other
            // side's socket is closed instead of hanging open.
            queue.asyncAfter(deadline: .now() + Self.connectTimeout) { [weak self] in
                guard let self, self.readyCount < 2 else { return }
                self.close(self.lastWaiting ?? "not connected within \(Int(Self.connectTimeout)) s")
            }
        }

        private func pump(_ from: NWConnection, _ to: NWConnection) {
            from.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
                guard let self, self.onClose != nil else { return }
                let after = { [weak self] in
                    guard let self, self.onClose != nil else { return }
                    if let error { self.close("receive from \(self.name(from)): \(error)") }
                    else if isComplete { self.endDirection(to) }
                    else { self.pump(from, to) }
                }
                guard let data, !data.isEmpty else { after(); return }
                to.send(content: data, completion: .contentProcessed { [weak self] err in
                    guard let self, self.onClose != nil else { return }
                    if let err { self.close("send to \(self.name(to)): \(err)"); return }
                    after()
                })
            }
        }

        /// One direction ended in order: pass the FIN on to `to`.
        private func endDirection(_ to: NWConnection) {
            to.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                guard let self, self.onClose != nil else { return }
                self.endedDirections += 1
                guard self.endedDirections == 2 else { return }
                self.queue.asyncAfter(deadline: .now() + Self.linger) { [weak self] in self?.close(nil) }
            })
        }

        func close(_ error: String?) {
            guard let cb = onClose else { return }
            // Drop both callbacks: they hold the owning item, and the item
            // holds this pipe until `cb` removes it.
            onClose = nil
            onReady = nil
            a.cancel(); b.cancel()
            cb(self, error)
        }
    }
}

// MARK: - ObjC entry point

@objc public final class PeerBridgeOffloadBridge: NSObject {
    /// Runs `minis-bonjour <args>` and answers with
    /// `{ok: true, action, data}` or `{ok: false, action, code, message, exit}`.
    @objc public static func run(args: [String], completion: @escaping (NSDictionary) -> Void) {
        switch PeerBridgeRules.parse(args) {
        case .failure(let f):
            completion(failureDict(f, action: args.first { !$0.hasPrefix("-") } ?? "list"))
        case .success(let cmd):
            let action = actionName(cmd)
            // [FEAT-261019-10] Read from UserDefaults on each command: the
            // bridge queue cannot reach NetworkHub (main actor), and commands
            // are rare. Before the first unlock this reads the default (on).
            if !NetworkSettings.load().bonjourEnabled && !PeerBridgeRules.allowedWhileDisabled(cmd) {
                completion(failureDict(PeerBridgeRules.disabled, action: action))
                return
            }
            PeerBridge.shared.run(cmd) { reply in
                switch reply {
                case .success(let data): completion(["ok": true, "action": action, "data": data])
                case .failure(let f): completion(failureDict(f, action: action))
                }
            }
        }
    }

    private static func failureDict(_ f: PeerBridgeRules.Failure, action: String) -> NSDictionary {
        ["ok": false, "action": action, "code": f.code, "message": f.message, "exit": Int(f.exitCode)]
    }

    private static func actionName(_ c: PeerBridgeRules.Command) -> String {
        switch c {
        case .types: return "types"
        case .list: return "list"
        case .browse: return "browse"
        case .advertise: return "advertise"
        case .connect: return "connect"
        case .resolve: return "resolve"
        case .stop: return "stop"
        }
    }
}
