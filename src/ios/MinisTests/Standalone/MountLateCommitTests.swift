#!/usr/bin/env swift
// [T-mount-late-commit] GH #452
//
// A bookmark resolve that finished after its 5 s timeout was dropped: the
// mount stayed empty for the rest of the process even though the resolve had
// succeeded. Late successes are now committed. A resolve still running after
// its timeout is tracked as in flight, so a retry never stacks a second
// resolve on it, and the main-actor commit gate (entry still exists, not yet
// active) means a late result and a retry can never both commit.
//
// This compiles the shipping MountResolveRace + MountResolveLedger blocks and
// drives them through a model of the manager's commit path (one serial queue
// standing in for the main actor), plus source guards on the real wiring.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'MountLateCommit*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let mfm = (try? String(contentsOf: iosRoot.appendingPathComponent("Views/Settings/MountedFoldersManager.swift"), encoding: .utf8)) ?? ""

func block(_ name: String) -> String? {
    guard let b = mfm.range(of: "// BEGIN \(name)\n"),
          let e = mfm.range(of: "// END \(name)", range: b.upperBound..<mfm.endIndex) else { return nil }
    return String(mfm[b.upperBound..<e.lowerBound])
}
guard let race = block("MountResolveRace"), let ledger = block("MountResolveLedger") else {
    print("❌ BEGIN/END MountResolveRace / MountResolveLedger block not found in MountedFoldersManager.swift")
    exit(1)
}

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

/// The manager's commit path in miniature. `main` stands in for the main
/// actor: every state change happens on it, as in MountedFoldersManager.
final class Model: @unchecked Sendable {
    let main = DispatchQueue(label: "main-actor")
    var ledger = MountResolveLedger()
    var entries: Set<UUID> = []
    var active: [UUID: Int] = [:]
    var commits: [UUID: Int] = [:]
    var lateCommits: [UUID: Int] = [:]
    var states: [UUID: String] = [:]

    func commit(_ id: UUID, value: Int, late: Bool) {
        guard MountResolveLedger.mayCommit(entryExists: entries.contains(id), isActive: active[id] != nil) else { return }
        active[id] = value
        commits[id, default: 0] += 1
        if late { lateCommits[id, default: 0] += 1 }
        states[id] = late ? "late-committed" : "active"
    }

    /// resolveAndCommit + its late handler, as wired in the manager.
    func resolve(_ id: UUID, ms: Int, timeout: TimeInterval) async {
        let started: Bool = main.sync { ledger.begin(id) }
        guard started else { return }   // already in flight: skip
        let outcome = await MountResolveRace.run(timeout: timeout, work: { () throws -> Int in
            usleep(useconds_t(ms * 1000)); return ms
        }, late: { late in
            self.main.async {
                self.ledger.end(id)
                if case .resolved(let v, _) = late { self.commit(id, value: v, late: true) }
            }
        })
        main.sync {
            switch outcome {
            case .resolved(let v, _): ledger.end(id); commit(id, value: v, late: false)
            case .failed: ledger.end(id); states[id] = "failed"
            case .timedOut: states[id] = "timed out"   // stays in flight until its late result
            }
        }
    }
    func snapshot<T>(_ f: () -> T) -> T { main.sync(execute: f) }
}

print("▶️  a resolve that finishes after its timeout is committed")
do {
    let m = Model(); let id = UUID(); m.entries = [id]
    await m.resolve(id, ms: 600, timeout: 0.2)
    check("at the deadline it is reported timed out", m.snapshot { m.states[id] } == "timed out")
    check("…and stays in flight while the resolve runs", m.snapshot { m.ledger.isInFlight(id) })
    usleep(700_000)
    check("the late success is committed once", m.snapshot { m.commits[id] } == 1 && m.snapshot { m.lateCommits[id] } == 1)
    check("…the mount is active and no longer in flight",
          m.snapshot { m.active[id] } == 600 && !m.snapshot { m.ledger.isInFlight(id) })
}

print("\n▶️  a retry while the late resolve is still running does not stack a second resolve")
do {
    let m = Model(); let id = UUID(); m.entries = [id]
    await m.resolve(id, ms: 600, timeout: 0.2)
    let t0 = Date()
    await m.resolve(id, ms: 50, timeout: 0.2)   // retry: skipped, entry in flight
    check("the retry returns immediately (skipped)", Date().timeIntervalSince(t0) < 0.1)
    usleep(700_000)
    check("exactly one commit (the late one)", m.snapshot { m.commits[id] } == 1)
}

print("\n▶️  late result and an on-time retry racing: one commit")
do {
    var doubles = 0
    for _ in 0..<200 {
        let m = Model(); let id = UUID(); m.entries = [id]
        await m.resolve(id, ms: 30, timeout: 0.01)            // times out, late at ~30 ms
        // Simulate the in-flight entry finishing, then an immediate retry that
        // races the late commit on the main queue.
        usleep(25_000)
        await withTaskGroup(of: Void.self) { g in
            g.addTask { await m.resolve(id, ms: 1, timeout: 1) }
        }
        usleep(20_000)
        if (m.snapshot { m.commits[id] ?? 0 }) > 1 { doubles += 1 }
    }
    check("200 rounds: never committed twice", doubles == 0)
}

print("\n▶️  an entry removed before its late result is not committed")
do {
    let m = Model(); let id = UUID(); m.entries = [id]
    await m.resolve(id, ms: 300, timeout: 0.05)
    m.snapshot { m.entries.remove(id); m.ledger.end(id) }   // remove(id:)
    usleep(400_000)
    check("no commit for a removed entry", m.snapshot { m.commits[id] } == nil && m.snapshot { m.active[id] } == nil)
}

print("\n▶️  ledger basics")
var l = MountResolveLedger(); let a = UUID()
check("begin once", l.begin(a))
check("second begin refused while in flight", !l.begin(a))
l.end(a)
check("begin again after end", l.begin(a))
check("mayCommit only for an existing, inactive entry",
      MountResolveLedger.mayCommit(entryExists: true, isActive: false)
      && !MountResolveLedger.mayCommit(entryExists: true, isActive: true)
      && !MountResolveLedger.mayCommit(entryExists: false, isActive: false))
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mount-late-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (race + "\n" + ledger + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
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
check("late successes go to the manager's late-commit path on the main actor",
      mfm.contains("Task { @MainActor in MountedFoldersManager.shared.commitLate(entry: entry, outcome: late) }"))
check("commitLate uses the same gate and pushes the snapshot",
      mfm.contains("guard MountResolveLedger.mayCommit(entryExists: entries.contains(where: { $0.id == entry.id }), isActive: activeURLs[entry.id] != nil) else {")
      && mfm.contains("late-committed after"))
check("a pass skips entries whose resolve is still in flight",
      mfm.contains("if self.resolveLedger.isInFlight(entry.id) { continue }"))
check("a timed-out resolve stays in flight until its late result",
      mfm.contains("case .timedOut:") && mfm.contains("// Still in flight: the resolve keeps running"))
check("remove(id:) forgets the in-flight entry", mfm.contains("resolveLedger.end(id)"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
