#!/usr/bin/env swift
// [FIX-261019-30] A proxy or Tailscale that keeps failing shows a banner that
// opens its setting. The Go entry logs "[Net][Alert]" / "[Net][Recovered]"
// (deps/rclone-mobile/nethub/exitalert.go); the app parses those lines.
//
// Compiles the REAL NetworkAlertEvent block of NetworkAlertCenter.swift and
// checks:
//   [1] parsing the exact lines exitalert.go writes (proxy, tailscale,
//       recovered), err with spaces and "=", unknown / malformed lines
//   [2] source guards: the Go format the parser relies on, the log callback
//       feeding the center, banner suppression rules, the deep link and the
//       settings pages that let the user stop using it
//
// Run: swift NetworkAlertTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repoRoot = iosRoot.deletingLastPathComponent().deletingLastPathComponent()
func source(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
func ios(_ rel: String) -> String { source(iosRoot.appendingPathComponent(rel)) }

let centerSrc = ios("Agent/Network/NetworkAlertCenter.swift")
guard let a = centerSrc.range(of: "// BEGIN network-alert-event"),
      let b = centerSrc.range(of: "// END network-alert-event") else {
    print("❌ network-alert-event markers not found"); exit(1)
}
let block = String(centerSrc[a.lowerBound..<b.upperBound])

var guardFailures = 0
func guardCheck(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { guardFailures += 1 }
}
print("▶️  2. source guards")
let goSrc = source(repoRoot.appendingPathComponent("deps/rclone-mobile/nethub/exitalert.go"))
guardCheck("Go writes the alert line the parser reads",
           goSrc.contains(#""[Net][Alert] %s failures=%d stage=%s class=%s%s err=%s""#)
           && goSrc.contains(#""exit=proxy id=""#) && goSrc.contains(#""exit=tailscale""#)
           && goSrc.contains(#""[Net][Recovered] %s""#))
guardCheck("Go alerts after 3 failures", goSrc.contains("const AlertAfter = 3"))
let node = ios("Agent/Network/TailscaleNode.swift")
guardCheck("the Go log callback feeds the center", node.contains("NetworkAlertCenter.ingest(logLine: text)"))
guardCheck("no banner while offline, for unused subjects or snoozed ones",
           centerSrc.contains("if !online {") && centerSrc.contains("guard Self.inUse(e.subject, s) else { return }")
           && centerSrc.contains("snoozedUntil[e.subject], until > Date()"))
guardCheck("recovery clears the banner", centerSrc.contains("if banner?.subject == e.subject { banner = nil }"))
guardCheck("tap opens the proxy editor / Tailscale page",
           centerSrc.contains(".proxyDetail(proxyId: id)") && centerSrc.contains("pendingSettingsTarget = .tailscale"))
guardCheck("the banner floats over the app (ContentView)",
           ios("Views/ContentView/ContentView.swift").contains(".overlay(alignment: .top) { NetworkAlertBanner() }"))
let sheet = ios("Views/Settings/SettingsSheet.swift")
guardCheck("Settings routes .proxyDetail to the proxies page with the editor open",
           sheet.contains("navPath.append(SettingsDestination.proxyDetail(proxyId: id))")
           && sheet.contains("NetworkSettingsView(page: .proxies, initialEditProxyId: proxyId)"))
guardCheck("minis://settings/proxy?id= deep link",
           ios("Shared/DeepLinkRouter.swift").contains("coord.pendingSettingsTarget = .proxyDetail(proxyId: id)"))
let view = ios("Agent/Network/NetworkSettingsView.swift")
guardCheck("proxy editor offers Stop Using This Proxy", view.contains("hub.stopUsingProxy(proxy.id)"))
guardCheck("Tailscale page explains the failure", view.contains("alerts.failing[.tailscale]"))
let hub = ios("Agent/Network/NetworkHub.swift")
guardCheck("stopUsingProxy resets default, scopes and provider routes",
           hub.contains("func stopUsingProxy") && hub.contains("s.providerRoutes.removeValue(forKey: k)"))
let catalog = ios("Localizable.xcstrings")
guardCheck("banner strings are localized",
           ["Proxy “%@” keeps failing", "Tailscale keeps failing",
            "%lld connections in a row failed (%@). Tap to choose whether to keep using it.",
            "Stop Using This Proxy"].allSatisfy { catalog.contains("\"\($0)\"") })

let main = #"""
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

print("▶️  1. parsing")
// As written by exitalert.go and forwarded by the log callback.
let proxy = NetworkAlertEvent.parse("[Net][Alert] exit=proxy id=6F1C-22 failures=3 stage=proxy-connect class=refused name=Office_proxy err=dial tcp 10.0.0.2:8080: connect: connection refused")
check("proxy alert parsed", proxy?.subject == .proxy(id: "6F1C-22") && proxy?.recovered == false)
check("…failures / stage / class", proxy?.failures == 3 && proxy?.stage == "proxy-connect" && proxy?.failureClass == "refused")
check("…err keeps its spaces and colons", proxy?.detail == "dial tcp 10.0.0.2:8080: connect: connection refused")

let ts = NetworkAlertEvent.parse("2026-10-19 21:00:00.000 Minis[1:2] [Tailscale] [INFO] [Net][Alert] exit=tailscale failures=3 stage=tailnet class=timeout err=i/o timeout")
check("tailscale alert parsed even with a log prefix", ts?.subject == .tailscale && ts?.failures == 3 && ts?.failureClass == "timeout")

let eq = NetworkAlertEvent.parse("[Net][Alert] exit=proxy id=p failures=4 stage=proxy-handshake class=proxy-auth err=proxy CONNECT a=b:443: 407 x=y")
check("'=' inside err does not become a field", eq?.detail == "proxy CONNECT a=b:443: 407 x=y" && eq?.failureClass == "proxy-auth")

check("proxy recovered", NetworkAlertEvent.parse("[Net][Recovered] exit=proxy id=6F1C-22") == NetworkAlertEvent(subject: .proxy(id: "6F1C-22"), recovered: true))
check("tailscale recovered", NetworkAlertEvent.parse("[Net][Recovered] exit=tailscale")?.subject == .tailscale)

check("other [Net] lines ignored", NetworkAlertEvent.parse("[Net][Proxy] c0001 FAIL stage=proxy-connect via=proxy:x") == nil)
check("unknown exit ignored", NetworkAlertEvent.parse("[Net][Alert] exit=direct failures=3") == nil)
check("proxy without id ignored", NetworkAlertEvent.parse("[Net][Alert] exit=proxy failures=3 err=x") == nil)
check("empty err ok", NetworkAlertEvent.parse("[Net][Alert] exit=tailscale failures=3 stage=tailnet class=other err=")?.detail == "")

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
"""#

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("net-alert-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let files: [(String, String)] = [("Event.swift", "import Foundation\n" + block), ("main.swift", main)]
for (n, c) in files { try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }
let bin = dir.appendingPathComponent("t").path

func run(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}
let rc = run("/usr/bin/xcrun", ["swiftc", "-target", "arm64-apple-macos15", "-o", bin] + files.map { dir.appendingPathComponent($0.0).path })
guard rc == 0 else { print("❌ compile failed"); exit(1) }
print("")
let code = run(bin, [])
exit(code == 0 && guardFailures == 0 ? 0 : 1)
