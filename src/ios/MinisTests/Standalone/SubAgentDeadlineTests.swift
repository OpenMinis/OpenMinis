#!/usr/bin/env swift
// [FIX-261102-13] A sub agent out of time reports what it has on time, whatever
// it is doing, and the same child can be sent on. Aligned with Windows
// d4a85c719 and Android 49d81f6d3; found on iOS by INV-261102-06.
//
//   [1] R1 / R2 timelines: the shipping SubAgentBudgetClock on a fake clock,
//       through a model of the child whose rules [5] pins against the sources.
//       Without the new rules the old ones are injected, so on the old code
//       these fail on what the run did, not on a compile error.
//   [2] the shipping digest, advice and record (old records still decode)
//   [3] the clock: a cut refuses extend; budget across runs shares the total
//   [4] resume: budget rule, and a child still stopping a command
//   [5] source guards, and the wording against the Windows source
//
// This is a model of the loop, not the real AgentLoop: no real model, device or
// cancel path runs here.
//
// Run: swift SubAgentDeadlineTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repoRoot = iosRoot.deletingLastPathComponent().deletingLastPathComponent()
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
func count(_ s: String, _ n: String) -> Int { s.components(separatedBy: n).count - 1 }
func compileAndRun(_ name: String, _ code: String) -> (ok: Bool, out: [String: String], err: String) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("deadline-\(name)-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("main.swift")
    try! code.write(to: file, atomically: true, encoding: .utf8)
    let exe = dir.appendingPathComponent("t").path
    let (cc, ccOut) = run(["xcrun", "swiftc", "-suppress-warnings", "-o", exe, file.path])
    guard cc == 0 else {
        return (false, [:], ccOut.components(separatedBy: "\n").filter { $0.contains("error:") }.prefix(6).joined(separator: "\n"))
    }
    var o: [String: String] = [:]
    for line in run([exe]).1.split(separator: "\n") {
        let kv = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        if kv.count == 2 { o[kv[0]] = kv[1] }
    }
    return (true, o, "")
}

let termSrc = source("Agent/Jobs/SubAgentTermination.swift")
let clockBlock = between(termSrc, "// BEGIN SubAgentBudgetClock", "// END SubAgentBudgetClock") ?? ""
let coreBlock = between(termSrc, "// BEGIN SubAgentTerminationCore", "// END SubAgentTerminationCore") ?? ""
check("the shipping blocks are found", !clockBlock.isEmpty && !coreBlock.isEmpty)

// MARK: [1]
print("[1] R1 / R2 timelines (t = seconds after the deadline)")
let oldRules = clockBlock.contains("static func skipsTool(") ? "" : """
extension SubAgentBudgetClock {
    // The rules of the code before FIX-261102-13.
    static func skipsTool(wrapUpRequested: Bool, wrapUpRevoked: Bool) -> Bool { false }
    static func cutsModelWait(_ action: Action, awaitingModel: Bool) -> Bool { false }
    mutating func markCut() -> Bool { true }
}
"""
let timelines = """
import Foundation
\(clockBlock)
\(oldRules)
let hasDigest = \(coreBlock.contains("static func progressDigest(") ? "true" : "false")
enum Phase {
    case request(until: Double, tool: Double?, textFrom: Double?, wrapUp: Bool)
    case tool(until: Double, stoppable: Bool)
}
struct Run { var wrapUpSent = false; var toolStarted = false; var endedAt = 0.0; var ending = "" }

/// The child, by the rules of the loop: a returned tool call goes through
/// skipsTool; the wrap-up goes out at the top of the next round; the watcher
/// acts on the clock's tick.
func simulate(_ start: Phase, wrapUpTakes: Double, wrapUpAnswers: Bool = true) -> Run {
    var r = Run(), phase = start
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    var clock = SubAgentBudgetClock(minutes: 1, startedAt: t0)
    func sendWrapUp(_ t: Double) { r.wrapUpSent = true; phase = .request(until: t + wrapUpTakes, tool: nil, textFrom: wrapUpAnswers ? t + wrapUpTakes : nil, wrapUp: true) }
    func cut(_ t: Double) -> Run { r.endedAt = t; r.ending = hasDigest ? "cut+progress" : "cut+nothing"; return r }
    var t = -1.0
    while t < 200 {
        switch clock.tick(now: t0.addingTimeInterval(60 + t)) {
        case .stopTool:
            var awaiting = false
            if case .request(_, _, let textFrom, let wrapUp) = phase { awaiting = !wrapUp && !(textFrom.map { t >= $0 } ?? false) }
            if case .tool(_, true) = phase { sendWrapUp(t) }
            if SubAgentBudgetClock.cutsModelWait(.stopTool, awaitingModel: awaiting), clock.markCut() { return cut(t) }
        case .cancel:
            if clock.markCut() { return cut(t) }
        default: break
        }
        switch phase {
        case .request(let until, let tool, _, let wrapUp) where t >= until:
            if wrapUp {
                r.endedAt = t; r.ending = wrapUpAnswers ? "answer" : (hasDigest ? "empty+progress" : "empty+nothing")
                return r
            }
            if let tool {
                if SubAgentBudgetClock.skipsTool(wrapUpRequested: clock.isWrappingUp, wrapUpRevoked: false) { sendWrapUp(t) }
                else { r.toolStarted = true; phase = .tool(until: t + tool, stoppable: true) }
            } else { r.endedAt = t; r.ending = "answer"; return r }
        case .tool(let until, _) where t >= until:
            if clock.isWrappingUp { sendWrapUp(t) } else { r.ending = "ran on"; return r }
        default: break
        }
        t += 0.5
    }
    r.ending = "never ended"
    return r
}
func show(_ k: String, _ r: Run) { print("\\(k)=\\(r.ending)|\\(Int(r.endedAt))|sent=\\(r.wrapUpSent)|tool=\\(r.toolStarted)") }
show("ok", simulate(.tool(until: 500, stoppable: true), wrapUpTakes: 30))
show("thinking", simulate(.request(until: 25, tool: 500, textFrom: nil, wrapUp: false), wrapUpTakes: 30))
show("writing", simulate(.request(until: 25, tool: 500, textFrom: 5, wrapUp: false), wrapUpTakes: 30))
show("early", simulate(.request(until: 10, tool: 500, textFrom: nil, wrapUp: false), wrapUpTakes: 30))
show("r2", simulate(.tool(until: 50, stoppable: false), wrapUpTakes: 45))
show("r2b", simulate(.tool(until: 0, stoppable: true), wrapUpTakes: 95, wrapUpAnswers: false))
show("wrapUpKeepsGrace", simulate(.tool(until: 0, stoppable: true), wrapUpTakes: 60))
show("emptyWrapUp", simulate(.tool(until: 0, stoppable: true), wrapUpTakes: 10, wrapUpAnswers: false))
"""
let tl = compileAndRun("timelines", timelines)
check("the timeline harness compiles", tl.ok, tl.err)
func tlIs(_ label: String, _ k: String, _ want: String) { check(label, tl.out[k] == want, "got \(tl.out[k] ?? "<missing>") want \(want)") }
tlIs("normal: tool stopped at +20, wrap-up answers", "ok", "answer|50|sent=true|tool=false")
tlIs("R1: thinking past the patience is cut at +20 with progress; the tool never starts", "thinking", "cut+progress|20|sent=false|tool=false")
tlIs("R1: a call back after the deadline, already writing: its tool does not start, the wrap-up goes out", "writing", "answer|55|sent=true|tool=false")
tlIs("R1: back inside the patience: its tool does not start either", "early", "answer|40|sent=true|tool=false")
tlIs("R2: a wrap-up too late to finish is cut at +90 and the progress goes back", "r2", "cut+progress|90|sent=true|tool=false")
tlIs("R2: reasoning through the wrap-up: cut at +90, progress goes back", "r2b", "cut+progress|90|sent=true|tool=false")
tlIs("the wrap-up itself is not cut at +20, it keeps the whole grace", "wrapUpKeepsGrace", "answer|60|sent=true|tool=false")
tlIs("a wrap-up that comes back empty still hands back the progress", "emptyWrapUp", "empty+progress|10|sent=true|tool=false")

// MARK: [2][3][4]
print("[2][3][4] the shipping digest, record, clock and resume rules")
let rules = """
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
\(clockBlock)
func p(_ k: String, _ v: Any) { print("\\(k)=\\("\\(v)".replacingOccurrences(of: "\\n", with: "¶"))") }
typealias R = SubAgentTerminationRules
func step(_ n: String, _ s: String, _ o: String) -> R.ToolStep { R.ToolStep(name: n, status: s, output: o) }
let steps = [step("a", "success", "first   output"), step("b", "failed", "exit 1"),
             step("c", "cancelled", "<system-reminder>The user cancelled this operation.</system-reminder>\\npartial"),
             step("d", "running", "")]
let digest = R.progressDigest(steps: steps, turns: 7, texts: ["", "Half way.\\n<system-reminder>x</system-reminder>"])
p("digest", digest)
p("digest.empty", R.progressDigest(steps: [], turns: 0, texts: []).split(separator: "\\n").count)
let many = (0..<30).map { step("t\\($0)", "success", "x") }
let big = R.progressDigest(steps: many, turns: 30, texts: [String(repeating: "y", count: 5000) + "END"])
p("big.last", big.contains("the last 12 of 30") && big.contains("- t29 →") && !big.contains("- t17 →"))
p("big.tail", big.contains("…y") && big.contains("END") && !big.contains(String(repeating: "y", count: 3100)))
p("strip", R.stripReminders("a<system-reminder>b</system-reminder>c") + "/" + R.stripReminders("a<system-reminder>open"))

var t = SubAgentTermination(sessionId: "C", jobId: "J", parentSessionId: "P", reason: .timeout, startedAt: Date(timeIntervalSince1970: 0))
t.detail = "the time budget and the wrap-up grace ran out"
t.progress = "--- Progress ---"
t.timeBudgetEnded = true
let body = AIChatViewModelText.result("ignored", t)
p("body.ends", body.hasSuffix("\\n--- Progress ---"))
p("body.way", body.contains("child_session_id=\\"C\\"") && body.contains("can be continued") && body.contains("up to 60 left"))
p("body.noredelegate", !body.contains("Re-delegate") && !body.contains("ignored"))
p("payload.flag", (t.payload()["time_budget_ended"] as? Bool) == true)
t.spentMinutes = 60
p("usedup", R.continueAdvice(t).contains("cannot be continued"))
t.spentMinutes = 45; t.budgetMinutes = 10
p("left", t.minutesLeft)
t.spentMinutes = nil; t.budgetMinutes = 10
p("left.old", t.minutesLeft)
enum AIChatViewModelText {
    static func result(_ r: String, _ t: SubAgentTermination) -> String { R.resultWithProgress(r, t) ?? "" }
}
let old = #"{"sessionId":"C","jobId":"J","reason":"timeout","startedAt":0,"partialOutputAvailable":false,"closingAttempted":false}"#
let oldT = try? JSONDecoder().decode(SubAgentTermination.self, from: Data(old.utf8))
p("old.reads", oldT.map { ($0.timeBudgetEnded ?? false) == false && $0.progress == nil } ?? false)
var plain = SubAgentTermination(sessionId: "C", jobId: "J", parentSessionId: nil, reason: .completed, startedAt: Date(timeIntervalSince1970: 0))
p("payload.none", plain.payload()["time_budget_ended"] == nil)

let t0 = Date(timeIntervalSince1970: 0)
var c = SubAgentBudgetClock(minutes: 5, startedAt: t0)
c.priorMinutes = 50
p("shared", "\\(c.totalMinutes),\\(c.lifetimeMinutes),\\(c.extendableMinutes)")
if case .failure(let e) = c.extend(minutes: 6, now: t0) { p("shared.over", e.rawValue) } else { p("shared.over", "ok") }
if case .success = c.extend(minutes: 5, now: t0) { p("shared.fits", "ok") } else { p("shared.fits", "refused") }
p("shared.none", c.extendableMinutes)
var d = SubAgentBudgetClock(minutes: 1, startedAt: t0)
_ = d.tick(now: t0.addingTimeInterval(60))
p("cut.marked", d.markCut())
if case .failure(let e) = d.extend(minutes: 1, now: t0.addingTimeInterval(70)) { p("cut.extend", e.rawValue) } else { p("cut.extend", "ok") }
var e = SubAgentBudgetClock(minutes: 1, startedAt: t0)
_ = e.tick(now: t0.addingTimeInterval(60))
_ = e.extend(minutes: 1, now: t0.addingTimeInterval(70))
p("race.extensionWins", e.markCut())
p("race.notCut", e.isCut)
typealias S = SubAgentBudgetClock
p("skip.asked", S.skipsTool(wrapUpRequested: true, wrapUpRevoked: false))
p("skip.revoked", S.skipsTool(wrapUpRequested: true, wrapUpRevoked: true))
p("skip.none", S.skipsTool(wrapUpRequested: false, wrapUpRevoked: false))
p("cuts.tool", S.cutsModelWait(.stopTool, awaitingModel: true))
p("cuts.notWaiting", S.cutsModelWait(.stopTool, awaitingModel: false))
p("cuts.otherTick", S.cutsModelWait(.cancel, awaitingModel: true))

func rb(_ asked: Int?, _ orig: Int?, _ left: Int) -> String { "\\(R.resumeBudget(asked: asked, original: orig, left: left, fallback: 10))" }
p("rb.default", rb(nil, 10, 50))
p("rb.smaller", rb(nil, 30, 12))
p("rb.fallback", rb(nil, nil, 50))
p("rb.asked", rb(20, 10, 50))
p("rb.over", rb(21, 10, 20))
p("rb.usedup", rb(5, 10, 0))
p("byBudget.cut", R.stopIsBudget(stoppedForTimeout: true, toolStopForBudget: false, userDidCancel: true))
p("byBudget.tool", R.stopIsBudget(stoppedForTimeout: false, toolStopForBudget: true, userDidCancel: false))
p("byBudget.person", R.stopIsBudget(stoppedForTimeout: false, toolStopForBudget: true, userDidCancel: true))
p("byBudget.plain", R.stopIsBudget(stoppedForTimeout: false, toolStopForBudget: false, userDidCancel: true))
p("cap.same", R.totalBudgetMinutes == SubAgentBudgetClock.maxTotalMinutes)
p("stop.loop", R.stillStopping(activeLoops: 1, isProcessing: false))
p("stop.processing", R.stillStopping(activeLoops: 0, isProcessing: true))
p("stop.idle", R.stillStopping(activeLoops: 0, isProcessing: false))
"""
let ru = compileAndRun("rules", rules)
check("the shipping rules compile with this suite", ru.ok, ru.err)
func is_(_ label: String, _ k: String, _ want: String) { check(label, ru.out[k] == want, "got \(ru.out[k] ?? "<missing>") want \(want)") }
let dg = ru.out["digest"] ?? ""
check("digest: the header says the app wrote it", dg.hasPrefix("--- Progress up to the cut-off (assembled by the app from the run; the agent did not write this) ---"), dg)
check("digest: the step counts", dg.contains("Steps: 7 turns, 4 tool calls (1 done, 1 failed, 2 unfinished)."), dg)
check("digest: what it wrote, without notes", dg.contains("What it wrote:¶Half way."), dg)
check("digest: finished tools with their results", dg.contains("- a → success: first output") && dg.contains("- b → failed: exit 1"), dg)
check("digest: stopped and running tools read as unfinished", dg.contains("- c → unfinished: partial") && dg.contains("- d → unfinished, no result"), dg)
check("digest: no note blames a user", !dg.contains("system-reminder") && !dg.contains("user cancelled"), dg)
is_("digest: nothing to say is still two lines", "digest.empty", "2")
is_("digest: the newest 12 tools survive", "big.last", "true")
is_("digest: the end of the text survives the cap", "big.tail", "true")
is_("reminders are stripped, an unclosed one too", "strip", "ac/a")
is_("the parent's result ends in the progress", "body.ends", "true")
is_("…and names the way on with child_session_id and what is left", "body.way", "true")
is_("…and no longer says to re-delegate", "body.noredelegate", "true")
is_("time_budget_ended is in the payload when true", "payload.flag", "true")
is_("…absent otherwise", "payload.none", "true")
is_("nothing left: says it cannot be continued", "usedup", "true")
is_("minutes left: 60 less what it had", "left", "15")
is_("…a record with no spent minutes counts its budget", "left.old", "50")
is_("a record from before these fields still reads", "old.reads", "true")
is_("a continued run shares the total", "shared", "5,55,5")
is_("…extend past the total is refused", "shared.over", "budget_cap")
is_("…up to it is fine", "shared.fits", "ok")
is_("…then nothing is extendable", "shared.none", "0")
is_("the watcher marks the cut", "cut.marked", "true")
is_("extend after the cut is refused", "cut.extend", "cut_off")
is_("an extension that got in first stops the cut", "race.extensionWins", "false")
is_("…and the run is not cut", "race.notCut", "false")
is_("no new tool once the wrap-up is asked", "skip.asked", "true")
is_("…an extension not yet read by the loop lifts that", "skip.revoked", "false")
is_("…nor before the deadline", "skip.none", "false")
is_("patience over: a model wait is cut", "cuts.tool", "true")
is_("…a turn writing text or the wrap-up is not", "cuts.notWaiting", "false")
is_("…and only at the patience tick", "cuts.otherTick", "false")
is_("resume, no minutes: its original budget", "rb.default", "minutes(10)")
is_("…or what is left, if smaller", "rb.smaller", "minutes(12)")
is_("…or the default with no record", "rb.fallback", "minutes(10)")
is_("resume, minutes given", "rb.asked", "minutes(20)")
is_("resume over what is left is refused", "rb.over", "tooMany(left: 20)")
is_("resume with nothing left is refused", "rb.usedup", "usedUp")
is_("a cut says the budget stopped it", "byBudget.cut", "true")
is_("a tool the clock stopped says so", "byBudget.tool", "true")
is_("a person's Stop after that keeps its words", "byBudget.person", "false")
is_("a plain Stop keeps its words", "byBudget.plain", "false")
is_("the total is one number in both blocks", "cap.same", "true")
is_("a loop still alive: still stopping, though isProcessing is false", "stop.loop", "true")
is_("still processing: still stopping", "stop.processing", "true")
is_("settled: free to resume", "stop.idle", "false")

// MARK: [5]
print("[5] source guards")
let runner = source("Agent/Jobs/HelperRunner.swift"), loop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")
let tools = source("Agent/Chat/AIChatViewModel+ConcurrentTools.swift"), turnEnd = source("Agent/Chat/AIChatViewModel+TurnCompletion.swift")
let sse = source("Agent/Chat/AIChatViewModel+SSEStream.swift"), defs = source("Agent/Chat/AIChatViewModel+ToolDefinitions.swift")
let registry = source("Agent/Jobs/AgentJobRegistry.swift")
check("the tool path stops a call once the time is up", tools.contains("SubAgentBudgetClock.skipsTool(wrapUpRequested: helperWrapUpRequested, wrapUpRevoked: helperWrapUpRevoked)"))
check("…with the Not-run result", tools.contains("SubAgentTerminationRules.toolNotRunText"))
check("the loop flags a model wait, the wrap-up turn excluded", loop.contains("helperAwaitingModel = !helperWrapUpInjected"))
check("…text ends the wait", sse.contains("helperAwaitingModel = false"))
check("…and tools do", loop.contains("helperAwaitingModel = false"))
check("the loop counts itself in and out", loop.contains("helperActiveLoops += 1") && loop.contains("defer { helperActiveLoops -= 1 }"))
check("both watchers go through the same cut",
      count(runner, "Self.patienceOver(job: job, child: child, childId: childId)") == 2 && count(runner, "Self.cutChildForBudget(job: job, child: child, childId: childId,") >= 2)
check("the cut flags the timeout before cancel()", runner.contains("child.helperStoppedForTimeout = true\n        child.cancel()"))
check("the wait after a cut is short and bounded", runner.contains("static let helperCutSettleSeconds") && runner.contains("Self.awaitChildSettled(child)")
      && !runner.contains("awaitChildIdle(child, seconds: Self.helperWrapUpGraceSeconds)"))
check("a stopped tool and a cut response name the budget", tools.contains("SubAgentTerminationRules.timeCutToolReminder") && count(turnEnd, "SubAgentTerminationRules.timeCutResponseReminder") == 2)
check("…a person's Stop keeps its words", tools.contains("The user cancelled this operation.") && count(turnEnd, "The user stopped this response.") == 2)
check("every tool cancel site uses the choice", count(tools, "<system-reminder>The user cancelled this operation.") == 1 && count(tools, "toolCancelReminder") >= 5)
check("extend after the cut is refused with the way on", runner.contains("\"cut_off\"") && runner.contains("Too late to extend: its time budget ran out and the run was cut off"))
check("resume takes message, minutes and job_id", runner.contains("ResumeAsk(args:") && runner.contains("childOfJob("))
check("resume refuses a child still stopping", runner.contains("it is still stopping a command from its last run; try again in a moment"))
check("a continued run is not reported as resumed-after-loss", runner.contains("job.wasResumed = !continuing"))
check("a queued continue keeps its message and minutes", runner.contains("\"__resume_child\": childId, \"tool_title\": title, \"message\": ask.message ?? NSNull(), \"minutes\": ask.minutes ?? NSNull()"))
check("the parent's history is not rewritten to running", !between(runner, "func resumeInterruptedHelper(", "\n    }\n}\n").map { $0.contains("persistFinalDelegateResult") }!)
check("a run killed while continued is still found", runner.contains("SubAgentTerminationStore.shared.record(for: child)?.reason == .running"))
check("a wrap-up that answered tells the parent it can go on", registry.contains("continueOptions(termination)") && runner.contains("continueOptions(termination)"))

let winTool = (try? String(contentsOf: repoRoot.appendingPathComponent("src/windows/crates/minis-agent/src/agents/tool.rs"), encoding: .utf8)) ?? ""
let sentences = [
    "A sub agent is never held past its time: when it runs out, you get a finished callback on time with what it wrote or, if it could not finish, the progress so far. That is not the end of it: a run that timed out can be continued with action=resume and its child_session_id (with `message` and optionally `minutes`). The same sub agent goes on with all its context, so do that instead of delegating the work again. Its runs share the 60 minute total. Once a run is cut off, extend is refused: use resume.",
    "Refused once it is cut off: use resume then.",
    "action=status/steer/cancel/extend/resume. The job_id this tool returned",
    "action=extend: required. Minutes to add to the sub agent's time budget (1-30).",
    "action=resume: optional, the time budget of the run that goes on (default its original budget). What a sub agent has had in all its runs counts towards the same 60 minutes.",
]
for s in sentences { check("tool text same as Windows: \(s.prefix(48))…", defs.contains(s) && winTool.contains(s)) }
// [UI-261102-03, FEAT-261102-03] Each platform rewrites these sentences on its
// own, so they are pinned here and not against Windows' source.
check("resume's text is iOS's own for now", defs.contains("continue one that timed out, or give one that finished more to do (`message` required); each goes on in the same session with all its context and within the 60 minute total; `job_id`/`child_session_id` for one, omit both for all interrupted ones.")
      && defs.contains("action=resume only, optional. The child_session_id of one sub agent to send on (interrupted, out of time, or finished). Omit it and job_id to resume every interrupted sub agent in this conversation."))
let budgetEnd = "When it runs out the sub agent gets one turn without tools to write its deliverable. A model call already under way that has written nothing about 20 s later is stopped, and the app returns the progress so far in its place; a reply that has started writing, and the wrap-up turn itself, get up to 90 s. A run that ends without an answer is returned with status=timeout, its progress so far and how to send it on; action=resume then continues it."
check("the tool text says what really happens when the time runs out", defs.contains(budgetEnd) && !defs.contains("is stopped 90 s later"))
check("…with the numbers the clock uses", clockBlock.contains("static let wrapUpToolPatience: TimeInterval = 20") && clockBlock.contains("static let wrapUpGrace: TimeInterval = 90"))
check("the expiring options say the same", runner.contains("that has written nothing about \\(Int(SubAgentBudgetClock.wrapUpToolPatience)) s later is stopped")
      && runner.contains("get up to \\(Int(SubAgentBudgetClock.wrapUpGrace)) s. The result arrives as a finished callback.") && !runner.contains("then it is stopped"))
check("the expiring options say what too late means", runner.contains("Too late is not lost: once it is cut off, extend is refused, but its progress comes back on time and action=resume with its child_session_id continues it.")
      && winTool.contains("Too late is not lost: once it is cut off, extend is refused, but its progress comes back on time and action=resume with its child_session_id continues it."))
check("the child's notice matches Windows", runner.contains("[The delegating agent received what you had when your time ran out and is sending you on, with a new time budget of \\(minutes) min.")
      && winTool.contains("[The delegating agent received what you had when your time ran out and is sending you on, with a new time budget of {minutes} min."))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
