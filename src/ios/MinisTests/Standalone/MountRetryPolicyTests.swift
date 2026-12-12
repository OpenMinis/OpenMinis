#!/usr/bin/env swift
// [T-mount-retry] GH #452
//
// After the launch pass, a mount that failed (timed out, resolve error,
// scope denied, contents unavailable) was never resolved again in that
// process: `didCompleteActivationPass` was set either way and nothing else
// asked. Failed mounts are now retried when the app comes back to the
// foreground and when the Mount External Folders page opens - at least
// `minInterval` apart per mount and at most `maxRetries` times per process,
// so a FileProvider that keeps failing cannot turn this into a retry storm.
// No timer, no polling.
//
// Compiles the shipping MountRetryPolicy block and checks the wiring.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'MountRetryPolicy*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let mfm = read("Views/Settings/MountedFoldersManager.swift")
let app = read("MinisApp.swift")
let settingsViewPath = (try? FileManager.default.subpathsOfDirectory(atPath: iosRoot.appendingPathComponent("Views/Settings").path))?
    .first { $0.hasSuffix("MountedFoldersSettingsView.swift") } ?? ""
let settingsView = read("Views/Settings/" + settingsViewPath)

guard let b = mfm.range(of: "// BEGIN MountRetryPolicy\n"),
      let e = mfm.range(of: "// END MountRetryPolicy", range: b.upperBound..<mfm.endIndex) else {
    print("❌ BEGIN/END MountRetryPolicy block not found in MountedFoldersManager.swift")
    exit(1)
}
let policy = String(mfm[b.upperBound..<e.lowerBound])

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
typealias P = MountRetryPolicy
let t0 = Date(timeIntervalSince1970: 1_000_000)
func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
let a = UUID(), b = UUID()

print("▶️  minimum interval")
var p = P()
p.noteAttempt(a, now: at(0))                       // the launch pass
check("not retried 3 s after the launch attempt", !p.allowsRetry(a, now: at(3)))
check("retried once minInterval has passed", p.allowsRetry(a, now: at(P.minInterval)))
p.noteAttempt(a, now: at(P.minInterval))
check("a foreground bounce right after a retry does not retry again", !p.allowsRetry(a, now: at(P.minInterval + 2)))
check("an entry never attempted is allowed", p.allowsRetry(b, now: at(1)))

print("\n▶️  retry cap")
var q = P()
q.noteAttempt(a, now: at(0))
var granted = 0
for i in 1...20 {
    let now = at(Double(i) * (P.minInterval + 1))
    if q.allowsRetry(a, now: now) { q.noteAttempt(a, now: now); granted += 1 }
}
check("at most maxRetries (\(P.maxRetries)) retries after the launch attempt, even over 20 opportunities",
      granted == P.maxRetries)
check("minInterval is at least 5 s and maxRetries is small", P.minInterval >= 5 && P.maxRetries <= 10)

print("\n▶️  success resets, forget clears")
var r = P()
r.noteAttempt(a, now: at(0))
for i in 1...P.maxRetries { r.noteAttempt(a, now: at(Double(i) * 100)) }
check("exhausted", !r.allowsRetry(a, now: at(10_000)))
r.noteSuccess(a)
check("a mount that worked and later fails again gets a fresh budget", r.allowsRetry(a, now: at(10_000)))
r.noteAttempt(b, now: at(0)); r.forget(b)
check("forget (mount removed) clears its history", r.allowsRetry(b, now: at(1)))
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mount-retry-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (policy + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swift", main.path]
try! proc.run(); proc.waitUntilExit()

var failures = proc.terminationStatus == 0 ? 0 : 1
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let retryBody: String = {
    guard let s = mfm.range(of: "func retryFailedMounts(reason: String) {"),
          let e = mfm.range(of: "\n    }\n", range: s.upperBound..<mfm.endIndex) else { return "" }
    return String(mfm[s.lowerBound..<e.upperBound])
}()
print("\n▶️  wiring (source guards)")
check("retryFailedMounts exists", !retryBody.isEmpty)
check("…waits for the launch pass and never overlaps another pass",
      retryBody.contains("guard didCompleteActivationPass, activationPass == nil, retryPass == nil else { return }"))
check("…only inactive mounts with no resolve in flight, within the policy",
      retryBody.contains("activeURLs[$0.id] == nil")
      && retryBody.contains("!resolveLedger.isInFlight($0.id)")
      && retryBody.contains("retryPolicy.allowsRetry($0.id, now: now)"))
check("…no timer or polling", !retryBody.contains("Timer") && !retryBody.contains("while "))
check("the launch pass records its attempt", mfm.contains("self.retryPolicy.noteAttempt(entry.id, now: Date())"))
check("a commit resets the budget; remove forgets it",
      mfm.contains("retryPolicy.noteSuccess(entry.id)") && mfm.contains("retryPolicy.forget(id)"))
check("foreground triggers a retry", app.contains("MountedFoldersManager.shared.retryFailedMounts(reason: \"foreground\")"))
check("opening Mount External Folders triggers a retry",
      settingsView.contains("MountedFoldersManager.shared.retryFailedMounts(reason: \"settings\")"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
