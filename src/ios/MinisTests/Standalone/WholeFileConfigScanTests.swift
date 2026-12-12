#!/usr/bin/env swift
// [FIX-261107-25] (TEST-261107-03) On a V2 device SyncDirtyScanner saw
// provider-config.json's mtime move every 180 s (each inbound provider apply
// rewrites the downgrade mirror) and re-queued the whole-file ProviderConfigV2
// record, which then failed with CloudKit "record too large" (code 27) every
// time. T-icloud-drop-wholefile-producers had stopped every other V2-side
// producer of ProviderConfigV2 / EnvVarV2; the scanner was the one it missed.
//
//   [1] WholeFileConfigScan.isLive: the scan may queue the whole-file records
//       only while the V1 engine runs (V2 off, or a failed migration)
//   [2] it mirrors ChatStore.markDirty's "V1 paused" predicate
//   [3] scanConfigFiles takes its file list through the gate
//
// Compiles the shipping WholeFileConfigScan section and checks it, then pins
// the wiring in the source.
//
// Run: swift WholeFileConfigScanTests.swift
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

let scanner = source("Agent/Sync/SyncDirtyScanner.swift")
let dirty = source("Agent/Chat/ChatStore+SyncDirty.swift")
guard let section = between(scanner, "// BEGIN WholeFileConfigScan\n", "// END WholeFileConfigScan") else {
    print("❌ shipping WholeFileConfigScan section not found"); exit(1)
}

let tests = #"""
var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}
typealias S = WholeFileConfigScan
print("▶️  [1] when the scan may queue whole-file records")
check("V2 on, migration completed: off", !S.isLive(v2Enabled: true, migrationStatus: "completed"))
check("V2 on, migration in progress: off", !S.isLive(v2Enabled: true, migrationStatus: "in_progress"))
check("V2 on, migration pending: off", !S.isLive(v2Enabled: true, migrationStatus: "pending"))
check("V2 on, no status stored yet (reads as pending): off", !S.isLive(v2Enabled: true, migrationStatus: nil))
check("V2 on, migration failed (V1 keeps running): on", S.isLive(v2Enabled: true, migrationStatus: "failed"))
check("V2 off: on (V1 engine)", S.isLive(v2Enabled: false, migrationStatus: nil))
check("V2 off, stale completed status: on", S.isLive(v2Enabled: false, migrationStatus: "completed"))
print("▶️  files the V1 path still scans")
check("provider-config.json -> ProviderConfig", S.files.contains { $0.path == "MinisChat/provider-config.json" && $0.recordType == "ProviderConfig" })
check("env-vars.json -> EnvVar", S.files.contains { $0.path == "MinisChat/env-vars.json" && $0.recordType == "EnvVar" })
exit(failures == 0 ? 0 : 1)
"""#

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("WholeFileConfigScanTests-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let main = dir.appendingPathComponent("main.swift")
try! ("import Foundation\n" + section + "\n" + tests).write(to: main, atomically: true, encoding: .utf8)
let bin = dir.appendingPathComponent("t").path
let compile = Process()
compile.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
compile.arguments = ["swiftc", "-o", bin, main.path]
try! compile.run(); compile.waitUntilExit()
if compile.terminationStatus != 0 { print("❌ section does not compile"); exit(1) }
let run = Process()
run.executableURL = URL(fileURLWithPath: bin)
try! run.run(); run.waitUntilExit()
if run.terminationStatus != 0 { failures += 1 }

print("▶️  [2] mirrors ChatStore.markDirty's V1-paused predicate")
check("markDirty pauses V1 on v2Enabled && status != failed",
      dirty.contains(#"let v1Paused = v2Enabled && migStatus != "failed""#))
check("markDirty reads the same two keys",
      dirty.contains(#""cloudSync.v2.enabled""#) && dirty.contains(#""cloudSync.v2.migrationStatus") ?? "pending""#))
check("the gate reads the same two keys",
      scanner.contains(#"UserDefaults.standard.bool(forKey: "cloudSync.v2.enabled")"#)
      && scanner.contains(#"UserDefaults.standard.string(forKey: "cloudSync.v2.migrationStatus")"#))

print("▶️  [3] scanConfigFiles is gated")
let body = between(scanner, "private func scanConfigFiles() async {", "// [T-mcp-per-server-sync]") ?? ""
check("scanConfigFiles found", !body.isEmpty)
check("file list goes through WholeFileConfigScan.isLive", body.contains("WholeFileConfigScan.isLive(") && body.contains("? WholeFileConfigScan.files : []"))
check("no inline provider-config / env-vars list left", !body.contains(#"("MinisChat/provider-config.json""#) && !body.contains(#"("MinisChat/env-vars.json""#))
check("no unconditional ProviderConfig markDirty in the scanner",
      !scanner.contains(#"markDirty(recordType: "ProviderConfig""#))

print(failures == 0 ? "\n✅ all passed" : "\n❌ \(failures) failed")
exit(failures == 0 ? 0 : 1)
