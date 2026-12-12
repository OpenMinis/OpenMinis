import Foundation
import Network

/// Settings > Network > Diagnose, and debug.net.diagnose.
///
/// Runs every check in pipeline order - settings, platform, OS network path,
/// local entry, each upstream proxy, DNS, a direct connection, then the
/// Tailscale node (state, MagicDNS, ping) - and reports each as pass / fail /
/// warn / skip with a reason. The text form is what "Copy" puts on the
/// pasteboard; it never contains the entry password, proxy passwords, the
/// auth key or the login URL.
enum NetworkDiagnostics {
    struct Item: Identifiable, Hashable {
        var id: String { name }
        let name: String
        let status: String   // pass | fail | warn | skip
        let detail: String
        let ms: Int
    }

    struct Report {
        let items: [Item]
        let runtime: [String: Any]
        let at: Date

        var text: String {
            var lines = ["Minis network diagnose \(ISO8601DateFormatter().string(from: at))"]
            for i in items {
                let mark = ["pass": "OK  ", "fail": "FAIL", "warn": "WARN", "skip": "SKIP"][i.status] ?? i.status
                lines.append("\(mark) \(i.name)\(i.ms > 0 ? " (\(i.ms) ms)" : ""): \(i.detail)")
            }
            if !runtime.isEmpty {
                let r = runtime.keys.sorted().map { "\($0)=\(runtime[$0].map { "\($0)" } ?? "")" }.joined(separator: " ")
                lines.append("runtime: \(r)")
            }
            return NetworkDiagnostics.redact(lines.joined(separator: "\n"))
        }
    }

    /// Belt and braces: strip anything secret-shaped before display / copy.
    static func redact(_ s: String) -> String {
        var out = s
        let patterns = [
            #"(socks5h?://[^:@\s]+:)[^@\s]+@"#,        // entry / proxy URLs with passwords
            #"(login\.tailscale\.com/a/)[A-Za-z0-9]+"#, // login link
            #"(tskey-[a-z]+-)[A-Za-z0-9-]+"#,            // auth keys
        ]
        for p in patterns {
            if let re = try? NSRegularExpression(pattern: p) {
                out = re.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1<redacted>")
            }
        }
        return out
    }

    @MainActor
    static func run() async -> Report {
        let hub = NetworkHub.shared
        let s = hub.settings
        let snap = NetworkRuntime.shared.snapshot
        var items: [Item] = []

        // 1. Settings / master switch.
        let names = Dictionary(uniqueKeysWithValues: s.proxies.map { ($0.id, $0.displayName) })
        func routeName(_ r: NetworkRoute) -> String {
            switch r {
            case .proxy(let id): return "proxy:\(names[id] ?? "missing")"
            default: return r.raw
            }
        }
        let scopes = NetworkScope.allCases.map { "\($0.rawValue)=\(routeName(s.resolved(s.route(for: $0))))" }.joined(separator: " ")
        items.append(Item(name: "settings",
                          status: s.routingEnabled ? "pass" : "warn",
                          detail: s.routingEnabled
                            ? "routing on; default=\(routeName(NetworkRoute(raw: s.defaultRoute))) \(scopes) providerOverrides=\(s.providerRoutes.count) tailscale=\(s.tailscaleEnabled ? "on" : "off") proxies=\(s.proxies.count)"
                            : "routing OFF (emergency direct): everything connects directly, the module is bypassed",
                          ms: 0))

        // 2. Platform.
        let osv = ProcessInfo.processInfo.operatingSystemVersion
        var proxyAPI = false
        if #available(iOS 17.0, *) { proxyAPI = true }
        items.append(Item(name: "platform",
                          status: proxyAPI ? "pass" : "warn",
                          detail: "iOS \(osv.majorVersion).\(osv.minorVersion).\(osv.patchVersion); "
                            + (proxyAPI ? "URLSession/WebKit proxy API available"
                                        : "iOS < 17: app requests and the browser cannot use routes (direct); shell and backup can"),
                          ms: 0))

        // 3. OS network path.
        let path = await currentPath()
        items.append(Item(name: "os-network",
                          status: path.status == .satisfied ? "pass" : "fail",
                          detail: "status=\(path.status) interfaces=\(path.availableInterfaces.map { "\($0.name)(\($0.type))" }.joined(separator: ","))"
                            + (path.isExpensive ? " expensive" : "") + (path.isConstrained ? " lowData" : ""),
                          ms: 0))

        // 4. Runtime view of the entry (what sessions use).
        let health = (try? await Task.detached { try TailscaleNode.shared.entryHealth() }.value) ?? [:]
        if let port = snap.port {
            let alive = health["alive"] as? Bool ?? false
            items.append(Item(name: "runtime",
                              status: alive ? "pass" : "fail",
                              detail: "sessions point at 127.0.0.1:\(port) gen=\(snap.generation); entry alive=\(alive) active=\(health["active"] ?? 0) connections=\(health["connections"] ?? 0) failures=\(health["failures"] ?? 0)"
                                + (alive ? "" : " — will be restarted by the health check; until then routed clients fail fast"),
                              ms: 0))
        } else {
            items.append(Item(name: "runtime", status: "skip",
                              detail: "no entry in use (gen=\(snap.generation)): every client connects directly, exactly as without the Network module",
                              ms: 0))
        }

        // 5. Go-side checks.
        let go = (try? await Task.detached { try TailscaleNode.shared.diagnose() }.value) ?? [:]
        for c in go["checks"] as? [[String: Any]] ?? [] {
            var status = c["status"] as? String ?? "?"
            var detail = c["detail"] as? String ?? ""
            let name = c["name"] as? String ?? "?"
            // The Go side cannot know what the user asked for: a node that is
            // not running is a failure when Tailscale is on in settings.
            if name == "tailscale", status == "skip", s.wantsNode {
                status = "fail"
                detail = "Tailscale is on in settings but the node is not running"
                    + (AppLifecycle.isProtectedDataAvailable ? (hub.lastError.map { " — last error: \($0)" } ?? "") : " — waiting for the device to be unlocked")
                    + "; non-tailnet traffic is unaffected"
            }
            if name == "entry", status == "skip", snap.port != nil {
                status = "fail"
                detail = "sessions still point at 127.0.0.1:\(snap.port!) but nothing listens there — restart requested"
            }
            items.append(Item(name: name, status: status, detail: detail, ms: (c["ms"] as? NSNumber)?.intValue ?? 0))
        }
        // 6. [FEAT-261020-07] The shell's transparent forwarding (iSH xnet).
        items.append(contentsOf: await ShellTransparentNet.shared.diagnoseItems())
        // A dead entry found here is restarted right away (no 30 s wait).
        if snap.port != nil, !(health["alive"] as? Bool ?? false) {
            hub.checkHealth(reason: "diagnose")
        }
        let report = Report(items: items, runtime: go["runtime"] as? [String: Any] ?? [:], at: Date())
        AppLogger(category: "Network").info("[Net] diagnose:\n\(report.text)")
        return report
    }

    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func first() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if done { return false }
            done = true
            return true
        }
    }

    private static func currentPath() async -> NWPath {
        await withCheckedContinuation { cont in
            let m = NWPathMonitor()
            let q = DispatchQueue(label: "com.openminis.network.diagnose")
            let once = ResumeOnce()
            m.pathUpdateHandler = { p in
                guard once.first() else { return }
                m.cancel()
                cont.resume(returning: p)
            }
            m.start(queue: q)
        }
    }
}
