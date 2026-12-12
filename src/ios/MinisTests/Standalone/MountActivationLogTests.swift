#!/usr/bin/env swift
// [T-mount-activation-log] GH #452
//
// The activation logs could not answer "which mount failed and why":
// "resolved in" was the old 5 s wait, a resolve error carried only its
// localized text, and a pass ended with a bare "N/M active". Now:
//   - "resolved in" is the resolve's own time (plus how long we waited);
//   - failures carry NSError domain and code;
//   - every pass (launch and retry) ends with one line naming each mount's
//     state: active / late-committed / timed out / failed / scope denied /
//     contents unavailable / stale / not attempted.
// The summary names mounts by name + id prefix only - never a path or
// bookmark data.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'MountActivationLog*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let mfm = (try? String(contentsOf: iosRoot.appendingPathComponent("Views/Settings/MountedFoldersManager.swift"), encoding: .utf8)) ?? ""

guard let b = mfm.range(of: "// BEGIN MountActivationSummary\n"),
      let e = mfm.range(of: "// END MountActivationSummary", range: b.upperBound..<mfm.endIndex) else {
    print("❌ BEGIN/END MountActivationSummary block not found in MountedFoldersManager.swift")
    exit(1)
}
let summary = String(mfm[b.upperBound..<e.lowerBound])

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let line = MountActivationSummary.line([
    ("Notes", "1EF56943", .active),
    ("Vault", "D5C1BB24", .lateCommitted),
    ("Drive", "03E6F532", .timedOut),
    ("Nut", "1531CD24", .failed),
    ("Box", "D659D66E", .scopeDenied),
    ("Shu", "3502C8B4", .contentsUnavailable),
])
print("     \(line)")
check("counts active (incl. late-committed) over total", line.hasPrefix("2/6 active"))
check("names every mount with its state",
      line.contains("Notes[1EF56943]=active") && line.contains("Vault[D5C1BB24]=late-committed")
      && line.contains("Drive[03E6F532]=timed out") && line.contains("Nut[1531CD24]=failed")
      && line.contains("Box[D659D66E]=scope denied") && line.contains("Shu[3502C8B4]=contents unavailable"))
check("no paths in the summary (only the a/b count has a slash)", !line.contains("/private") && !line.contains("/var") && line.components(separatedBy: "/").count == 2)
check("empty list", MountActivationSummary.line([]) == "0/0 active")
check("error text carries domain and code",
      MountActivationSummary.errorDetail(NSError(domain: NSCocoaErrorDomain, code: 260,
          userInfo: [NSLocalizedDescriptionKey: "The file doesn't exist."]))
      == "The file doesn't exist. (NSCocoaErrorDomain 260)")
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mount-log-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (summary + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()

var failures = p.terminationStatus == 0 ? 0 : 1
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
print("\n▶️  wiring (source guards)")
check("'resolved in' is the resolve's own time, with the wait beside it",
      mfm.contains("resolved in \\(resolveMs)ms (waited \\(elapsedMs)ms)"))
check("on-time and late failures log domain/code",
      mfm.contains("resolve failed: \\(MountActivationSummary.errorDetail(error))")
      && mfm.contains("late resolve failed after \\(ms)ms: \\(MountActivationSummary.errorDetail(error))"))
check("the launch pass ends with the per-mount summary",
      mfm.contains("ensureActivated: pass complete — \\(self.activationSummary())"))
check("the retry pass ends with the per-mount summary",
      mfm.contains("retryFailedMounts(\\(reason)): done — \\(self.activationSummary())"))
check("late commits are remembered for the summary", mfm.contains("lateCommitted.insert(entry.id)"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
