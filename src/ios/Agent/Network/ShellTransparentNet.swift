import Foundation
import Network

private let xnetLogger = AppLogger(category: "Network")

/// [FEAT-261020-07] Keeps iSH's transparent TCP forwarding (deps/ish
/// fs/xnet.h, wrapped by ISHKernel (TransparentNet)) in step with Settings >
/// Network, so programs in the shell that ignore proxy variables - ssh, nc,
/// database clients, static binaries - reach what the "iSH Shell" scope's
/// route reaches. The proxy variables (NetworkShellEnvironment) stay: they
/// cover tools that resolve names through the entry, and Android.
///
/// What the kernel gets, all from the same state:
/// - the entry: NetworkRuntime's port and password, the same snapshot the
///   proxy variables come from; reconfigured whenever it changes (a restart
///   after the health check finds the entry dead gives a new port), and
///   unconfigured when there is no entry (routing off, nothing enabled).
/// - the route snapshot: nethub.HookRoutes (MinisNetHookRoutes) computes it
///   in Go from the same state Decide uses, so the two cannot drift. Tailnet
///   prefixes are hooked for every route, Direct included: Decide sends
///   tailnet destinations through the tailnet whatever the route, and a
///   Direct shell otherwise had no way to reach a subnet route at all. 0/0 is
///   hooked only for an exit node or an upstream proxy. The device's current
///   networks are exempt (computed here, from getifaddrs).
/// - the switch: on while the entry exists. With nothing to hook the kernel
///   passes every connect() through untouched.
///
/// Every call is cheap and deduplicated, so callers just call sync() when
/// anything may have changed: runtime publish, Tailscale status, health
/// check, network path change.
final class ShellTransparentNet: @unchecked Sendable {
    static let shared = ShellTransparentNet()

    /// What was last pushed, for the debug RPC and diagnose.
    struct State {
        var configured = false
        var enabled = false
        var generation: UInt64 = 0
        var route = ""
        var tailnet = false
        var everything = false
        var hook: [String] = []
        var exempt: [String] = []
        var selfAddrs: [String] = []
        var localNetworks: [String] = []
        // [T-xnet-stage2] UDP and DNS.
        var udpHook: [String] = []
        var resolvers: [String] = []
        var dnsIntercept = false
        var failClosed = false
        var lastError: String?
        var override: Bool?
    }

    private let queue = DispatchQueue(label: "com.openminis.network.xnet")
    // Queue-confined.
    private var state = State()
    private var entryKey = ""
    private var routesKey = ""
    private var switchPushed = false
    private var pathMonitor: NWPathMonitor?
    private var lastPathKey = ""
    /// The exit-node privacy settings (NetworkSettings.exitNodeFailClosed /
    /// exitNodeDNS), set by NetworkHub before each sync.
    private var exitNodeFailClosed = false
    private var exitNodeDNS = false

    private init() {}

    /// Reads the current state on the sync queue.
    var current: State { queue.sync { state } }

    func sync(reason: String) {
        queue.async { self.syncOnQueue(reason: reason) }
    }

    /// NetworkHub passes the exit-node privacy settings before each sync.
    func setExitNodePrivacy(failClosed: Bool, dns: Bool) {
        queue.async {
            self.exitNodeFailClosed = failClosed
            self.exitNodeDNS = dns
        }
    }

    /// The Go route cache refreshes every 5 s, so a Tailscale status change
    /// seen here can precede it: look again once it has caught up.
    func syncSoon(reason: String) {
        sync(reason: reason)
        queue.asyncAfter(deadline: .now() + 6) { self.syncOnQueue(reason: reason + " (settled)") }
    }

    /// debug.net.xparent: force the switch on / off, or nil = follow the entry.
    func setOverride(_ on: Bool?) {
        queue.sync {
            state.override = on
            syncOnQueue(reason: "debug override \(on.map { $0 ? "on" : "off" } ?? "auto")")
        }
    }

    private func syncOnQueue(reason: String) {
        let snap = NetworkRuntime.shared.snapshot
        let tag = NetworkScope.shell.tag
        let port = snap.password.isEmpty ? nil : snap.port

        // 1. The entry. The key holds the password only in memory, as
        //    NetworkRuntime does; it is never logged.
        let key = port.map { "\($0)|\(snap.password)" } ?? ""
        if key != entryKey {
            entryKey = key
            let err: Int32
            if let port {
                err = ISHKernel.xnetConfigureEntryPort(UInt16(port), username: tag, password: snap.password, appendConnID: true)
                xnetLogger.info("[Net][Xparent] app: entry configured (reason=\(reason)) err=\(err)")
            } else {
                err = ISHKernel.xnetConfigureEntryPort(0, username: tag, password: nil, appendConnID: false)
                xnetLogger.info("[Net][Xparent] app: entry unconfigured - no local entry (reason=\(reason)); the shell connects directly")
            }
            state.configured = port != nil && err == 0
            if err != 0 { state.lastError = "configure err=\(err)" }
        }
        updatePathMonitor(wanted: port != nil)

        // 2. The route snapshot. [T-xnet-stage2] The shell's nameservers
        //    (its /etc/resolv.conf, e.g. a system resolver at 198.18.0.4)
        //    go with it: port 53 of those is DNS - intercepted while the node
        //    is up (MagicDNS names resolve), never sent through an exit node
        //    as an ordinary destination (that resolver only exists here).
        var routes: [String: Any] = [:]
        var local: [String] = []
        var resolvers: [String] = []
        if port != nil {
            local = LocalNetworks.current()
            resolvers = ISHKernel.xnetGuestResolvers()
            routes = (try? TailscaleNode.shared.hookRoutes(tag: tag, localNetworks: local, resolvers: resolvers)) ?? [:]
        }
        let hook = routes["hook"] as? [String] ?? []
        let exempt = routes["exempt"] as? [String] ?? []
        let selfAddrs = routes["self"] as? [String] ?? []
        let udpHook = routes["udpHook"] as? [String] ?? []
        let dnsResolvers = routes["resolvers"] as? [String] ?? []
        let dnsIntercept = routes["dnsIntercept"] as? Bool ?? false
        state.localNetworks = local
        state.route = routes["route"] as? String ?? ""
        state.tailnet = routes["tailnet"] as? Bool ?? false
        state.everything = routes["everything"] as? Bool ?? false
        // Q3: fail closed only where going out directly would bypass an exit
        // node, and only when the user asked for it (off by default).
        let failClosed = exitNodeFailClosed && state.route == "tailscale" && state.everything
        let rkey = [hook, exempt, selfAddrs, udpHook, dnsResolvers].map { $0.joined(separator: ",") }.joined(separator: "|")
            + "|\(dnsIntercept)|\(failClosed)"
        if rkey != routesKey || state.generation == 0 {
            routesKey = rkey
            state.generation += 1
            let err = ISHKernel.xnetSetRoutesGeneration(state.generation, hook: hook, exempt: exempt,
                                                        udpHook: udpHook, resolvers: dnsResolvers,
                                                        dnsIntercept: dnsIntercept, selfAddrs: selfAddrs,
                                                        failClosed: failClosed)
            state.hook = hook
            state.exempt = exempt
            state.selfAddrs = selfAddrs
            state.udpHook = udpHook
            state.resolvers = dnsResolvers
            state.dnsIntercept = dnsIntercept
            state.failClosed = failClosed
            state.lastError = err == 0 ? nil : "set_routes err=\(err)"
            xnetLogger.info("[Net][Xparent] app: routes gen=\(state.generation) reason=\(reason) route=\(state.route.isEmpty ? "-" : state.route) tailnet=\(state.tailnet) everything=\(state.everything) hook=\(Self.brief(hook)) exempt=\(Self.brief(exempt)) udp=\(Self.brief(udpHook)) resolvers=\(Self.brief(dnsResolvers)) dns=\(dnsIntercept ? "intercept" : "direct") failClosed=\(failClosed) self=\(selfAddrs.count) err=\(err)")
        }

        // 3. The switch.
        let want = state.override ?? (port != nil)
        if want != state.enabled || !switchPushed {
            switchPushed = true
            ISHKernel.xnetSetEnabled(want)
            state.enabled = want
            xnetLogger.info("[Net][Xparent] app: switch \(want ? "on" : "off") (reason=\(reason)\(state.override == nil ? "" : ", debug override"))")
        }
    }

    /// Prefix lists for the log: all of them up to a dozen.
    private static func brief(_ list: [String]) -> String {
        guard list.count > 12 else { return "[" + list.joined(separator: " ") + "]" }
        return "[" + list.prefix(12).joined(separator: " ") + " +\(list.count - 12)]"
    }

    /// The device's networks change on a Wi-Fi join, a hotspot, a cable.
    private func updatePathMonitor(wanted: Bool) {
        if !wanted {
            pathMonitor?.cancel()
            pathMonitor = nil
            lastPathKey = ""
            return
        }
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let key = "\(path.status)|" + path.availableInterfaces.map(\.name).joined(separator: ",")
            guard key != self.lastPathKey else { return }
            let first = self.lastPathKey.isEmpty
            self.lastPathKey = key
            if !first { self.syncOnQueue(reason: "network path") }
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    // MARK: - Diagnose

    /// A MagicDNS name (this node's own) and a public one, for the DNS probe.
    private struct Box: @unchecked Sendable { let value: [String: Any] }

    private static func probeNames() -> [String] {
        let own = ((try? TailscaleNode.shared.status())?["dnsName"] as? String ?? "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return (own.isEmpty ? [] : [own]) + ["www.apple.com"]
    }

    /// The four shell-forwarding checks of Settings > Network > Diagnose.
    /// The UDP and DNS probes run off the main actor (they wait on the network).
    func diagnoseItems() async -> [NetworkDiagnostics.Item] {
        let s = current
        let st = ISHKernel.xnetStats()
        func n(_ k: String) -> UInt64 { st[k]?.uint64Value ?? 0 }
        var items: [NetworkDiagnostics.Item] = []

        let active = n("enabled") == 1 && n("configured") == 1 && n("hook_prefixes") > 0
        let hookStatus: String
        let hookDetail: String
        if n("supported") == 0 {
            hookStatus = "fail"
            hookDetail = "this iSH build cannot hook connections"
        } else if !s.configured && s.override == nil {
            hookStatus = "skip"
            hookDetail = "no local entry: the shell connects directly, exactly as without the Network module"
        } else if active {
            hookStatus = "pass"
            hookDetail = "gen=\(n("generation")) route=\(s.route) hook=\(n("hook_prefixes")) exempt=\(n("exempt_prefixes")) prefixes"
                + (s.everything ? " (all destinations: exit node or proxy)" : " (tailnet destinations)")
                + "; local networks direct: \(s.localNetworks.isEmpty ? "none" : s.localNetworks.joined(separator: " "))"
        } else if n("enabled") == 1 && n("configured") == 1 {
            hookStatus = "warn"
            hookDetail = "on, but nothing to forward: Tailscale is not connected and the shell route sends everything directly"
        } else {
            hookStatus = "fail"
            hookDetail = "enabled=\(n("enabled")) configured=\(n("configured")) although the entry exists"
                + (s.lastError.map { "; \($0)" } ?? "")
        }
        items.append(.init(name: "shell hook", status: hookStatus, detail: hookDetail, ms: 0))

        // Passive: the kernel's counters since launch. An active probe would
        // need a guest program and a reachable tailnet host.
        let fails = n("fail_refused") + n("fail_host_unreach") + n("fail_net_unreach") + n("fail_timeout")
            + n("fail_denied") + n("fail_other") + n("fail_entry")
        let tcpDetail = "since launch: forwarded \(n("hooked")) (DNS \(n("dns_tcp_hooked"))), connected \(n("connected")), failed \(fails)"
            + " (refused \(n("fail_refused")) host-unreach \(n("fail_host_unreach")) net-unreach \(n("fail_net_unreach")) timeout \(n("fail_timeout")) denied \(n("fail_denied")) entry \(n("fail_entry")) other \(n("fail_other")))"
            + ", cancelled \(n("cancelled")), pending \(n("pending")); entry unreachable \(n("entry_down_events"))x, went direct \(n("pass_entry_down"))x, refused (fail-closed) \(n("refused_closed"))x"
            + "; passed through: no-match \(n("pass_no_match")) exempt \(n("pass_exempt")) local \(n("pass_local")) bound \(n("pass_bound")) resolver \(n("pass_resolver"))"
            + "; UDP datagrams sent \(n("udp_sent")), received \(n("udp_received"))"
        let tcpStatus: String
        if !active {
            tcpStatus = "skip"
        } else if n("entry_down_events") > 0 || (fails > 0 && n("connected") == 0) {
            tcpStatus = "warn"
        } else {
            tcpStatus = "pass"
        }
        items.append(.init(name: "shell tcp", status: tcpStatus,
                           detail: n("hooked") == 0 && active ? "no connection forwarded yet; " + tcpDetail : tcpDetail, ms: 0))

        // [T-xnet-stage2] UDP: the relay path, checked now, and the kernel's
        // counters since launch.
        let udpCounters = "since launch: sent \(n("udp_sent")) (DNS \(n("udp_dns_sent"))), received \(n("udp_received")), dropped \(n("udp_dropped")), too big \(n("udp_too_big"))"
            + "; associations open \(n("udp_assoc_active")), opened \(n("udp_assoc_opened")), failed \(n("udp_assoc_failed")), renewed \(n("udp_assoc_renewed"))"
            + "; went direct: no-match \(n("udp_pass_no_match")) exempt \(n("udp_pass_exempt")) local \(n("udp_pass_local")) bound \(n("udp_pass_bound")) proxy-route \(n("udp_pass_proxy_route")) v6only \(n("udp_pass_v6only")) entry-down \(n("udp_pass_entry_down")); refused (fail-closed) \(n("udp_refused_closed"))"
        let udpOn = active && n("udp_hook_prefixes") > 0
        let wantsProbe = udpOn || (active && n("dns_intercept") == 1)
        let resolver = s.resolvers.first ?? ""
        let probe: [String: Any] = wantsProbe ? await Task.detached {
            Box(value: (try? TailscaleNode.shared.shellProbe(resolver: resolver, names: Self.probeNames())) ?? [:])
        }.value.value : [:]
        if !udpOn {
            items.append(.init(name: "shell udp", status: "skip",
                               detail: (active ? "nothing to forward: no UDP prefix (Tailscale not connected, or the route sends UDP directly); " : "forwarding off; ") + udpCounters, ms: 0))
        } else {
            let udp = probe["udp"] as? [String: Any] ?? [:]
            let ms = (udp["ms"] as? NSNumber)?.intValue ?? 0
            if let err = udp["error"] as? String {
                items.append(.init(name: "shell udp", status: "fail", detail: "relay round trip failed: \(err); " + udpCounters, ms: ms))
            } else {
                let warn = n("udp_assoc_failed") > 0 && n("udp_assoc_opened") == 0
                items.append(.init(name: "shell udp", status: warn ? "warn" : "pass",
                                   detail: "relay round trip ok; UDP prefixes \(n("udp_hook_prefixes"))\(s.everything && s.route == "tailscale" ? " (all destinations: exit node)" : " (tailnet destinations)"); " + udpCounters, ms: ms))
            }
        }

        // DNS: who answers the shell's lookups.
        let resolversText = s.resolvers.isEmpty ? "none" : s.resolvers.joined(separator: " ")
        if !active || n("dns_intercept") == 0 {
            items.append(.init(name: "shell dns", status: active ? "pass" : "skip",
                               detail: "not intercepted (Tailscale not connected): the shell asks its own DNS server (\(resolversText)) directly, as without the Network module; MagicDNS names do not resolve in it. Resolver port 53 is never sent through an exit node; went direct \(n("pass_resolver"))x", ms: 0))
        } else {
            let results = probe["dns"] as? [[String: Any]] ?? []
            var parts: [String] = []
            var failed = false, warned = false
            for (i, r) in results.enumerated() {
                let name = r["name"] as? String ?? "?"
                let via = r["via"] as? String ?? "?"
                let rule = r["rule"] as? String ?? ""
                if let err = r["error"] as? String {
                    parts.append("\(name) via \(via) (\(rule)) FAILED: \(err)")
                    if i == 0 { failed = true } else { warned = true }
                } else {
                    let answers = (r["answers"] as? NSNumber)?.intValue ?? 0
                    let rcode = r["rcode"] as? String ?? "?"
                    parts.append("\(name) via \(via) (\(rule)) \(rcode) \(answers) answer(s) in \((r["ms"] as? NSNumber)?.intValue ?? 0)ms")
                    if answers == 0 { if i == 0 { failed = true } else { warned = true } }
                }
            }
            if results.isEmpty { failed = true; parts.append("no probe result (no nameserver in the shell's resolv.conf?)") }
            items.append(.init(name: "shell dns", status: failed ? "fail" : (warned ? "warn" : "pass"),
                               detail: "intercepted; nameservers \(resolversText); exit node DNS \( queue.sync { exitNodeDNS } ? "on" : "off (other names go to the nameserver directly)"); "
                                + parts.joined(separator: "; ")
                                + "; since launch: DNS over TCP \(n("dns_tcp_hooked")), DNS datagrams \(n("udp_dns_sent"))", ms: 0))
        }
        return items
    }
}

// BEGIN local-networks
/// The networks the device is directly on (Wi-Fi, a cable, the hotspot it
/// serves), as CIDRs, for the forwarding exempt list. Point-to-point links
/// (cellular, VPN tunnels) are left out: they are not networks of
/// neighbours, and a carrier's address may sit inside Tailscale's range.
enum LocalNetworks {
    static func current() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var out: [String] = []
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let ifa = p {
            p = ifa.pointee.ifa_next
            let flags = Int32(ifa.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0,
                  flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0,
                  let addr = ifa.pointee.ifa_addr, let mask = ifa.pointee.ifa_netmask else { continue }
            let family = Int32(addr.pointee.sa_family)
            let bytes: (addr: [UInt8], mask: [UInt8])
            switch family {
            case AF_INET:
                bytes = (raw(addr, offset: 4, count: 4), raw(mask, offset: 4, count: 4))
            case AF_INET6:
                bytes = (raw(addr, offset: 8, count: 16), raw(mask, offset: 8, count: 16))
            default:
                continue
            }
            if let cidr = prefix(address: bytes.addr, netmask: bytes.mask), !out.contains(cidr) {
                out.append(cidr)
            }
        }
        return out
    }

    /// A netmask sockaddr can be shorter than its struct (sa_len stops after
    /// the last non-zero byte); the bytes past sa_len are zero.
    private static func raw(_ sa: UnsafeMutablePointer<sockaddr>, offset: Int, count: Int) -> [UInt8] {
        let available = max(0, min(count, Int(sa.pointee.sa_len) - offset))
        var out = [UInt8](repeating: 0, count: count)
        UnsafeRawPointer(sa).withMemoryRebound(to: UInt8.self, capacity: offset + available) { base in
            for i in 0..<available { out[i] = base[offset + i] }
        }
        return out
    }

    /// "a.b.c.0/24" or "x:y::/64" from an address and its netmask; nil for
    /// link-local addresses (never forwarded anyway), a zero or non-contiguous
    /// mask, or a host route (/32, /128: no neighbours).
    static func prefix(address: [UInt8], netmask: [UInt8]) -> String? {
        guard address.count == netmask.count, address.count == 4 || address.count == 16 else { return nil }
        if address.count == 16, address[0] == 0xfe, address[1] & 0xc0 == 0x80 { return nil }
        if address.count == 4, address[0] == 169, address[1] == 254 { return nil }
        var bits = 0
        var ended = false
        for b in netmask {
            for i in (0..<8).reversed() {
                if b & (1 << i) != 0 {
                    if ended { return nil }
                    bits += 1
                } else {
                    ended = true
                }
            }
        }
        guard bits > 0, bits < address.count * 8 else { return nil }
        let net = zip(address, netmask).map { $0 & $1 }
        if net.count == 4 {
            return net.map(String.init).joined(separator: ".") + "/\(bits)"
        }
        var groups: [String] = []
        for i in stride(from: 0, to: 16, by: 2) {
            groups.append(String(UInt16(net[i]) << 8 | UInt16(net[i + 1]), radix: 16))
        }
        // Compress the longest run of zero groups (RFC 5952), as Go prints it.
        var best = (start: -1, len: 0), run = (start: -1, len: 0)
        for (i, g) in groups.enumerated() {
            if g == "0" {
                run = run.start < 0 ? (i, 1) : (run.start, run.len + 1)
                if run.len > best.len { best = run }
            } else {
                run = (-1, 0)
            }
        }
        var text: String
        if best.len >= 2 {
            let head = groups[..<best.start].joined(separator: ":")
            let tail = groups[(best.start + best.len)...].joined(separator: ":")
            text = head + "::" + tail
        } else {
            text = groups.joined(separator: ":")
        }
        return text + "/\(bits)"
    }
}
// END local-networks
