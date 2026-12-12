#!/usr/bin/env swift
// [FEAT-261102-03] A sub agent that finished normally can be given more to do
// with resume, on the budget rules of a timed-out one, and the result a parent
// already has is never rewritten by a run that goes on.
//
//   [1] the shipping record and rules: minutes used, minutes left, old records
//   [2] source guards on the resume path and the parent's history
//
// The real AgentLoop, a real model and the device do not run here.
//
// Run: swift SubAgentFollowUpTests.swift   (needs swiftc)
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
func run(_ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let termSrc = source("Agent/Jobs/SubAgentTermination.swift")
let coreBlock = between(termSrc, "// BEGIN SubAgentTerminationCore", "// END SubAgentTerminationCore") ?? ""
check("the shipping block is found", !coreBlock.isEmpty)

// MARK: [1]
print("[1] the shipping record and rules")
// The rules this task adds, as the old code had them, so the checks below fail
// on the numbers rather than on a compile error.
let oldRules = coreBlock.contains("var usedMinutes") ? "" : """
extension SubAgentTermination {
    var usedMinutes: Int { max(spentMinutes ?? 0, budgetMinutes ?? 0) }
}
extension SubAgentTerminationRules {
    static func minutesUsed(seconds: TimeInterval) -> Int { 0 }
    static func minutesLeftWithoutRecord(elapsedSeconds: Int?, budget: Int?, fallback: Int) -> Int { 0 }
    static func holdsFinalResult(payloadStatus: String?) -> Bool { false }
}
"""
let program = """
import Foundation
enum AppDirectories { static var library: URL { FileManager.default.temporaryDirectory } }
struct AppLogger {
    init(category: String) {}
    func info(_ m: @autoclosure () -> String) {}
    func warning(_ m: @autoclosure () -> String) {}
    func error(_ m: @autoclosure () -> String) {}
}
let logger = AppLogger(category: "t")
\(coreBlock)
\(oldRules)
typealias R = SubAgentTerminationRules
func p(_ k: String, _ v: Any) { print("\\(k)=\\(v)") }
let t0 = Date(timeIntervalSince1970: 1_000)
func rec(_ r: SubAgentTermination.Reason, budget: Int?, spent: Int?, seconds: TimeInterval?, ended: Bool? = nil) -> SubAgentTermination {
    var t = SubAgentTermination(sessionId: "C", jobId: "J", parentSessionId: "P", reason: r, startedAt: t0)
    t.budgetMinutes = budget; t.spentMinutes = spent; t.timeBudgetEnded = ended
    t.endedAt = seconds.map { t0.addingTimeInterval($0) }
    return t
}
p("early", rec(.completed, budget: 60, spent: 60, seconds: 120).minutesLeft)
p("early.round", rec(.completed, budget: 60, spent: 60, seconds: 61).usedMinutes)
p("early.instant", rec(.completed, budget: 10, spent: 10, seconds: 0).usedMinutes)
p("early.noEnd", rec(.completed, budget: 20, spent: nil, seconds: nil).usedMinutes)
p("wrapUp", rec(.completed, budget: 10, spent: 10, seconds: 620, ended: true).usedMinutes)
p("timeout", rec(.timeout, budget: 10, spent: 10, seconds: 690, ended: true).usedMinutes)
p("cancelled", rec(.cancelled, budget: 10, spent: 10, seconds: 60).usedMinutes)

MainActor.assumeIsolated {
let url = FileManager.default.temporaryDirectory.appendingPathComponent("followup-\\(getpid()).json")
try? FileManager.default.removeItem(at: url)
let store = SubAgentTerminationStore(fileURL: url)
store.begin(sessionId: "C", jobId: "J1", parentSessionId: "P", budgetMinutes: 60, now: t0)
var first = rec(.completed, budget: nil, spent: 60, seconds: 120)
first.jobId = "J1"
store.end(first)
p("first.left", store.record(for: "C")?.minutesLeft ?? -1)
store.begin(sessionId: "C", jobId: "J2", parentSessionId: "P", budgetMinutes: nil, now: t0)
p("second.spent", store.record(for: "C")?.spentMinutes ?? -1)
p("second.budget", store.record(for: "C")?.budgetMinutes ?? -1)
var second = rec(.completed, budget: nil, spent: 62, seconds: 180)
second.jobId = "J2"
store.end(second)
p("second.used", store.record(for: "C")?.usedMinutes ?? -1)
store.begin(sessionId: "C", jobId: "J3", parentSessionId: "P", budgetMinutes: nil, now: t0)
var third = rec(.timeout, budget: nil, spent: 60, seconds: 3300, ended: true)
third.jobId = "J3"
store.end(third)
p("third.left", store.record(for: "C")?.minutesLeft ?? -1)
try? FileManager.default.removeItem(at: url)
}

let old = #"{"sessionId":"C","jobId":"J","reason":"completed","startedAt":0,"partialOutputAvailable":false,"closingAttempted":false,"budgetMinutes":15}"#
let oldRec = try? JSONDecoder().decode(SubAgentTermination.self, from: Data(old.utf8))
p("old.decodes", oldRec != nil)
p("old.left", oldRec?.minutesLeft ?? -1)

p("norecord.elapsed", R.minutesLeftWithoutRecord(elapsedSeconds: 125, budget: 60, fallback: 10))
p("norecord.budget", R.minutesLeftWithoutRecord(elapsedSeconds: nil, budget: 45, fallback: 10))
p("norecord.none", R.minutesLeftWithoutRecord(elapsedSeconds: nil, budget: nil, fallback: 10))
p("keeps.completed", R.holdsFinalResult(payloadStatus: "completed"))
p("keeps.timeout", R.holdsFinalResult(payloadStatus: "timeout"))
p("keeps.none", R.holdsFinalResult(payloadStatus: "no_deliverable"))
p("keeps.running", R.holdsFinalResult(payloadStatus: "running"))
p("keeps.queued", R.holdsFinalResult(payloadStatus: "queued"))
p("keeps.progressLine", R.holdsFinalResult(payloadStatus: nil))
p("keeps.cancelled", R.holdsFinalResult(payloadStatus: "cancelled"))
p("keeps.failed", R.holdsFinalResult(payloadStatus: "failed"))
p("budget.default", String(describing: R.resumeBudget(asked: nil, original: 60, left: 58, fallback: 10)))
p("budget.over", String(describing: R.resumeBudget(asked: 59, original: 60, left: 58, fallback: 10)))
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("followup-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! program.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run(["xcrun", "swiftc", "-suppress-warnings", "-o", exe, file.path])
check("the shipping record compiles", cc == 0, ccOut.components(separatedBy: "\n").filter { $0.contains("error:") }.prefix(6).joined(separator: "\n"))
var out: [String: String] = [:]
for line in run([exe]).1.split(separator: "\n") {
    let kv = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    if kv.count == 2 { out[kv[0]] = kv[1] }
}
func eq(_ label: String, _ key: String, _ want: String) { check(label, out[key] == want, "got \(out[key] ?? "nil")") }
eq("60 min given, done in 2: 58 are left", "early", "58")
eq("a part of a minute counts as a whole one", "early.round", "2")
eq("an instant answer still counts a minute", "early.instant", "1")
eq("no end time on the record: what it was given counts", "early.noEnd", "20")
eq("a wrap-up that answered used its budget", "wrapUp", "10")
eq("a timed-out run used its budget", "timeout", "10")
eq("a stopped run keeps the rule it had", "cancelled", "10")
eq("the first run leaves 58", "first.left", "58")
eq("the next run starts from what was used", "second.spent", "2")
eq("the original budget stays on record", "second.budget", "60")
eq("minutes add up over runs that answered", "second.used", "5")
eq("a run out of time closes the total", "third.left", "0")
eq("an old record still decodes", "old.decodes", "true")
eq("…and counts what it was given", "old.left", "45")
eq("no record: the card's elapsed time counts", "norecord.elapsed", "57")
eq("no record, no time: the budget counts", "norecord.budget", "15")
eq("no record, nothing known: the default counts", "norecord.none", "50")
eq("a final result is kept: completed", "keeps.completed", "true")
eq("…timeout", "keeps.timeout", "true")
eq("…no deliverable", "keeps.none", "true")
eq("…not a run still going", "keeps.running", "false")
eq("…not a queued one", "keeps.queued", "false")
eq("…not a progress line", "keeps.progressLine", "false")
eq("a stopped run's block is still replaced", "keeps.cancelled", "false")
eq("…and a failed one's", "keeps.failed", "false")
eq("no minutes: the original budget capped by what is left", "budget.default", "minutes(58)")
eq("asking past the total is refused", "budget.over", "tooMany(left: 58)")

// MARK: [2]
print("[2] source guards")
let runner = source("Agent/Jobs/HelperRunner.swift")
let defs = source("Agent/Chat/AIChatViewModel+ToolDefinitions.swift")
let registry = source("Agent/Jobs/AgentJobRegistry.swift")
let resume = between(runner, "func resumeInterruptedHelper(", "\n    }\n}\n") ?? ""
let hook = between(runner, "job.completionHook = { [weak self] finished in", "BACKGROUND END") ?? ""
let notice = between(runner, "static func helperFollowUpNotice(", "\n    }\n") ?? ""
check("the resume path is found", !resume.isEmpty && !hook.isEmpty)

check("a finished run is told what really happened", notice.contains("read the result you finished with") && !notice.lowercased().contains("interrupted"))
check("…and does not hear it was out of time", !notice.contains("time ran out"))
check("the notice is what such a run gets", resume.contains("Self.helperFollowUpNotice(message: followUp, minutes: minutes)"))
check("its result does not say it was interrupted", resume.contains("job.wasResumed = !continuing"))
check("a finished run needs something to do", resume.contains("it already finished and its result stands"))
check("the check comes before anything starts", (resume.range(of: "it already finished and its result stands")?.lowerBound).map { $0 < resume.range(of: "registry.reserveChildStart")!.lowerBound } == true)
check("a record is not needed to know it finished", resume.contains("(payload?[\"status\"] as? String) == \"completed\""))
check("its budget follows the timeout rule", resume.contains("if continuing {") && resume.contains("SubAgentTerminationRules.resumeBudget("))
check("the original budget stays on record", resume.contains("budgetMinutes: continuing ? nil : minutes"))
check("what it used counts against the total", resume.contains("clock.priorMinutes = priorMinutes"))
check("the one-shot closing request is open again", resume.contains("child.helperClosingAttempted = false"))

check("a final result in the parent is held on to", resume.contains("job.keptParentResult = (parentBlock.content, status)"))
check("…judged by what the block holds, so a kill mid-way keeps it too", resume.contains("SubAgentTerminationRules.holdsFinalResult(payloadStatus: payload?[\"status\"] as? String)"))
check("a queued continuation leaves the block alone", resume.contains("if !continuing {\n                writeParentBlock"))
check("the card goes back to it at the end", hook.contains("if let kept = finished.keptParentResult {") && hook.contains("content: kept.content, status: kept.status"))
let keptArm = between(hook, "if let kept = finished.keptParentResult {", "} else {") ?? ""
check("…and the history is not rewritten", !keptArm.contains("persistFinalDelegateResult") && hook.contains("persistFinalDelegateResult"))
check("a finished result waiting in the queue is not thrown away", resume.contains("if let ended {\n            dropQueuedResult(jobId: ended.jobId)\n        }"))
check("the job carries it", registry.contains("var keptParentResult: (content: String, status: ToolBlockStatus)?"))

let noArg = between(runner, "static func interruptedChildIds(in vm: AIChatViewModel) -> [String] {", "\n    }\n") ?? ""
check("resume with no id still means the interrupted ones only", runner.contains("targets = Self.interruptedChildIds(in: self)") && noArg.contains("== \"running\"") && !noArg.contains("completed"))
check("the parent is told it goes on, in one shape", runner.contains("$0.runSessionId == continuing && $0.state == .running && $0.isContinuation"))

check("the tool text offers it", defs.contains("or give one that finished more to do (`message` required)"))
check("…on the child id", defs.contains("(interrupted, out of time, or finished)"))
check("…with the message rule", defs.contains("action=resume: what the sub agent should do next, required for one that finished."))

try? FileManager.default.removeItem(at: dir)
print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
