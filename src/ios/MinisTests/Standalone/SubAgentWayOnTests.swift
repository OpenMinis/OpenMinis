#!/usr/bin/env swift
// [FIX-261107-21/22] What the parent is told about a sub agent, so its work is
// not thrown away (a test iPhone Duo, 2026-11-07: three children, nine stream stalls,
// two came back with nothing and the advice "re-delegate").
//
//   [1] the shipping SubAgentTerminationCore block compiled standalone:
//       - a run whose stream stalled is `stalled`, not "the model returned no
//         text"; a later, different error still wins as `model_error`
//       - every ending without an answer recommends the way on that fits it:
//         resume (with the correction it calls for) wherever the same child
//         can go on, re-delegating only when its total budget is used up
//   [2] source guards: the stall counter, the progress digest for every
//       ending without an answer, the note before a re-send, and the running
//       callbacks no longer reporting "Task completed." for a child mid-run
//
// Run: swift SubAgentWayOnTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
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

let termSrc = source("Agent/Jobs/SubAgentTermination.swift")
guard let core = between(termSrc, "// BEGIN SubAgentTerminationCore", "// END SubAgentTerminationCore") else {
    print("❌ SubAgentTerminationCore block not found"); exit(1)
}

let harness = #"""
func out(_ k: String, _ v: Any) { print("R \(k)=\(String(describing: v).replacingOccurrences(of: "\n", with: "\\n"))") }
func cls(_ e: SubAgentRunEnd) -> String { SubAgentTerminationRules.classify(e).reason.rawValue }
func term(_ r: SubAgentTermination.Reason, spent: Int? = nil) -> SubAgentTermination {
    var t = SubAgentTermination(sessionId: "CHILD-1", jobId: "J", parentSessionId: "P", reason: r, startedAt: Date())
    t.budgetMinutes = 10
    t.spentMinutes = spent
    t.endedAt = Date()
    return t
}
@MainActor func main() {
    out("stall.noError", cls(SubAgentRunEnd(loopStatus: "completed", hasFinalAnswer: false, stallCount: 3)))
    out("stall.withStallError", cls(SubAgentRunEnd(loopStatus: "completed",
        errorText: "Service temporarily unavailable: No response from the server for 120 seconds — the stream stalled mid-generation",
        hasFinalAnswer: false, stallCount: 1)))
    out("stall.laterOtherError", cls(SubAgentRunEnd(loopStatus: "completed", errorText: "HTTP 401: invalid key",
        hasFinalAnswer: false, stallCount: 2)))
    out("stall.butAnswered", cls(SubAgentRunEnd(loopStatus: "completed", hasFinalAnswer: true, stallCount: 2)))
    out("stall.butCancelled", cls(SubAgentRunEnd(loopStatus: "cancelled", hasFinalAnswer: false, stallCount: 2)))
    out("stall.butTimedOut", cls(SubAgentRunEnd(loopStatus: "timeout", hasFinalAnswer: false, stallCount: 2)))
    out("noStall.noText", cls(SubAgentRunEnd(loopStatus: "completed", hasFinalAnswer: false)))
    out("stall.detail", SubAgentTerminationRules.classify(SubAgentRunEnd(loopStatus: "completed", hasFinalAnswer: false, stallCount: 3, stallSeconds: 120)).detail ?? "")
    for r: SubAgentTermination.Reason in [.timeout, .stalled, .modelError, .toolError, .interrupted, .cancelled] {
        out("advice.\(r.rawValue)", SubAgentTerminationRules.nextStepAdvice(term(r)))
        out("note.\(r.rawValue)", SubAgentTerminationRules.noAnswerNote(term(r)))
    }
    out("advice.usedUp", SubAgentTerminationRules.nextStepAdvice(term(.stalled, spent: 60)))
    var withProgress = term(.stalled)
    withProgress.progress = "--- Progress ---"
    out("progress.stalled", SubAgentTerminationRules.resultWithProgress("", withProgress) ?? "nil")
}
MainActor.assumeIsolated { main() }
"""#

print("[1] classification and advice (real SubAgentTerminationCore)")
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("subagent_wayon_\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let mainFile = tmp.appendingPathComponent("main.swift")
let appDirectories = "enum AppDirectories { static var library: URL { FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0] } }\n"
try? ("import Foundation\n" + appDirectories + core + "\n" + harness).write(to: mainFile, atomically: true, encoding: .utf8)
let exe = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-swift-version", "5", mainFile.path, "-o", exe])
guard cs == 0 else { print("❌ compile failed\n\(cout)"); exit(1) }
let (_, rout) = run(exe, [])
var r: [String: String] = [:]
for line in rout.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}
check("stalls with no error recorded -> stalled (was \"no text\")", r["stall.noError"] == "stalled")
check("stalls whose last error is the stall -> stalled", r["stall.withStallError"] == "stalled")
check("a different error after the stalls -> model_error", r["stall.laterOtherError"] == "model_error")
check("an answer after stalls -> completed", r["stall.butAnswered"] == "completed")
check("a Stop after stalls -> cancelled", r["stall.butCancelled"] == "cancelled")
check("a timeout after stalls -> timeout", r["stall.butTimedOut"] == "timeout")
check("no stall, no text -> model_error as before", r["noStall.noText"] == "model_error")
check("the detail names the count and the silence", (r["stall.detail"] ?? "").contains("3 times") && (r["stall.detail"] ?? "").contains("120 s"))
let resumeCall = "action=\\\"resume\\\", child_session_id=\\\"CHILD-1\\\""
for reason in ["timeout", "stalled", "model_error", "tool_error", "interrupted", "cancelled"] {
    let a = r["advice.\(reason)"] ?? ""
    check("\(reason): advice resumes the same child", a.contains(resumeCall) || a.contains("action=\"resume\", child_session_id=\"CHILD-1\""))
    check("\(reason): the note no longer says re-delegate", !(r["note.\(reason)"] ?? "").contains("Re-delegate with a narrower task"))
}
check("stalled: the correction is to keep tool calls small", (r["advice.stalled"] ?? "").contains("about 4 KB") && (r["advice.stalled"] ?? "").contains("append=true"))
check("tool_error: the correction is about the failing call", (r["advice.tool_error"] ?? "").contains("how to fix or avoid that call"))
check("model_error: another model if it keeps failing", (r["advice.model_error"] ?? "").contains("model_choice"))
check("interrupted: as it is, message optional", (r["advice.interrupted"] ?? "").contains("a message is optional"))
check("budget used up: delegate only what is left, no resume", (r["advice.usedUp"] ?? "").contains("cannot be resumed") && !(r["advice.usedUp"] ?? "").contains("action=\\\"resume\\\""))
check("a stalled run with progress returns note + advice + progress", (r["progress.stalled"] ?? "").contains("termination_reason=stalled") && (r["progress.stalled"] ?? "").contains("--- Progress ---"))

print("[2] source guards")
let vm = source("Agent/Chat/AIChatViewModel.swift")
let sse = source("Agent/Chat/AIChatViewModel+SSEStream.swift")
let loop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")
let runner = source("Agent/Jobs/HelperRunner.swift")
check("the VM keeps a per-run stall count", vm.contains("var helperStallCount = 0") && vm.contains("var helperStallHintSent = false"))
check("the watchdog counts a helper's stall", sse.contains("guard self.helperConfig != nil else { return }\n                    self.helperStallCount += 1"))
check("the runner resets both at a fresh and a resumed run",
      runner.components(separatedBy: "child.helperStallCount = 0   // [FIX-261107-22]\n").count - 1 == 2)
check("the ending is classified with the stalls", termSrc.contains("stallCount: child.helperStallCount, stallSeconds: child.helperStallSeconds"))
check("the error on the assistant row is used when errorMessage is empty",
      termSrc.contains("let runError = child.errorMessage\n            ?? child.messages.last(where: { $0.role == .assistant })?.error"))
check("every ending without an answer carries the progress digest", termSrc.contains("if reason != .completed {\n            t.progress"))
check("both re-send paths add the note first",
      loop.contains("if let note = helperNotesBeforeResend(after: streamError) {")
      && loop.contains("if let note = helperNotesBeforeResend(after: retryError) {"))
check("the turn-start steer and the re-send share one writer",
      loop.components(separatedBy: "await appendHelperNote(note, beforeMessageAt: msgIdx)").count - 1 == 3)
check("the stall note goes once per run and carries queued steers",
      loop.contains("if !helperStallHintSent,") && loop.contains("helperStallHintSent = true")
      && loop.contains("pendingSteerMessages.removeAll()\n        }\n        return notes.isEmpty ? nil"))
check("running callbacks read the agent's own latest text, not \"Task completed.\"",
      !runner.contains("SendPromptIntent.extractResponseText(from: child)")
      && runner.components(separatedBy: "Self.runningAgentText(child)").count - 1 == 3)

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
