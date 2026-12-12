#!/usr/bin/env swift
// [FIX-261107-13] An iPhone 11 turned iCloud sync off at 15:17:35
// ("v2 enabled flag set to false", "[SyncCore] stopped", sync.status
// disabled), yet at 16:02 it was still applying fetched pages
// ("handleFetchedZoneChanges source=app-fetch", ~1,400 mergeSessionFile lines
// a minute). stop() only set `syncEngine = nil`; a full-history fetch already
// in flight holds the engine, keeps paging, and every page reached SyncCore.
//
//   [1] stop() cancels the engine's operations (CKSyncEngine.cancelOperations)
//   [2] a fetched page is applied only when it comes from the current engine;
//       a stopped engine (current == nil) or a replaced one is dropped
//
// Run: swift SyncStopCancelsFetchTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let transport = (try? String(contentsOf: ios.appendingPathComponent("Agent/Sync/V2/ICloudSharedZoneTransport.swift"), encoding: .utf8)) ?? ""
func between(_ s: String, _ begin: String, _ end: String) -> String? {
    guard let b = s.range(of: begin), let e = s.range(of: end, range: b.upperBound..<s.endIndex) else { return nil }
    return String(s[b.upperBound..<e.lowerBound])
}

print("▶️  [2] which engine's page is applied (shipping rule)")
guard let rule = between(transport, "// BEGIN CurrentEngineRule\n", "// END CurrentEngineRule") else {
    print("❌ CurrentEngineRule block not found"); exit(1)
}
let tests = #"""
final class Engine {}
let a = Engine(), b = Engine()
let ia = ObjectIdentifier(a), ib = ObjectIdentifier(b)
var failures = 0
func check(_ label: String, _ ok: Bool) { print(ok ? "  ✅ \(label)" : "  ❌ \(label)"); if !ok { failures += 1 } }
check("the running engine's page: applied", R.isCurrentEngine(ia, current: ia))
check("after stop (no engine): dropped", !R.isCurrentEngine(ia, current: nil))
check("after a reset to a new engine: the old one's page is dropped", !R.isCurrentEngine(ia, current: ib))
withExtendedLifetime((a, b)) {}
exit(failures == 0 ? 0 : 1)
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("stopfetch-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! ("import Foundation\nenum R {\n" + rule + "\n}\n" + tests).write(to: main, atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swift", main.path]
try! proc.run(); proc.waitUntilExit()
if proc.terminationStatus != 0 { failures += 1 }

print("\n▶️  wiring")
if let stop = between(transport, "    func stop() async {", "\n    }\n") {
    let nilOut = stop.range(of: "syncEngine = nil")
    let cancel = stop.range(of: "await engine.cancelOperations()")
    check("[1] stop() keeps the engine, clears the property, then cancels its operations",
          stop.contains("let engine = syncEngine") && nilOut != nil && cancel != nil && nilOut!.lowerBound < cancel!.lowerBound)
    check("[1] the poll timer is still cancelled", stop.contains("recentFetchTimer?.cancel()"))
} else { check("stop() found", false) }
if let ev = between(transport, "case .fetchedRecordZoneChanges(let zoneChanges):", "case .sentRecordZoneChanges") {
    check("[2] the event records which engine sent it (the handleEvent parameter)", ev.contains("let from = ObjectIdentifier(syncEngine)"))
    let guardR = ev.range(of: "guard Self.isCurrentEngine(from, current: self.syncEngine.map(ObjectIdentifier.init)) else {")
    let apply = ev.range(of: "self.handleFetchedZoneChanges(zoneChanges)")
    check("[2] the page is applied only after the current-engine check", guardR != nil && apply != nil && guardR!.lowerBound < apply!.lowerBound)
} else { check("fetchedRecordZoneChanges case found", false) }
check("the engine is assigned right after it is created (boot-time pages pass the check)",
      transport.contains("let engine = CKSyncEngine(config)\n        self.syncEngine = engine"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
