#!/usr/bin/env swift
// [FIX-261019-18] The mount writability probe must not run on the main thread.
//
// 7 MetricKit reports (1.16 (3)/(4), iOS 27.2): 0x8BADF00D "scene-update
// watchdog transgression". The main thread was blocked in
// MountedFoldersManager.probeWritable - a coordinated write + delete on a
// provider folder - called from the foreground handler, or was caught running
// the main-queue work queued behind it. The probe needs a live provider, so
// these are source pins on the shipping code:
//   [1] refreshWritability() hands the probe to a detached task
//   [2] one probe per mount at a time
//   [3] the result is applied on the main actor, and only for the URL probed
//
// Run: swift MountWritabilityOffMainTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}

let src = source("Views/Settings/MountedFoldersManager.swift")
guard let start = src.range(of: "    func refreshWritability(id: UUID) {"),
      let end = src.range(of: "    func refreshAllWritability() {") else {
    print("❌ refreshWritability() not found"); exit(1)
}
let fn = String(src[start.lowerBound..<end.lowerBound])

print("▶️  1. the probe runs off the main thread")
let detached = fn.range(of: "Task.detached(priority: .utility) {")
let probe = fn.range(of: "let writable = Self.probeWritable(at: url)")
check("refreshWritability starts a detached task", detached != nil)
check("…and probes inside it", detached != nil && probe != nil && detached!.upperBound < probe!.lowerBound)
check("exactly one probe call in the refresh path", fn.components(separatedBy: "probeWritable(").count == 2)

print("\n▶️  2. one probe per mount")
check("in-flight set claimed before starting", fn.contains("writabilityProbesInFlight.insert(id).inserted else { return }"))
check("released when the result lands", fn.contains("writabilityProbesInFlight.remove(id)"))

print("\n▶️  3. the result")
check("applied back on the main actor", fn.contains("await self.applyWritability(id: id, url: url, writable: writable, seconds: seconds)"))
check("dropped when the mount's active URL changed", fn.contains("guard activeURLs[id] == url,"))

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
