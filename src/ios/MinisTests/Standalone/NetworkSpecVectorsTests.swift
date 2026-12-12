#!/usr/bin/env swift
// [FEAT-261021-14 G7] iOS against the shared Settings > Network spec
// (src/shared/network): every settings_vectors.json case decodes, through the
// REAL NetworkSettings.swift, to the spec's defaults plus the case's values.
// (The routing vectors are checked against the Go router in
// deps/rclone-mobile/nethub/spec_vectors_test.go.)
//
// Run: swift NetworkSpecVectorsTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let vectors = iosRoot.deletingLastPathComponent().appendingPathComponent("shared/network/settings_vectors.json")

let main = #"""
import Foundation
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "  ❌ \(l)"); if !ok { fails += 1 } }
let raw = try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let file = try! JSONSerialization.jsonObject(with: raw) as! [String: Any]
let defaults = file["defaults"] as! [String: Any]
func value(_ s: NetworkSettings, _ key: String) -> Any? {
    switch key {
    case "routingEnabled": return s.routingEnabled
    case "defaultRoute": return s.defaultRoute
    case "scopes": return s.scopes
    case "providerRoutes": return s.providerRoutes
    case "proxies": return s.proxies.count
    case "tailscaleEnabled": return s.tailscaleEnabled
    case "hostname": return s.hostname
    case "acceptRoutes": return s.acceptRoutes
    case "exitNodeIP": return s.exitNodeIP as Any? ?? NSNull()
    default: return nil
    }
}
func same(_ a: Any?, _ b: Any?) -> Bool {
    if a is NSNull, b is NSNull { return true }
    guard let a, let b else { return false }
    return (a as AnyObject).isEqual(b as AnyObject)
}
CHECK("Swift defaults are the spec's defaults", defaults.allSatisfy { same(value(NetworkSettings(), $0.key), $0.value) })
for c in file["cases"] as! [[String: Any]] {
    let name = c["name"] as! String
    guard let s = try? JSONDecoder().decode(NetworkSettings.self, from: Data((c["json"] as! String).utf8)) else {
        CHECK("\(name): decodes", false); continue
    }
    let want = defaults.merging(c["want"] as! [String: Any]) { _, new in new }
    let bad = want.filter { !same(value(s, $0.key), $0.value) }.map(\.key)
    CHECK("\(name)\(bad.isEmpty ? "" : " (differs: \(bad.sorted()))")", bad.isEmpty)
}
exit(fails == 0 ? 0 : 1)
"""#
let stub = "import Foundation\nstruct AppLogger { init(category: String) {}; func info(_ s: String) {}; func warning(_ s: String) {}; func error(_ s: String) {} }\n"
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("net-spec-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
for (n, c) in [("Stub.swift", stub), ("main.swift", main)] {
    try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8)
}
func run(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}
let bin = dir.appendingPathComponent("t").path
let real = ["Agent/Network/NetworkSettings.swift", "Agent/Network/NetworkSessionFactory.swift"].map { iosRoot.appendingPathComponent($0).path }
guard run("/usr/bin/xcrun", ["swiftc", "-target", "arm64-apple-macos15", "-o", bin] + real +
          ["Stub.swift", "main.swift"].map { dir.appendingPathComponent($0).path }) == 0 else {
    print("❌ compile failed"); exit(1)
}
let rc = run(bin, [vectors.path])
print(rc == 0 ? "ALL PASSED" : "FAILED")
exit(rc)
