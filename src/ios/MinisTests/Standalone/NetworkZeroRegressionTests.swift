#!/usr/bin/env swift
// [T-net-hardening] Settings > Network must not change networking that
// worked before, and must fall back to direct when it cannot route.
//
// Compiles the REAL sources - Agent/Network/NetworkSettings.swift,
// NetworkSessionFactory.swift and the ShellProxyVariables block of
// NetworkShellEnvironment.swift - with a one-line AppLogger stub, for the
// host, and checks:
//   [1] unconfigured app: no tag gets an endpoint; apply() leaves a
//       URLSessionConfiguration byte-for-byte as it was; plain() IS
//       URLSession.shared; the shell gets no variables
//   [2] route resolution: follow-default, provider override, unknown tag,
//       Tailscale on with a direct route
//   [3] fallback / kill switch: entry gone (port nil) -> cached sessions are
//       rebuilt direct; the master switch turns off entry and node
//   [4] upgrade: settings saved by an older build (no routingEnabled /
//       providerRoutes) or "{}" decode to the defaults
//   [5] generation only moves when something changed
//
// Run: swift NetworkZeroRegressionTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let shellSrc = source("Agent/Network/NetworkShellEnvironment.swift")
guard let a = shellSrc.range(of: "// BEGIN shell-proxy-variables"),
      let b = shellSrc.range(of: "// END shell-proxy-variables") else {
    print("❌ shell-proxy-variables markers not found"); exit(1)
}
let shellBlock = String(shellSrc[a.lowerBound..<b.upperBound])

let stub = """
import Foundation
struct AppLogger {
    init(category: String) {}
    func info(_ s: String) {}
    func warning(_ s: String) {}
    func error(_ s: String) {}
}
"""

let main = #"""
import Foundation
import Network

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

func fingerprint(_ c: URLSessionConfiguration) -> String {
    var parts: [String] = [
        "req=\(c.timeoutIntervalForRequest)", "res=\(c.timeoutIntervalForResource)",
        "cache=\(c.requestCachePolicy.rawValue)", "cookies=\(c.httpShouldSetCookies)",
        "pipelining=\(c.httpShouldUsePipelining)", "maxConn=\(c.httpMaximumConnectionsPerHost)",
        "cellular=\(c.allowsCellularAccess)", "waits=\(c.waitsForConnectivity)",
        "proxyDict=\(String(describing: c.connectionProxyDictionary))",
        "headers=\(String(describing: c.httpAdditionalHeaders))",
        "protocols=\(c.protocolClasses?.count ?? -1)",
        "tlsMin=\(c.tlsMinimumSupportedProtocolVersion.rawValue)",
    ]
    if #available(macOS 14.0, iOS 17.0, *) { parts.append("proxies=\(c.proxyConfigurations.count)") }
    return parts.joined(separator: " ")
}

let tags = ["default", "shell", "browser", "mcp", "backup", "prov:EB15E0AE", "anything"]

print("▶️  1. unconfigured app = exactly as before")
do {
    let snap = NetworkRuntime.shared.snapshot
    check("no tag gets an endpoint", tags.allSatisfy { snap.endpoint(for: $0) == nil })
    for make in [URLSessionConfiguration.default, URLSessionConfiguration.ephemeral] {
        let c = make
        c.timeoutIntervalForRequest = 600
        let before = fingerprint(c)
        let ep = NetworkSessionFactory.apply(c, tag: "prov:EB15E0AE")
        check("apply() returns nil and changes nothing (\(before.prefix(12))…)", ep == nil && fingerprint(c) == before)
    }
    check("plain() is URLSession.shared itself", NetworkSessionFactory.plain(tag: "mcp") === URLSession.shared)
    let s1 = NetworkSessionFactory.session("t-shared", tag: "prov:x", make: { .default })
    let s2 = NetworkSessionFactory.session("t-shared", tag: "prov:x", make: { .default })
    check("cached session reused while nothing changes", s1 === s2)
    var fp = ""
    if #available(macOS 14.0, iOS 17.0, *) { fp = "\(s1.configuration.proxyConfigurations.count)" }
    check("cached session has no proxy", fp == "" || fp == "0")
    check("shell gets no variables", ShellProxyVariables.make(socksURL: snap.endpoint(for: "shell")?.url, httpURL: snap.endpoint(for: "shell")?.httpURL, routeIsDirect: snap.route(for: "shell") == .direct).isEmpty)
    check("settings default: routing on, nothing needs the entry or node",
          NetworkSettings().routingEnabled && !NetworkSettings().needsEntry && !NetworkSettings().wantsNode)
}

print("\n▶️  2. route resolution")
do {
    var snap = NetworkRuntime.Snapshot()
    snap.port = 50000; snap.password = "pw"; snap.defaultRoute = "proxy:p1"
    snap.tagRoutes = ["shell": "direct", "browser": "default", "prov:A": "tailscale", "prov:B": "direct"]
    check("default route proxy -> unknown tag routed", snap.endpoint(for: "anything") != nil)
    check("follow-default scope routed", snap.endpoint(for: "browser") != nil)
    check("direct scope, Tailscale off -> no entry", snap.endpoint(for: "shell") == nil)
    check("provider override tailscale -> entry", snap.endpoint(for: "prov:A") != nil)
    check("provider override direct, Tailscale off -> no entry", snap.endpoint(for: "prov:B") == nil)
    snap.tailscaleEnabled = true
    check("Tailscale on -> even direct routes use the entry (tailnet split)", snap.endpoint(for: "prov:B") != nil)
    check("route() resolves follow-default", snap.route(for: "browser") == .proxy("p1"))
    check("…and keeps direct", snap.route(for: "shell") == .direct)
    let ep = snap.endpoint(for: "shell")!
    check("shell stays without variables on a direct route even with Tailscale on",
          ShellProxyVariables.make(socksURL: ep.url, httpURL: ep.httpURL, routeIsDirect: snap.route(for: "shell") == .direct).isEmpty)
    check("no http front -> endpoint has no httpURL", ep.httpURL == nil)
    snap.httpPort = 50002
    let hep = snap.endpoint(for: "shell")!
    check("http front -> httpURL is http://shell:<pw>@127.0.0.1:<httpPort>", hep.httpURL == "http://shell:pw@127.0.0.1:50002")
    let v = ShellProxyVariables.make(socksURL: hep.url, httpURL: hep.httpURL, routeIsDirect: false)
    check("routed shell gets 8 variables: socks5h ALL_PROXY, http HTTP(S)_PROXY, no_proxy",
          v.count == 8 && v["ALL_PROXY"]!.hasPrefix("socks5h://shell:") && v["HTTPS_PROXY"]!.hasPrefix("http://shell:") && v["NO_PROXY"] == "localhost,127.0.0.1,::1")
}

print("\n▶️  3. fallback to direct / kill switch")
do {
    var on = NetworkRuntime.Snapshot()
    on.port = 50001; on.password = "pw"; on.defaultRoute = "proxy:p1"
    NetworkRuntime.shared.publish(on)
    let gen1 = NetworkRuntime.shared.snapshot.generation
    let routed = NetworkSessionFactory.session("t-shared", tag: "prov:x", make: { .default })
    var routedProxies = -1
    if #available(macOS 14.0, iOS 17.0, *) { routedProxies = routed.configuration.proxyConfigurations.count }
    check("routed session points at the entry", routedProxies == 1 || routedProxies == -1)
    check("plain() is no longer .shared when routed", NetworkSessionFactory.plain(tag: "mcp") !== URLSession.shared)
    NetworkRuntime.shared.publish(on)
    check("same snapshot -> same generation", NetworkRuntime.shared.snapshot.generation == gen1)
    // Entry died / kill switch: the hub publishes port = nil.
    var off = on; off.port = nil; off.password = ""
    NetworkRuntime.shared.publish(off)
    check("generation moved", NetworkRuntime.shared.snapshot.generation == gen1 + 1)
    let rebuilt = NetworkSessionFactory.session("t-shared", tag: "prov:x", make: { .default })
    var rebuiltProxies = 0
    if #available(macOS 14.0, iOS 17.0, *) { rebuiltProxies = rebuilt.configuration.proxyConfigurations.count }
    check("cached session rebuilt, now direct", rebuilt !== routed && rebuiltProxies == 0)
    check("every tag direct again", tags.allSatisfy { NetworkRuntime.shared.snapshot.endpoint(for: $0) == nil })
    check("plain() back to URLSession.shared", NetworkSessionFactory.plain(tag: "mcp") === URLSession.shared)
    var s = NetworkSettings()
    s.tailscaleEnabled = true; s.defaultRoute = "proxy:p1"; s.scopes = ["shell": "tailscale"]
    check("configured settings need entry + node", s.needsEntry && s.wantsNode)
    s.routingEnabled = false
    check("master switch off: no entry, no node", !s.needsEntry && !s.wantsNode)
}

print("\n▶️  4. upgrade: older saved settings")
do {
    let old = #"{"tailscaleEnabled":true,"hostname":"x","acceptRoutes":false,"defaultRoute":"direct","scopes":{"shell":"tailscale"},"proxies":[]}"#
    let s = try? JSONDecoder().decode(NetworkSettings.self, from: Data(old.utf8))
    check("round-1 JSON decodes", s != nil)
    check("routingEnabled defaults to on", s?.routingEnabled == true)
    check("providerRoutes defaults to empty", s?.providerRoutes.isEmpty == true)
    check("existing values kept", s?.tailscaleEnabled == true && s?.scopes["shell"] == "tailscale" && s?.hostname == "x")
    let empty = try? JSONDecoder().decode(NetworkSettings.self, from: Data("{}".utf8))
    check("{} decodes to defaults", empty == NetworkSettings())
    let proxy = #"{"proxies":[{"id":"p","name":"","kind":"socks5","host":"h","port":1080,"username":"","bypass":[]}]}"#
    check("proxy record decodes", (try? JSONDecoder().decode(NetworkSettings.self, from: Data(proxy.utf8)))?.proxies.first?.host == "h")
}

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
"""#

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("net-zero-regression-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let files: [(String, String)] = [("Stub.swift", stub), ("Shell.swift", "import Foundation\n" + shellBlock), ("main.swift", main)]
for (n, c) in files { try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }
let real = ["Agent/Network/NetworkSettings.swift", "Agent/Network/NetworkSessionFactory.swift"].map { iosRoot.appendingPathComponent($0).path }
let bin = dir.appendingPathComponent("t").path

func run(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}
let rc = run("/usr/bin/xcrun", ["swiftc", "-target", "arm64-apple-macos15", "-o", bin] + real + files.map { dir.appendingPathComponent($0.0).path })
guard rc == 0 else { print("❌ compile failed"); exit(1) }
exit(run(bin, []))
