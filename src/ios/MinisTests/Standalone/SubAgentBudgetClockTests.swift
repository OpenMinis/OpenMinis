#!/usr/bin/env swift
// [FEAT-261028-04] A sub agent's time budget: the warning shortly before it
// runs out, `subagent_task action=extend`, and the budget a resume runs on.
//
//   [1] the shipping SubAgentBudgetClock block (SubAgentTermination.swift),
//       compiled standalone: warning lead, warn once per deadline, wrap-up /
//       tool stop / cancel timing, extend (caps, inside the grace, re-arming
//       the warning)
//   [2] the shipping QueuedCallbackReminder block: a queued time warning is
//       listed on the busy parent's next request, once
//   [3] source guards: both runner modes tick the job's clock, wait mode
//       converts on the warning, extend is routed and revokes the wrap-up,
//       resume keeps the original budget, the schema names the new action
//
// Run: swift SubAgentBudgetClockTests.swift   (needs swiftc)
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
let ppSrc = source("Agent/Chat/AIChatViewModel+ProgrammaticPrompt.swift")
guard let clockBlock = between(termSrc, "// BEGIN SubAgentBudgetClock", "// END SubAgentBudgetClock"),
      let reminderBlock = between(ppSrc, "// BEGIN QueuedCallbackReminder", "// END QueuedCallbackReminder") else {
    print("❌ shipping blocks not found"); exit(1)
}

let harness = #"""
import Foundation
var fails = 0
func CHECK(_ label: String, _ ok: Bool) { print("  \(ok ? "✅" : "❌") \(label)"); if !ok { fails += 1 } }
let t0 = Date(timeIntervalSince1970: 1_000_000)
func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

print("[1] SubAgentBudgetClock")
CHECK("lead: a minute for 5 min and up, a fifth below, never under 15 s",
      SubAgentBudgetClock.warnLead(segment: 600) == 60 && SubAgentBudgetClock.warnLead(segment: 300) == 60
      && SubAgentBudgetClock.warnLead(segment: 180) == 36 && SubAgentBudgetClock.warnLead(segment: 60) == 15)

var c = SubAgentBudgetClock(minutes: 10, startedAt: t0)
CHECK("quiet until a minute before", c.tick(now: at(539)) == .none)
CHECK("warns at a minute left", c.tick(now: at(540)) == .warn)
CHECK("...once per deadline", c.tick(now: at(560)) == .none && c.tick(now: at(599)) == .none)
CHECK("asks for the wrap-up at the deadline", c.tick(now: at(600)) == .askWrapUp && c.isWrappingUp)
CHECK("stops a stuck tool 20 s in, once", c.tick(now: at(619)) == .none && c.tick(now: at(620)) == .stopTool
      && c.tick(now: at(621)) == .none)
CHECK("cancels 90 s in", c.tick(now: at(689)) == .none && c.tick(now: at(690)) == .cancel)

// Extension before the warning: the deadline moves, the warning still comes once.
var e = SubAgentBudgetClock(minutes: 10, startedAt: t0)
if case .success(let d) = e.extend(minutes: 5, now: at(100)) { CHECK("extend moves the deadline", d == at(900)) } else { CHECK("extend moves the deadline", false) }
CHECK("total and count", e.totalMinutes == 15 && e.extensions == 1)
CHECK("no warning at the old one", e.tick(now: at(540)) == .none)
CHECK("warning before the new one", e.tick(now: at(840)) == .warn)

// Extension after the warning re-arms it for the new deadline.
var w = SubAgentBudgetClock(minutes: 10, startedAt: t0)
_ = w.tick(now: at(545))
_ = w.extend(minutes: 2, now: at(550))
CHECK("a new deadline warns again", w.tick(now: at(600 + 120 - 30)) == .warn)

// Extension inside the wrap-up grace pulls the run back.
var g = SubAgentBudgetClock(minutes: 1, startedAt: t0)
CHECK("1-minute run warns 15 s before", g.tick(now: at(44)) == .none && g.tick(now: at(45)) == .warn)
CHECK("...and wraps up at 60 s", g.tick(now: at(60)) == .askWrapUp)
_ = g.tick(now: at(80))   // tool stopped
if case .success(let d) = g.extend(minutes: 3, now: at(130)) {
    CHECK("grace extension counts from now, not from the passed deadline", d == at(130 + 180))
} else { CHECK("grace extension counts from now, not from the passed deadline", false) }
CHECK("...back to running: no wrap-up, no tool stop pending", !g.isWrappingUp && g.tick(now: at(200)) == .none)
CHECK("...warns again before the new deadline", g.tick(now: at(310 - 36)) == .warn)

// Caps.
var cap = SubAgentBudgetClock(minutes: 50, startedAt: t0)
CHECK("minutes 1-30", cap.extend(minutes: 0, now: t0) == .failure(.invalidMinutes)
      && cap.extend(minutes: 31, now: t0) == .failure(.invalidMinutes))
CHECK("total stays within 60", cap.extend(minutes: 11, now: t0) == .failure(.budgetCap) && cap.extendableMinutes == 10)
var many = SubAgentBudgetClock(minutes: 1, startedAt: t0)
for _ in 0..<5 { _ = many.extend(minutes: 1, now: t0) }
CHECK("at most 5 extensions", many.extend(minutes: 1, now: t0) == .failure(.extensionCap) && many.extendableMinutes == 0)
CHECK("a rejected extension changes nothing", many.totalMinutes == 6 && many.extensions == 5)
CHECK("clock text", SubAgentBudgetClock.clock(45) == "45s" && SubAgentBudgetClock.clock(65) == "1m05s")

print("[2] QueuedCallbackReminder: time warnings")
typealias C = QueuedCallbackReminder.Candidate
let q = [C(promptId: UUID(), callbackKind: "expiring", jobId: "aaa", title: "Survey", status: "running",
           deferUntilIdle: true, reminderSent: false, timeLeft: "45s"),
         C(promptId: UUID(), callbackKind: "expiring", jobId: "bbb", title: "", status: "running",
           deferUntilIdle: true, reminderSent: true, timeLeft: "50s"),
         C(promptId: UUID(), callbackKind: "finished", jobId: "ccc", title: "Done one", status: "done",
           deferUntilIdle: true, reminderSent: false)]
let pe = QueuedCallbackReminder.pendingExpiring(q)
CHECK("only unreminded warnings", pe.map(\.jobId) == ["aaa"])
CHECK("finished list unchanged by warnings", QueuedCallbackReminder.pending(q).map(\.jobId) == ["ccc"])
let text = QueuedCallbackReminder.expiringText(for: pe) ?? ""
CHECK("names the job, the time left and the extend call",
      text.contains("Survey (job aaa, about 45s left)") && text.contains("action=\"extend\"") && text.contains("user_ask"))
CHECK("nothing pending: no text", QueuedCallbackReminder.expiringText(for: []) == nil)
exit(fails == 0 ? 0 : 1)
"""#

print("[1–2] compiled as shipped")
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("budget-clock-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? ("import Foundation\n" + clockBlock + "\n" + reminderBlock + "\n" + harness).write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("blocks compile standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("all clock and reminder checks pass", status == 0 && !out.contains("❌"))
}

print("[3] source guards")
let runner = source("Agent/Jobs/HelperRunner.swift")
check("both modes tick the job's own clock",
      runner.components(separatedBy: "job.budgetClock?.tick(now: Date()) ?? .none").count - 1 == 2)
check("a conversion keeps the clock (only a missing one is created)",
      runner.contains("if job.budgetClock == nil {\n            job.budgetClock = SubAgentBudgetClock(minutes: minutes, startedAt: startedAt)"))
let waitWarn = between(runner, "case .warn:\n                // [FEAT-261028-04] The parent is blocked", "case .askWrapUp:") ?? ""
check("wait mode turns the warning into a background conversion that carries it",
      waitWarn.contains("job.then = .followUpParent(template: nil)") && waitWarn.contains("convertedForExpiring: true"))
check("background mode delivers the expiring callback",
      runner.contains("self?.deliverExpiringWarning(job: job, child: child, childId: childId, title: title)")
      && runner.contains("AgentCallback(kind: .expiring,"))
let extend = between(runner, "func extendAgent(job: AgentJob", "// MARK: - Run summary") ?? ""
check("extend revokes a wrap-up and tells the child through a steer",
      extend.contains("child.helperWrapUpRevoked = true")
      && extend.contains("child.pendingSteerMessages.append(Self.helperBudgetRevivedNotice("))
check("extend is refused once the run is over", extend.contains("return rejected(\"already_finished\""))
check("extend is an action of the status/steer/cancel path",
      runner.contains("if action == \"extend\" {")
      && source("Agent/Chat/AIChatViewModel+ConcurrentTools.swift").contains("case \"status\", \"steer\", \"cancel\", \"extend\":"))
let resume = between(runner, "func resumeInterruptedHelper(childSessionId", "\n    }\n}") ?? ""
check("resume runs on the recorded budget, not the default",
      resume.contains("SubAgentTerminationStore.shared.record(for: childId)?.budgetMinutes")
      && resume.contains("minutes: minutes, title: title,") && !resume.contains("minutes: Self.helperDefaultMinutes"))
let loop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")
check("the loop gives the tools back when a budget wrap-up is revoked",
      loop.contains("if helperWrapUpInjected, helperWrapUpForBudget {") && loop.contains("tools = makeAgentTools()"))
check("the loop lists queued time warnings on the next request",
      loop.contains("QueuedCallbackReminder.pendingExpiring(candidates)"))
let defs = source("Agent/Chat/AIChatViewModel+ToolDefinitions.swift")
check("schema: extend action, minutes parameter, no stale [Background task …] text",
      defs.contains("enumValues: [\"delegate\", \"status\", \"steer\", \"cancel\", \"resume\", \"extend\"]")
      && defs.contains("\"minutes\": AgentToolParam(type: .integer")
      && !defs.contains("[Background task"))
check("payload notes no longer name agent_status or the old prefix",
      !runner.contains("Use agent_status") && !runner.contains("prefixed [Background task finished"))
check("child prompt states the budget",
      runner.contains("Your wall-clock budget is \\(cfg.budgetMinutes) minutes, and the delegating agent may extend it"))

print("[4] restart notice  [FEAT-261028-04 follow-up]")
let persistence = source("Agent/Chat/AIChatViewModel+Persistence.swift")
check("loading a conversation reports the sub agents a restart cut off",
      persistence.contains("markLostQueuedDelegations()\n        // [FEAT-261028-04] Tell the model about sub agents a restart cut off.\n        notifyInterruptedSubAgents()"))
let notify = between(runner, "func notifyInterruptedSubAgents() {", "static func interruptedChildIds(in vm") ?? ""
check("…only an interrupted record not yet reported, marked before the send, never resumed by itself",
      notify.contains("t.reason == .interrupted, t.interruptNotifiedAt == nil")
      && (notify.range(of: "store.markInterruptNotified(sessionId: c.childId)")?.lowerBound ?? notify.endIndex)
        < (notify.range(of: "self.submitProgrammaticPrompt(text")?.lowerBound ?? notify.startIndex)
      && !notify.contains("resumeInterruptedHelper("))
check("…not for a sub agent, a remote conversation or a stopped parent",
      notify.contains("guard !isHelper, remoteDeviceId == nil, let parentSid = sessionId, !delegationResultsAreMuted"))
check("status lists interrupted runs", runner.contains("\"agents\": entries + interrupted,"))
check("the schema explains the interrupted callback", defs.contains("<agent_callback kind=\\\"interrupted\\\""))
let macRow = (try? String(contentsOf: iosRoot.deletingLastPathComponent().appendingPathComponent("macos/Integration/ChatSessionController.swift"), encoding: .utf8)) ?? ""
check("the Mac maps the new kinds too", macRow.contains("case .interrupted: kind = .interrupted") && macRow.contains("case .expiring: kind = .expiring"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
