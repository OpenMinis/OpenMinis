#!/usr/bin/env swift
// [FEAT-261020-07] The iSH shell's transparent TCP forwarding, app side.
//
//   [1] LocalNetworks (cut from ShellTransparentNet.swift and compiled
//       as-is): CIDRs from address + netmask, IPv6 text as Go prints it,
//       link-local / host routes / bad masks skipped, and the live
//       getifaddrs list of this machine parses back as prefixes.
//   [2] Contract with the rest of the module (source checks):
//       - the entry comes from the same NetworkRuntime snapshot as the
//         shell's proxy variables, and is unconfigured without an entry;
//       - the route lists come from Go (MinisNetHookRoutes), not from a
//         Swift copy of Decide, and Direct is not special-cased away;
//       - fail_closed only with an exit node and only when the user asked
//         for it (NetworkSettings.exitNodeFailClosed, off by default);
//       - [T-xnet-stage2] the snapshot carries UDP prefixes, the shell's
//         nameservers (its resolv.conf) and dns_intercept, all from Go;
//       - sync runs on runtime publish (entry restart = new port), on the
//         health check and on Tailscale status changes;
//       - the proxy variables (FEAT-261020-04) are still injected.
//
// The prefix lists themselves are tested in Go:
// deps/rclone-mobile/nethub/hookroutes_test.go (go test ./nethub).
//
// Run: swift ShellTransparentNetTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let src = source("Agent/Network/ShellTransparentNet.swift")
guard let a = src.range(of: "// BEGIN local-networks"),
      let b = src.range(of: "// END local-networks", range: a.upperBound..<src.endIndex) else {
    print("❌ local-networks block not found"); exit(1)
}
let block = String(src[a.upperBound..<b.lowerBound])
var failures = 0
func check(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "  ❌ \(l)"); if !ok { failures += 1 } }

print("[1] LocalNetworks")
let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
func v6(_ s: String) -> [UInt8] {
    var a = in6_addr(); inet_pton(AF_INET6, s, &a)
    return withUnsafeBytes(of: &a) { Array($0) }
}
CHECK("Wi-Fi /24", LocalNetworks.prefix(address: [10, 17, 41, 33], netmask: [255, 255, 255, 0]) == "10.17.41.0/24")
CHECK("hotspot /28", LocalNetworks.prefix(address: [172, 20, 10, 1], netmask: [255, 255, 255, 240]) == "172.20.10.0/28")
CHECK("broad /8", LocalNetworks.prefix(address: [10, 9, 8, 7], netmask: [255, 0, 0, 0]) == "10.0.0.0/8")
CHECK("host route /32 skipped", LocalNetworks.prefix(address: [10, 0, 0, 1], netmask: [255, 255, 255, 255]) == nil)
CHECK("zero mask skipped", LocalNetworks.prefix(address: [10, 0, 0, 1], netmask: [0, 0, 0, 0]) == nil)
CHECK("non-contiguous mask skipped", LocalNetworks.prefix(address: [10, 0, 0, 1], netmask: [255, 0, 255, 0]) == nil)
CHECK("length mismatch skipped", LocalNetworks.prefix(address: [10, 0, 0, 1], netmask: [255, 255]) == nil)
CHECK("IPv6 /64 as Go prints it", LocalNetworks.prefix(address: v6("2001:db8:1:2:aa:bb:cc:dd"), netmask: v6("ffff:ffff:ffff:ffff::")) == "2001:db8:1:2::/64")
CHECK("IPv6 zero run in the middle", LocalNetworks.prefix(address: v6("fd00:0:0:5::1"), netmask: v6("ffff:ffff:ffff:ffff::")) == "fd00:0:0:5::/64")
CHECK("IPv6 single zero group not compressed", LocalNetworks.prefix(address: v6("2001:db8:0:1:2:3:4:5"), netmask: v6("ffff:ffff:ffff:ffff:ffff:ffff:ffff::")) == "2001:db8:0:1:2:3:4:0/112")
CHECK("IPv4 link-local skipped", LocalNetworks.prefix(address: [169, 254, 3, 4], netmask: [255, 255, 0, 0]) == nil)
CHECK("IPv6 link-local skipped", LocalNetworks.prefix(address: v6("fe80::1"), netmask: v6("ffff:ffff:ffff:ffff::")) == nil)
let live = LocalNetworks.current()
print("    live: \\(live)")
CHECK("live list: every entry is a/b with b in range", live.allSatisfy { s in
    let p = s.split(separator: "/"); guard p.count == 2, let n = Int(p[1]) else { return false }
    return n > 0 && n < (s.contains(":") ? 128 : 32)
})
CHECK("live list: no loopback, no link-local", !live.contains { $0.hasPrefix("127.") || $0.hasPrefix("fe80") || $0.hasPrefix("169.254.") })
exit(fails == 0 ? 0 : 1)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("xnet-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let main = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("t").path
try? harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", main.path, "-o", bin])
check("block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (st, out) = run(bin, []); print(out, terminator: "")
    check("checks pass", st == 0 && !out.contains("❌"))
}

print("[2] contract")
let hub = source("Agent/Network/NetworkHub.swift")
let shell = source("Agent/Network/NetworkShellEnvironment.swift")
let executor = source("iSH/ISHShellExecutor.m")
let kernel = source("iSH/ISHKernel.m")
check("entry from NetworkRuntime's snapshot, as the proxy variables",
      src.contains("let snap = NetworkRuntime.shared.snapshot") && shell.contains("let snapshot = NetworkRuntime.shared.snapshot"))
check("authenticates as the shell tag with a connection id",
      src.contains("username: tag, password: snap.password, appendConnID: true") && src.contains("let tag = NetworkScope.shell.tag"))
check("no entry -> unconfigured (port 0)", src.contains("xnetConfigureEntryPort(0, username: tag, password: nil"))
check("route lists come from Go, not a Swift Decide", src.contains("TailscaleNode.shared.hookRoutes(tag: tag") && !src.contains(".direct"))
let settingsSrc = source("Agent/Network/NetworkSettings.swift")
check("fail_closed only for an exit node, only when asked",
      src.contains("let failClosed = exitNodeFailClosed && state.route == \"tailscale\" && state.everything")
      && settingsSrc.contains("var exitNodeFailClosed = false") && !src.contains("failClosed: true"))
check("exit node DNS off by default, sent to Go",
      settingsSrc.contains("var exitNodeDNS = false") && hub.contains("\"exitNodeDNS\": s.exitNodeDNS"))
check("stage 2 snapshot from Go with the shell's nameservers",
      src.contains("resolvers = ISHKernel.xnetGuestResolvers()")
      && src.contains("TailscaleNode.shared.hookRoutes(tag: tag, localNetworks: local, resolvers: resolvers)")
      && src.contains("udpHook: udpHook, resolvers: dnsResolvers"))
check("kernel wrapper uses ish_xnet_set_routes2", kernel.contains("int err = ish_xnet_set_routes2(&r);"))
check("switch follows the entry", src.contains("state.override ?? (port != nil)"))
check("sync on runtime publish (entry restart)", hub.contains("ShellTransparentNet.shared.sync(reason: \"runtime gen="))
check("sync on the health check", hub.contains("ShellTransparentNet.shared.sync(reason: \"health check"))
check("sync on Tailscale status changes", hub.contains("ShellTransparentNet.shared.syncSoon(reason: \"tailscale status\")"))
check("proxy variables still injected (FEAT-261020-04)", executor.contains("[MinisNetworkShellEnvironment proxyVariables]"))
check("kernel wrapper passes dns_intercept=false (stage 2)", kernel.contains("ish_xnet_set_routes(generation, h, hook.count, e, exempt.count, false,"))
check("logs never carry the password",
      !src.split(separator: "\n").contains { $0.contains("xnetLogger") && $0.contains("password") })
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
