#!/usr/bin/env swift
// [T-shell-spawn-stall-stop]
//
// Field report 2026-10-13 19:02 (iPhone18,2, iOS 27.2, 1.16 (1)): from 18:32
// the iSH guest froze. Every shell command issued after that logged only
// "Executing command via coordinator" - no pipe, no pid. Stop was tapped 11
// times ("nothing to stop" / "signalled 0"), three commands sat past their
// 900 s timeout, and the user finally swiped the app away.
//
// Cause: the abandon handle and the timeout were registered only AFTER
// ISHShellExecutor.executeExecutable returned a pid, and the spawn ran
// synchronously on the coordinator actor - so a spawn that never returned
// left nothing for Stop or the timeout to act on, and held the actor so no
// later command could even register.
//
// This test compiles the shipping SpawnHandoff block (between the BEGIN/END
// markers in ISHExecutionCoordinator.swift) and drives it with a spawn that
// does not return until released, plus source guards on the ordering in
// runCommand.
//
// Run: swift ShellSpawnStallTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let coordPath = iosRoot.appendingPathComponent("Agent/ISH/ISHExecutionCoordinator.swift")
let coord = (try? String(contentsOf: coordPath, encoding: .utf8)) ?? ""

// MARK: - Compile the shipping block

func block(_ name: String, in text: String) -> String? {
    guard let b = text.range(of: "// BEGIN \(name)\n"),
          let e = text.range(of: "// END \(name)", range: b.upperBound..<text.endIndex) else { return nil }
    return String(text[b.upperBound..<e.lowerBound])
}

guard let handoffSrc = block("SpawnHandoff", in: coord) else {
    print("❌ BEGIN/END SpawnHandoff block not found in ISHExecutionCoordinator.swift")
    exit(1)
}

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

/// The runCommand glue in miniature: one resume, a spawn on a serial queue
/// that the test holds, a timeout and an abandon that both go through
/// SpawnHandoff. Mirrors the order of the shipping code; the parts under test
/// (SpawnHandoff and the not-started text) are the shipping ones.
final class Run {
    let handoff = SpawnHandoff()
    let lock = NSLock()
    var resumed = false
    var results: [String] = []
    var reaped: [Int32] = []
    var pidReports: [Int32] = []
    func claimResume() -> Bool { lock.lock(); defer { lock.unlock() }; if resumed { return false }; resumed = true; return true }
    func resume(_ s: String) { lock.lock(); results.append(s); lock.unlock() }

    func timeout(after secs: Int) {
        guard claimResume() else { return }
        if let pid = handoff.endUnlessSpawned() {
            resume("timeout pid=\(pid)"); reaped.append(pid)
        } else {
            resume(SpawnHandoff.notStartedMessage(.timedOut(seconds: secs)))
        }
    }
    func abandon() {
        guard claimResume() else { return }
        if let pid = handoff.endUnlessSpawned() {
            resume("abandon pid=\(pid)"); reaped.append(pid)
        } else {
            resume(SpawnHandoff.notStartedMessage(.stopped))
        }
    }
    func completion(exit: Int) {
        guard claimResume() else { return }
        resume("completed exit=\(exit)")
    }
    func spawnReturned(_ pid: Int32) {
        switch handoff.spawnReturned(pid) {
        case .running(let p): pidReports.append(p)
        case .reapLate(let p): reaped.append(p)
        case .failed(let code):
            if claimResume() { resume("spawn failed \(code)") }
        case .lateFailure: break
        }
    }
}

let spawnQueue = DispatchQueue(label: "test.spawn")

print("▶️  a. timeout while the spawn has not returned")
do {
    let r = Run()
    let gate = DispatchSemaphore(value: 0)
    let spawned = DispatchSemaphore(value: 0)
    spawnQueue.async { gate.wait(); r.spawnReturned(4242); spawned.signal() }
    r.timeout(after: 900)
    check("the call ends with one result", r.results.count == 1)
    check("…which says the command did not start, and why",
          r.results.first?.hasPrefix("Command did not start:") == true
          && r.results.first?.contains("timed out after 900s") == true)
    gate.signal(); spawned.wait()
    check("the pid that arrives afterwards is reaped", r.reaped == [4242])
    check("…and never reported as running", r.pidReports.isEmpty)
    r.completion(exit: 0)
    check("its later completion does not resume a second time", r.results.count == 1)
}

print("\n▶️  b. Stop (abandon) while the spawn has not returned")
do {
    let r = Run()
    let gate = DispatchSemaphore(value: 0)
    let spawned = DispatchSemaphore(value: 0)
    spawnQueue.async { gate.wait(); r.spawnReturned(77); spawned.signal() }
    r.abandon()
    check("the call ends with a 'did not start … stopped' result",
          r.results == [SpawnHandoff.notStartedMessage(.stopped)]
          && r.results[0].contains("stopped"))
    r.timeout(after: 900)
    check("a later timeout is a no-op", r.results.count == 1)
    gate.signal(); spawned.wait()
    check("late pid reaped exactly once", r.reaped == [77])
}

print("\n▶️  c. a spawn that never returns at all")
do {
    let r = Run()
    let gate = DispatchSemaphore(value: 0)
    spawnQueue.async { gate.wait() }   // held for the rest of the test
    r.abandon()
    check("Stop still ends the call", r.results.count == 1 && r.results[0].hasPrefix("Command did not start:"))
    check("nothing to reap (no pid ever came back)", r.reaped.isEmpty)
    // A second command queued behind the stuck spawn is also stoppable.
    let r2 = Run()
    spawnQueue.async { r2.spawnReturned(5) }
    r2.timeout(after: 30)
    check("a command queued behind it times out too", r2.results.count == 1
          && r2.results[0].contains("timed out after 30s"))
    gate.signal()
    spawnQueue.sync {}
    check("…and its pid, when the queue finally drains, is reaped", r2.reaped == [5])
}

print("\n▶️  d. normal path unchanged")
do {
    let r = Run()
    spawnQueue.sync { r.spawnReturned(900) }
    check("pid reported as running", r.pidReports == [900] && r.handoff.currentPid == 900)
    r.completion(exit: 0)
    check("completion resumes once", r.results == ["completed exit=0"])
    r.timeout(after: 900); r.abandon()
    check("timeout / abandon after completion are no-ops", r.results.count == 1 && r.reaped.isEmpty)

    let s = Run()
    spawnQueue.sync { s.spawnReturned(31) }
    s.timeout(after: 900)
    check("a timeout after the pid is known acts on that pid (existing kill path)",
          s.results == ["timeout pid=31"] && s.reaped == [31])
}

print("\n▶️  e. spawn failure")
do {
    let r = Run()
    spawnQueue.sync { r.spawnReturned(-1) }
    check("a negative return ends the call with the failure", r.results == ["spawn failed -1"])
    let late = Run()
    late.abandon()
    spawnQueue.sync { late.spawnReturned(-1) }
    check("a failure after Stop already answered is dropped, not resumed twice",
          late.results.count == 1 && late.reaped.isEmpty)
}

print("\n▶️  f. hammer: stop/timeout racing the spawn")
do {
    var doubles = 0, leaks = 0, lostPids = 0
    let q = DispatchQueue(label: "test.race", attributes: .concurrent)
    for i in 0..<2000 {
        let r = Run()
        let pid = Int32(1000 + i)
        let g = DispatchGroup()
        q.async(group: g) { r.spawnReturned(pid) }
        q.async(group: g) { if i % 2 == 0 { r.timeout(after: 1) } else { r.abandon() } }
        g.wait()
        r.completion(exit: 0)
        if r.results.count != 1 { doubles += 1 }
        let acted = r.reaped.contains(pid) || r.pidReports.contains(pid)
        if !acted { lostPids += 1 }
        if r.reaped.filter({ $0 == pid }).count > 1 { leaks += 1 }
    }
    check("2000 races: exactly one result each", doubles == 0)
    check("every pid is either running or reaped (none leaked)", lostPids == 0)
    check("no pid reaped twice", leaks == 0)
}

exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("spawn-stall-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (handoffSrc + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1 }

// MARK: - Source guards on the shipping glue

print("\n▶️  g. runCommand ordering (source guards)")
let body: String = {
    guard let s = coord.range(of: "private func runCommand("),
          let e = coord.range(of: "private func recordInflightPid(", range: s.upperBound..<coord.endIndex) else { return "" }
    return String(coord[s.lowerBound..<e.lowerBound])
}()
func pos(_ needle: String) -> String.Index? { body.range(of: needle)?.lowerBound }
if let reg = pos("Self.registerAbandon(myId, sessionId: sessionId, ownerId: ownerId, abandon)"),
   let guardArm = pos("deadline: .now() + max(effectiveTimeout, Self.spawnStallFloor)"),
   let spawn = pos("Self.spawnQueue.async"),
   let exec = pos("ISHShellExecutor.executeExecutable("),
   let running = pos("case .running(let pid):"),
   let realArm = pos("deadline: .now() + effectiveTimeout,\n                        execute: armedTimeout") {
    check("abandon handle registered before the spawn is queued", reg < spawn)
    check("the spawn-stall guard is armed before the spawn is queued", guardArm < spawn)
    check("the spawn runs inside spawnQueue, not on the actor", spawn < exec)
    check("the command's own timeout is armed only once a pid exists (a short timeout keeps its old meaning)",
          running < realArm)
} else {
    check("runCommand landmarks found", false)
}
check("the guard does nothing once a pid exists, and waits at least spawnStallFloor",
      body.contains("guard handoff.currentPid == 0, !work.isCancelled else { return }")
      && coord.contains("static let spawnStallFloor: TimeInterval = 10"))
check("spawnQueue is serial (spawns stay one at a time, as on the actor)",
      coord.contains("static let spawnQueue = DispatchQueue(label: \"com.openminis.ish.spawn\", qos: .userInitiated)"))
check("timeout and abandon both ask SpawnHandoff before touching a pid",
      body.components(separatedBy: "handoff.endUnlessSpawned()").count - 1 == 2)
check("a late pid is reaped through killProcessGroup + finalizeTimedOutPid",
      body.contains("case .reapLate(let late):") && body.contains("ISHShellExecutor.finalizeTimedOutPid(late)"))
check("hasStoppableCommand still reads the abandon table (now filled before spawn)",
      coord.contains("!abandonEntries(sessionId: sessionId, ownerId: ownerId).isEmpty"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
