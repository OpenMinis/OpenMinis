#!/usr/bin/env swift
// [FEAT-261108-01] OpenMinis/OpenMinis#508: an optional self-hosted Tailscale
// coordination server (Headscale). Empty = Tailscale's own server, as before.
//
//   [1] TailscaleControlServer.normalize accepts and refuses exactly what the
//       Go side (tsnet.NormalizeControlURL, controlurl_test.go) does
//   [2] the node gets the setting before every start; the default "" is
//       passed through unchanged (zero change for existing users)
//   [3] a change signs out, stops the node and deletes its state BEFORE the
//       new value is saved and the node restarts; an unchanged value does
//       nothing
//   [4] the setting decodes as "" from settings saved before it existed
//   [5] minis-config exposes network.tailscale.controlURL
//
// Run: swift TailscaleControlServerTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ begin: String, _ end: String) -> String? {
    guard let b = s.range(of: begin), let e = s.range(of: end, range: b.upperBound..<s.endIndex) else { return nil }
    return String(s[b.upperBound..<e.lowerBound])
}
let settings = source("Agent/Network/NetworkSettings.swift")
guard let block = between(settings, "// BEGIN TailscaleControlServer\n", "// END TailscaleControlServer") else {
    print("❌ TailscaleControlServer block not found"); exit(1)
}

let tests = #"""
var failures = 0
func check(_ label: String, _ ok: Bool) { print(ok ? "  ✅ \(label)" : "  ❌ \(label)"); if !ok { failures += 1 } }
print("▶️  [1] the same cases as the Go test")
let ok: [String: String] = [
    "": "", "   ": "",
    "https://headscale.example.com": "https://headscale.example.com",
    " https://Headscale.Example.com/ ": "https://headscale.example.com",
    "HTTPS://hs.example.com:8443": "https://hs.example.com:8443",
    "https://example.com/headscale/": "https://example.com/headscale",
    "https://controlplane.tailscale.com": "",
    "https://login.tailscale.com/": "",
    "https://LOGIN.tailscale.com": "",
]
for (input, want) in ok.sorted(by: { $0.key < $1.key }) {
    let got = TailscaleControlServer.normalize(input)
    check("accepts \(input.debugDescription) -> \(want.debugDescription)", got == .success(want))
}
let bad: [(String, TailscaleControlServer.Problem)] = [
    ("http://headscale.example.com", .notHTTPS),
    ("headscale.example.com", .invalid),
    ("ftp://x.example.com", .notHTTPS),
    ("https://", .invalid),
    ("https://user:pw@hs.example.com", .extraParts),
    ("https://hs.example.com/?a=1", .extraParts),
    ("https://hs.example.com/#x", .extraParts),
    ("not a url", .invalid),
]
for (input, why) in bad {
    check("refuses \(input.debugDescription) (\(why))", TailscaleControlServer.normalize(input) == .failure(why))
}
exit(failures == 0 ? 0 : 1)
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tscontrol-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! ("import Foundation\n" + block + "\n" + tests).write(to: main, atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swift", main.path]
try! proc.run(); proc.waitUntilExit()
if proc.terminationStatus != 0 { failures += 1 }

print("\n▶️  wiring")
let node = source("Agent/Network/TailscaleNode.swift")
if let start = between(node, "func start(authKey: String?, hostname: String) throws {", "\n    }\n") {
    let set = start.range(of: "MinisTsSetControlURL(")
    let go = start.range(of: "MinisTsStart(")
    check("[2] the control server is set before every MinisTsStart", set != nil && go != nil && set!.lowerBound < go!.lowerBound)
    check("[2] it is the stored setting, passed through as is", start.contains("let control = NetworkSettings.load().controlURL"))
} else { check("TailscaleNode.start found", false) }
let hub = source("Agent/Network/NetworkHub.swift")
if let sw = between(hub, "func setControlServer(_ raw: String) throws -> Bool {", "struct ControlServerError") {
    check("[3] an unchanged value changes nothing", sw.contains("guard normalized != settings.controlURL else { return false }"))
    let steps = ["TailscaleNode.shared.logout()", "TailscaleNode.shared.stop()", "removeItem(at: TailscaleNode.stateDirectory)",
                 "$0.controlURL = normalized", "self.apply(restartNode: true)"]
    let idx = steps.map { sw.range(of: $0)?.lowerBound }
    check("[3] sign out, stop, delete state, then save and restart (in that order)",
          !idx.contains(where: { $0 == nil }) && zip(idx, idx.dropFirst()).allSatisfy { $0! < $1! })
    check("[3] the exit node of the old tailnet is forgotten", sw.contains("$0.exitNodeIP = nil"))
} else { check("setControlServer found", false) }
check("[4] older saved settings decode as the official server",
      settings.contains("controlURL = try c.decodeIfPresent(String.self, forKey: .controlURL) ?? \"\"")
      && settings.contains("    var controlURL = \"\"\n"))
let fields = source("Agent/Network/NetworkConfigFields.swift")
check("[5] minis-config network.tailscale.controlURL goes through setControlServer",
      fields.contains("path: \"network.tailscale.controlURL\"") && fields.contains("try NetworkHub.shared.setControlServer(s)"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
