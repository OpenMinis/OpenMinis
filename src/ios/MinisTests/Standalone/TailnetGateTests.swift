#!/usr/bin/env swift
// [FIX-261019-29] With Tailscale switched on but not logged in, every
// provider request still went through the local SOCKS entry (route=direct,
// "tailnet split"). Once iOS reclaimed that entry's listener during a
// suspension, all models failed with -1004 while the browser and shell
// worked. A node that cannot reach the tailnet must not pull direct traffic
// through the entry, and the foreground health check must really connect.
//
// Compiles the REAL TailscaleStatus block of NetworkHub.swift together with
// NetworkSettings.swift and NetworkSessionFactory.swift, and checks:
//   [1] TailscaleStatus.tailnetUsable per backend state
//   [2] the snapshot NetworkHub publishes: direct routes skip the entry while
//       logged out, keep it while logged in; proxy routes keep it either way
//   [3] source guards in NetworkHub: what is published, republish on change,
//       the foreground probe and its restart path
//
// Run: swift TailnetGateTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let hubSrc = source("Agent/Network/NetworkHub.swift")
guard let a = hubSrc.range(of: "// BEGIN tailscale-status"),
      let b = hubSrc.range(of: "// END tailscale-status") else {
    print("❌ tailscale-status markers not found"); exit(1)
}
let statusBlock = String(hubSrc[a.lowerBound..<b.upperBound])

// Source guards run here, against the file on disk.
var guardFailures = 0
func guardCheck(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { guardFailures += 1 }
}
print("▶️  3. NetworkHub source guards")
guardCheck("publishRuntime gates tailscaleEnabled on tailnetUsable",
           hubSrc.contains("tailscaleEnabled: s.wantsNode && tailscale.tailnetUsable"))
guardCheck("a change of tailnetUsable republishes the runtime",
           hubSrc.contains("oldValue.tailnetUsable != tailscale.tailnetUsable") && hubSrc.contains("didSet"))
guardCheck("foreground health check probes the entry",
           hubSrc.contains("checkHealth(reason: \"foreground\", probe: true)"))
guardCheck("a refused probe stops the entry so apply() opens a new listener",
           hubSrc.contains("!Self.entryAnswers(port: port)") && hubSrc.contains("try? TailscaleNode.shared.stopEntry()"))
guardCheck("the health check refreshes the node status",
           hubSrc.contains("if settings.wantsNode { refreshStatus() }"))
guardCheck("a just-started node is looked at again",
           hubSrc.contains("asyncAfter(deadline: .now() + 3) { NetworkHub.shared.refreshStatus() }"))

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

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
func status(_ state: String, running: Bool = true) -> TailscaleStatus {
    TailscaleStatus(json: ["running": running, "backendState": state])
}

print("▶️  1. tailnetUsable")
for st in ["NeedsLogin", "NeedsMachineAuth", "Stopped"] {
    check("\(st) -> not usable", !status(st).tailnetUsable)
}
for st in ["Running", "Starting", "NoState", ""] {
    check("\(st.isEmpty ? "(empty)" : st) while running -> usable (do not bypass a node that may be logged in)", status(st).tailnetUsable)
}
check("node not running -> not usable", !status("Running", running: false).tailnetUsable)
check("default TailscaleStatus() -> not usable", !TailscaleStatus().tailnetUsable)

print("\n▶️  2. what reaches the entry")
// Mirrors NetworkHub.publishRuntime.
func snapshot(_ s: NetworkSettings, _ ts: TailscaleStatus) -> NetworkRuntime.Snapshot {
    var snap = NetworkRuntime.Snapshot()
    snap.port = 58744; snap.password = "pw"
    snap.tailscaleEnabled = s.wantsNode && ts.tailnetUsable
    snap.defaultRoute = s.defaultRoute
    snap.tagRoutes = s.tagRoutes
    return snap
}
var on = NetworkSettings()
on.tailscaleEnabled = true
let prov = "prov:ADD330ED"
do {
    let out = snapshot(on, status("NeedsLogin"))
    check("10-19 case: Tailscale on, logged out, route direct -> provider goes direct", out.endpoint(for: prov) == nil)
    check("…browser goes direct", out.endpoint(for: "browser") == nil)
    check("…shell goes direct", out.endpoint(for: "shell") == nil)
    check("…backup goes direct", out.endpoint(for: "backup") == nil)
    check("…but the entry still runs (needsEntry), ready for the login", on.needsEntry)
}
do {
    let inn = snapshot(on, status("Running"))
    check("logged in -> direct routes still split tailnet traffic through the entry", inn.endpoint(for: prov) != nil)
}
do {
    var p = on
    p.providerRoutes[String(prov.dropFirst(5))] = "proxy:p1"
    let out = snapshot(p, status("NeedsLogin"))
    check("logged out, provider routed to a proxy -> still through the entry", out.endpoint(for: prov) != nil)
}
do {
    var off = on
    off.routingEnabled = false
    check("master switch off -> direct whatever the node says", snapshot(off, status("Running")).endpoint(for: prov) == nil)
}

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
"""#

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tailnet-gate-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let files: [(String, String)] = [("Stub.swift", stub), ("Status.swift", "import Foundation\n" + statusBlock), ("main.swift", main)]
for (n, c) in files { try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }
let real = ["Agent/Network/NetworkSettings.swift", "Agent/Network/NetworkSessionFactory.swift"].map { iosRoot.appendingPathComponent($0).path }
let bin = dir.appendingPathComponent("t").path

func run(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}
let rc = run("/usr/bin/xcrun", ["swiftc", "-target", "arm64-apple-macos15", "-o", bin] + real + files.map { dir.appendingPathComponent($0.0).path })
guard rc == 0 else { print("❌ compile failed"); exit(1) }
print("")
let code = run(bin, [])
exit(code == 0 && guardFailures == 0 ? 0 : 1)
