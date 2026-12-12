#!/usr/bin/env swift
// [T-mount-resolve-race] GH #452
//
// MountedFoldersManager.resolveAndCommit raced the bookmark resolve against a
// 5 s `Task.detached { sleep }` inside a task group. A task group waits for
// all of its children before it returns, and `group.cancelAll()` cannot
// cancel a detached task or an `await task.value`, so:
//   - every mount waited the full 5 s even when the resolve took 50 ms
//     (device logs: "resolved in 5012ms" for every mount, every launch);
//   - a resolve that never returned (a hung FileProvider XPC) kept the whole
//     activation pass from ever finishing, so no mount was pushed at all.
// Old code, measured with the same fake resolver on this Mac:
//   50 ms → 5201 ms, 1000 ms → 5015 ms, 7000 ms → 7008 ms (timed out),
//   hung → not returned after 15 s.
//
// This compiles the shipping MountResolveRace block from
// MountedFoldersManager.swift and drives it with fake resolvers.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'MountResolveRace*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let mfm = (try? String(contentsOf: iosRoot.appendingPathComponent("Views/Settings/MountedFoldersManager.swift"), encoding: .utf8)) ?? ""

func block(_ name: String) -> String? {
    guard let b = mfm.range(of: "// BEGIN \(name)\n"),
          let e = mfm.range(of: "// END \(name)", range: b.upperBound..<mfm.endIndex) else { return nil }
    return String(mfm[b.upperBound..<e.lowerBound])
}
guard let race = block("MountResolveRace") else {
    print("❌ BEGIN/END MountResolveRace block not found in MountedFoldersManager.swift")
    exit(1)
}

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }
let lateBox = Box<[String]>([])
let lateLock = NSLock()

func fake(_ ms: Int?) -> @Sendable () throws -> Int {
    return {
        if let ms { usleep(useconds_t(ms * 1000)) } else { usleep(3_600_000_000) }
        return ms ?? -1
    }
}
func measure(_ label: String, ms: Int?, timeout: TimeInterval = 5) async -> (MountResolveOutcome<Int>, Int) {
    let t0 = Date()
    let o = await MountResolveRace.run(timeout: timeout, work: fake(ms)) { late in
        lateLock.lock(); lateBox.value.append("\(label):\(late)"); lateLock.unlock()
    }
    let e = Int(Date().timeIntervalSince(t0) * 1000)
    print("     \(label): returned after \(e) ms")
    return (o, e)
}

print("▶️  returns as soon as the resolve finishes")
let (o50, e50) = await measure("50ms", ms: 50)
if case .resolved(let v, let ms) = o50 { check("50 ms → resolved (\(v)), real resolve time \(ms) ms", v == 50 && ms >= 40 && ms < 400) } else { check("50 ms → resolved", false) }
check("50 ms → returns in < 500 ms (old code: 5201 ms)", e50 < 500)
let (o1000, e1000) = await measure("1000ms", ms: 1000)
if case .resolved = o1000 { check("1000 ms → resolved", true) } else { check("1000 ms → resolved", false) }
check("1000 ms → returns in ~1 s (old code: 5015 ms)", e1000 >= 950 && e1000 < 1600)

print("\n▶️  a slow resolve still times out at the deadline")
let (o7000, e7000) = await measure("7000ms", ms: 7000)
if case .timedOut = o7000 { check("7000 ms → timedOut (unchanged outcome)", true) } else { check("7000 ms → timedOut", false) }
check("…returned at the 5 s deadline, not when the resolve ended (old code: 7008 ms)", e7000 >= 4900 && e7000 < 5600)

print("\n▶️  a resolve that never returns cannot hold the caller")
let (oHung, eHung) = await measure("hung", ms: nil)
if case .timedOut = oHung { check("hung → timedOut", true) } else { check("hung → timedOut", false) }
check("hung → returns at ~5 s (old code: never)", eHung >= 4900 && eHung < 5600)

print("\n▶️  a failing resolve")
let t0 = Date()
let oFail = await MountResolveRace.run(timeout: 5, work: { () throws -> Int in
    usleep(20_000); throw NSError(domain: NSCocoaErrorDomain, code: 260)
}) { _ in }
if case .failed(let err, _) = oFail {
    check("error surfaces as .failed with its NSError", (err as NSError).code == 260)
} else { check("error surfaces as .failed", false) }
check("…immediately", Date().timeIntervalSince(t0) < 0.5)

print("\n▶️  the late outcome is handed to the late handler exactly once")
usleep(2_300_000)   // the 7000 ms resolve ends ~2 s after its deadline
lateLock.lock(); let late = lateBox.value; lateLock.unlock()
check("7000 ms resolve delivered late, once", late.filter { $0.hasPrefix("7000ms:") }.count == 1
      && late.first { $0.hasPrefix("7000ms:") }?.contains("resolved") == true)
check("on-time results are never delivered late", !late.contains { $0.hasPrefix("50ms:") || $0.hasPrefix("1000ms:") })

print("\n▶️  many concurrent races: one answer each, no deadlock")
let n = 40
let start = Date()
let results = await withTaskGroup(of: Bool.self) { g -> [Bool] in
    for i in 0..<n {
        g.addTask {
            let o = await MountResolveRace.run(timeout: 5, work: fake(10 + (i % 5) * 10)) { _ in }
            if case .resolved = o { return true } else { return false }
        }
    }
    var all: [Bool] = []
    for await r in g { all.append(r) }
    return all
}
check("\(n) concurrent 10–50 ms resolves all resolved", results.count == n && results.allSatisfy { $0 })
check("…in well under the old 5 s floor", Date().timeIntervalSince(start) < 2)

exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mount-race-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (race + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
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
check("resolveAndCommit uses MountResolveRace",
      mfm.contains("await MountResolveRace.run(timeout: Self.resolveTimeout"))
check("the detached-sleep race inside a task group is gone",
      !mfm.contains("let timeoutTask = Task.detached(priority: .utility)")
      && !mfm.contains("_ = await timeoutTask.value"))
check("the '~5.0s per bookmark' measurement comment no longer claims a cold FileProvider",
      !mfm.contains("bookmark resolves successfully but takes ~5.0s, because each one\n            // is a synchronous XPC round-trip to a cold FileProvider extension."))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
