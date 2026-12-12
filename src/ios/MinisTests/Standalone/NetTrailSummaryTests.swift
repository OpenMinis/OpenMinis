#!/usr/bin/env swift
// [FIX-261024-06] NetTrail's crash-breadcrumb summaries: compiles the
// shipping pathSummary / taskSummary blocks from Agent/Network/NetTrail.swift.
//
//   [1] system proxy settings -> VPN tunnel and proxy kinds
//   [2] hosts -> provider short names, "lo", or an 8-hex hash, never the host
//   [3] connection summary and remote address classes (fake-IP, loopback)
//
// Run: swift NetTrailSummaryTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let source = (try? String(contentsOf: iosRoot.appendingPathComponent("Agent/Network/NetTrail.swift"), encoding: .utf8)) ?? ""
func block(_ name: String) -> String {
    guard let b = source.range(of: "    // BEGIN \(name)\n"),
          let e = source.range(of: "    // END \(name)", range: b.upperBound..<source.endIndex) else {
        print("❌ block \(name) not found"); exit(1)
    }
    return String(source[b.upperBound..<e.lowerBound])
}
let program = """
import Foundation
import Network
enum CrashBreadcrumbs {
    static func hash8(_ value: String) -> String {
        var h: UInt32 = 2166136261
        for b in value.utf8 { h ^= UInt32(b); h = h &* 16777619 }
        return String(format: "%08x", h)
    }
}
enum NetTrail {
\(block("pathSummary"))
\(block("taskSummary"))
}

""" + #"""
var failures = 0
func check(_ label: String, _ ok: Bool) { print(ok ? "  ✅ \(label)" : "  ❌ \(label)"); if !ok { failures += 1 } }
print("[1] proxy / VPN")
let none = NetTrail.proxySummary([:])
check("no settings: no VPN, no proxy", !none.vpn && none.kinds.isEmpty)
let surge = NetTrail.proxySummary(["HTTPEnable": 1, "HTTPSEnable": 1, "ProxyAutoConfigEnable": 0,
                                   "__SCOPED__": ["utun3": [:], "en0": [:]]])
check("utun scoped = VPN", surge.vpn)
check("http + https on, pac off", surge.kinds == ["http", "https"])
check("en0 alone is not a VPN", !NetTrail.proxySummary(["__SCOPED__": ["en0": [:]]]).vpn)
check("pac and socks", NetTrail.proxySummary(["ProxyAutoConfigEnable": 1, "SOCKSEnable": 1]).kinds == ["pac", "socks"])
print("[2] host labels")
check("api.anthropic.com -> anthropic", NetTrail.hostLabel("api.anthropic.com") == "anthropic")
check("api.openai.com -> openai", NetTrail.hostLabel("API.OpenAI.com") == "openai")
check("generativelanguage.googleapis.com -> google", NetTrail.hostLabel("generativelanguage.googleapis.com") == "google")
check("127.0.0.1 -> lo", NetTrail.hostLabel("127.0.0.1") == "lo")
check("nil -> none", NetTrail.hostLabel(nil) == "none")
let custom = NetTrail.hostLabel("relay.my-private-host.example")
check("a custom host is hashed: \(custom)", custom.hasPrefix("h:") && custom.count == 10 && !custom.contains("example"))
check("a look-alike suffix is not a provider", NetTrail.hostLabel("notopenai.com").hasPrefix("h:"))
print("[3] connection")
check("h2 via proxy, reused, TLS 1.3, fake IP",
      NetTrail.connectionSummary(protocolName: "h2", proxy: true, reused: true, tls: 0x0304, remote: "198.18.0.12")
          == "h2 px1 re1 t13 fake")
check("http/1.1 direct, new, TLS 1.2, v4",
      NetTrail.connectionSummary(protocolName: "http/1.1", proxy: false, reused: false, tls: 0x0303, remote: "104.18.2.3")
          == "h1 px0 re0 t12 v4")
check("unknown everything", NetTrail.connectionSummary(protocolName: nil, proxy: false, reused: false, tls: nil, remote: nil)
          == "? px0 re0 t- -")
check("198.19.x is fake too", NetTrail.remoteClass("198.19.255.1") == "fake")
check("loopback entry", NetTrail.remoteClass("127.0.0.1") == "lo")
check("v6", NetTrail.remoteClass("2606:4700::1") == "v6")
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
"""#
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nettrail-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! program.write(to: file, atomically: true, encoding: .utf8)
let run = Process()
run.executableURL = URL(fileURLWithPath: "/usr/bin/env")
run.arguments = ["swift", file.path]
try! run.run()
run.waitUntilExit()
exit(run.terminationStatus)
