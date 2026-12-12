#!/usr/bin/env swift
// [FIX-261030-16 3b] The parent's request reminder lists queued sub agent
// callbacks per JOB: the newest one of each job, and no time warning for a job
// whose finished result is already queued. One job's callback never hides
// another job's.
//
// Compiles QueuedCallbackReminder (AIChatViewModel+ProgrammaticPrompt.swift)
// as shipped and runs the merges.
//
// Run: swift QueuedCallbackMergeTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let pp = source("Agent/Chat/AIChatViewModel+ProgrammaticPrompt.swift")
guard let block = between(pp, "// BEGIN QueuedCallbackReminder", "// END QueuedCallbackReminder") else {
    print("❌ QueuedCallbackReminder block not found"); exit(1)
}
let harness = """
import Foundation
\(block)
typealias C = QueuedCallbackReminder.Candidate
var n = 0
func c(_ kind: String?, _ job: String, reminded: Bool = false, deferIdle: Bool = true, left: String? = nil) -> C {
    n += 1
    return C(promptId: UUID(), callbackKind: kind, jobId: job, title: "t\\(n)", status: "s", deferUntilIdle: deferIdle,
             reminderSent: reminded, timeLeft: left)
}
func show(_ x: [C]) -> String { x.map { "\\($0.jobId):\\($0.title)" }.joined(separator: ",") }
// 1: two finished copies of job A (a duplicate delivery), one of B
var q = [c("finished", "A"), c("finished", "B"), c("finished", "A")]
print("dupFinished=" + show(QueuedCallbackReminder.pending(q)))
// 2: two warnings for A (the older one was not removed): only the newest
q = [c("expiring", "A", left: "2m"), c("expiring", "A", left: "1m")]
print("dupExpiring=" + show(QueuedCallbackReminder.pendingExpiring(q)))
// 3: A finished while its warning was still queued: the warning is moot
q = [c("expiring", "A"), c("finished", "A")]
print("finishedSameJob.exp=" + show(QueuedCallbackReminder.pendingExpiring(q)) + "|fin=" + show(QueuedCallbackReminder.pending(q)))
// 4: B's result never hides A's warning
q = [c("expiring", "A"), c("finished", "B")]
print("otherJob.exp=" + show(QueuedCallbackReminder.pendingExpiring(q)) + "|fin=" + show(QueuedCallbackReminder.pending(q)))
// 5: the newest copy was already listed: the older, superseded one is not listed again
q = [c("finished", "A"), c("finished", "A", reminded: true)]
print("newestReminded=" + show(QueuedCallbackReminder.pending(q)))
// 6: the user's own queued follow-up (not deferUntilIdle) and a non-callback never count
q = [c("finished", "A", deferIdle: false), c(nil, ""), c("progress", "C")]
print("notCallbacks=" + show(QueuedCallbackReminder.pending(q)) + "|" + show(QueuedCallbackReminder.pendingExpiring(q)))
// 7: queue order kept, by each job's newest copy
q = [c("finished", "A"), c("finished", "B"), c("finished", "A"), c("finished", "C")]
print("order=" + show(QueuedCallbackReminder.pending(q)))
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qcmerge-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! harness.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-o", exe, file.path])
check("the shipped block compiles", cc == 0, ccOut)
if cc != 0 { exit(1) }
var o: [String: String] = [:]
for line in run(exe, []).1.split(separator: "\n") {
    let p = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    if p.count == 2 { o[p[0]] = p[1] }
}
func r(_ k: String) -> String { o[k] ?? "<missing>" }
check("two finished copies of one job: listed once, the newest", r("dupFinished") == "B:t2,A:t3", r("dupFinished"))
check("two warnings for one job: the newest only", r("dupExpiring") == "A:t5", r("dupExpiring"))
check("a job's warning is left out once its finished result is queued", r("finishedSameJob.exp") == "|fin=A:t7", r("finishedSameJob.exp"))
check("another job's finished result never hides this job's warning", r("otherJob.exp") == "A:t8|fin=B:t9", r("otherJob.exp"))
check("the newest copy already listed: the superseded older one is not listed", r("newestReminded") == "", r("newestReminded"))
check("the user's own queued prompt, a non-callback and a progress report do not count", r("notCallbacks") == "|", r("notCallbacks"))
check("queue order, by each job's newest copy", r("order") == "B:t16,A:t17,C:t18", r("order"))
check("the request still carries both reminders (finished and time warning) when both are pending",
      source("Agent/Chat/AIChatViewModel+AgentLoop.swift").contains("let pendingCallbacks = QueuedCallbackReminder.pending(candidates)\n                    + QueuedCallbackReminder.pendingExpiring(candidates)"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
