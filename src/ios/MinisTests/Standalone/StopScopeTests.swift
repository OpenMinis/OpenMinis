#!/usr/bin/env swift
// [T-stop-scope] The composer's Stop can stop only the current turn (reply +
// its tools) and leave sub agents and scheduled tasks running, or stop
// everything as before.
//
//   [1] cancel(scope:) touches the registry (backlog, sub agents, timers)
//       only for .everything, and mutes sub agent results explicitly there
//   [2] the mute rule: a turn-only stop does not mute sub agent results; a
//       full stop and a card Stop still do (compiled from the real source)
//   [3] a wait-mode subagent_task whose turn is stopped turn-only moves to
//       the background instead of being cancelled
//   [4] the flag's lifecycle: written by every cancel(), cleared by a new
//       turn and by a model-switch cancel
//   [5] the tool bubble's / turn's browser stop reaches only the caller's
//       own tabs, never a sub agent's (compiled from the real source)
//
// Run: swift StopScopeTests.swift   (needs swiftc)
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

let cancelSrc = source("Agent/Chat/AIChatViewModel+Cancel.swift")
let runner = source("Agent/Jobs/HelperRunner.swift")
let pool = source("Agent/BrowserUse/BrowserTabPool.swift")

print("[1] cancel(scope:)")
let cancelBody = between(cancelSrc, "func cancel(scope: StopScope = .everything) {", "\n    }\n}") ?? ""
check("cancel takes a scope, default .everything", !cancelBody.isEmpty)
check("StopScope has exactly currentTurn + everything",
      cancelSrc.contains("enum StopScope: String {") && cancelSrc.contains("case currentTurn") && cancelSrc.contains("case everything"))
let everythingBlock = between(cancelBody, "if let sid = sessionId, scope == .everything {", "stopCurrentCommand()") ?? ""
check("registry sweep sits in the .everything block",
      everythingBlock.contains("dropQueuedDelegations(parent: sid")
      && everythingBlock.contains("cancelAll(parent: sid")
      && everythingBlock.contains("cancelScheduled(createdBy: sid"))
let outside = cancelBody.replacingOccurrences(of: everythingBlock, with: "")
check("…and nowhere else in cancel()",
      !outside.contains("dropQueuedDelegations") && !outside.contains("cancelAll(parent:") && !outside.contains("cancelScheduled("))
check("full stop mutes sub agent results explicitly", everythingBlock.contains("muteDelegationResults(reason: \"user stopped the conversation\")"))
check("turn-only still stops the tool, the loop and a pending user_ask",
      outside.contains("stopCurrentCommand()") && outside.contains("cancelPendingUserAsk()")
      && outside.contains("userDidCancel = true\n        currentTask?.cancel()"))
check("concurrency-slot wait is cancelled for both scopes",
      outside.contains("SessionConcurrencyManager.shared.cancelWait(sessionId: sid)"))
if let flag = cancelBody.range(of: "stopKeepsBackgroundWork = scope == .currentTurn"),
   let loop = cancelBody.range(of: "currentTask?.cancel()") {
    check("flag is written before the loop is cancelled", flag.lowerBound < loop.lowerBound)
} else {
    check("flag is written before the loop is cancelled", false)
}
check("stopByUser passes the scope; a sub agent's own page ignores it",
      runner.contains("func stopByUser(scope: StopScope = .everything) {") && runner.contains("        cancel(scope: scope)\n    }"))
check("snapshot counts the same sources the full stop cancels",
      cancelSrc.contains("registry.activeChildren(parent: sid).filter { $0.isWorking && !$0.looksStuck }.count")
      && cancelSrc.contains("registry.queuedCount(parent: sid)")
      && cancelSrc.contains("registry.liveScheduledJobs(createdBy: sid).count"))

print("[2] mute rule")
check("delegationResultsAreMuted excludes a turn-only stop",
      runner.contains("!Self.delegationResultMayDriveParent(parentCancelled: userDidCancel && !stopKeepsBackgroundWork,"))
guard let ruleBody = between(runner, "static func delegationResultMayDriveParent(parentCancelled: Bool,\n                                               delegationsMuted: Bool) -> Bool {", "\n    }") else {
    print("❌ delegationResultMayDriveParent not found"); exit(1)
}
let muteHarness = """
import Foundation
func rule(parentCancelled: Bool, delegationsMuted: Bool) -> Bool {\(ruleBody)
}
// What delegationResultsAreMuted computes, after the stop scope's flags are set.
func muted(userDidCancel: Bool, keep: Bool, mutedFlag: Bool) -> Bool {
    !rule(parentCancelled: userDidCancel && !keep, delegationsMuted: mutedFlag)
}
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
// cancel(.currentTurn): userDidCancel = true, keep = true, no explicit mute
CHECK("turn-only stop: a sub agent result still reaches the parent", !muted(userDidCancel: true, keep: true, mutedFlag: false))
// cancel(.everything): userDidCancel = true, keep = false, explicit mute
CHECK("full stop: muted", muted(userDidCancel: true, keep: false, mutedFlag: true))
CHECK("full stop, even after the 200 ms cleanup cleared userDidCancel: muted", muted(userDidCancel: false, keep: false, mutedFlag: true))
CHECK("card Stop (sibling case): muted", muted(userDidCancel: false, keep: false, mutedFlag: true))
CHECK("model-switch cancel: muted as before", muted(userDidCancel: true, keep: false, mutedFlag: false))
CHECK("idle parent: not muted", !muted(userDidCancel: false, keep: false, mutedFlag: false))
exit(fails == 0 ? 0 : 1)
"""

print("[3] wait-mode conversion")
let waitLoop = between(runner, "while child.isProcessing {\n            if Task.isCancelled {", "break                                           // full Stop") ?? ""
check("cancelled wait checks the turn-only flag first", waitLoop.contains("if stopKeepsBackgroundWork {"))
check("…and converts to a background run that reports back",
      waitLoop.contains("job.then = .followUpParent(template: nil)")
      && waitLoop.contains("return startBackgroundHelper(")
      && waitLoop.contains("converted: true,\n                                                 convertedByStop: true)"))
check("full Stop still cascades into child.cancel()", runner.contains("if Task.isCancelled, child.isProcessing {\n            child.cancel()"))
check("startBackgroundHelper is synchronous (no cancelled structured context)",
      runner.contains("convertedForExpiring: Bool = false) -> (output: String, success: Bool) {"))
let bgBody = between(runner, "convertedForExpiring: Bool = false) -> (output: String, success: Bool) {", "// MARK: - Time warning") ?? ""
check("…and starts only unstructured Tasks", !bgBody.contains("async let") && bgBody.contains("let mirror = Task { @MainActor"))
check("a stop conversion tells the model not to answer a user message",
      bgBody.contains(": convertedByStop\n                ? \"The user stopped your turn while you were waiting"))
// [T-stop-scope-finished-child] A child that finished inside the poll's sleep,
// with a turn-only Stop in the same window, is "completed", not "cancelled".
check("after the loop, a turn-only Stop alone does not mark a finished child cancelled",
      runner.contains("let stoppedByParent = Task.isCancelled && !stopKeepsBackgroundWork\n            if child.userDidCancel || stoppedByParent { finalStatus = \"cancelled\" }")
      && !runner.contains("if child.userDidCancel || Task.isCancelled { finalStatus = \"cancelled\" }"))

print("[4] flag lifecycle")
let vm = source("Agent/Chat/AIChatViewModel.swift")
check("declared next to delegationResultsMuted", vm.contains("var delegationResultsMuted = false\n") && vm.contains("var stopKeepsBackgroundWork = false"))
check("send() clears it with the other stop flags",
      source("Agent/Chat/AIChatViewModel+Send.swift").contains("userDidCancel = false\n        delegationResultsMuted = false\n        stopKeepsBackgroundWork = false"))
check("queue drain clears it (new turn)",
      source("Agent/Chat/AIChatViewModel+PromptQueue.swift").contains("self.delegationResultsMuted = false\n            self.stopKeepsBackgroundWork = false"))
check("model-switch cancel clears it", (between(cancelSrc, "func cancelWorkBoundToPreviousModel", "func cancel(scope:") ?? "").contains("stopKeepsBackgroundWork = false"))

print("[5] browser stop scope")
let bg = source("Agent/Chat/AIChatViewModel+BackgroundTask.swift")
let stopCmd = between(bg, "func stopCurrentCommand() {", "func clearChat()") ?? ""
check("stopCurrentCommand asks only about its own tabs", stopCmd.contains("browserTabPool.hasLoadingTab(owner: sessionId)"))
check("…and stops only those", stopCmd.contains("browserTabPool.stopLoading(owner: sessionId)") && !stopCmd.contains("stopAllLoading()"))
guard let belongs = between(pool, "    private func loadBelongs(tabId: Int, to owner: String?) -> Bool {", "\n    }"),
      let privileged = between(pool, "    private func isPrivileged(_ owner: String?) -> Bool {", "\n    }") else {
    print("❌ loadBelongs / isPrivileged not found"); exit(1)
}
let poolHarness = """
import Foundation
struct Pool {
    var tabOwner: [Int: String]
    var sessionId: String?
    func isPrivileged(_ owner: String?) -> Bool {\(privileged)
    }
    func loadBelongs(tabId: Int, to owner: String?) -> Bool {\(belongs)
    }
}
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
// Tab 0: the chat's (untagged), 1: tagged with the chat, 2: agent A, 3: agent B.
let p = Pool(tabOwner: [1: "chat", 2: "agentA", 3: "agentB"], sessionId: "chat")
CHECK("chat stop: its untagged tab", p.loadBelongs(tabId: 0, to: "chat"))
CHECK("chat stop: its tagged tab", p.loadBelongs(tabId: 1, to: "chat"))
CHECK("chat stop: not agent A's tab", !p.loadBelongs(tabId: 2, to: "chat"))
CHECK("chat stop: not agent B's tab", !p.loadBelongs(tabId: 3, to: "chat"))
CHECK("agent A stop: its own tab", p.loadBelongs(tabId: 2, to: "agentA"))
CHECK("agent A stop: not the chat's", !p.loadBelongs(tabId: 0, to: "agentA") && !p.loadBelongs(tabId: 1, to: "agentA"))
CHECK("agent A stop: not its sibling's", !p.loadBelongs(tabId: 3, to: "agentA"))
CHECK("no session yet (nil): the chat's tabs only", Pool(tabOwner: [2: "agentA"], sessionId: nil).loadBelongs(tabId: 0, to: nil)
      && !Pool(tabOwner: [2: "agentA"], sessionId: nil).loadBelongs(tabId: 2, to: nil))
exit(fails == 0 ? 0 : 1)
"""

func compileAndRun(_ name: String, _ code: String) {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("stop-scope-\(name)-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
    try? code.write(to: src, atomically: true, encoding: .utf8)
    let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
    check("\(name) harness compiles from the real source", cc == 0)
    if cc != 0 { print(ccOut); return }
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("\(name) checks all pass", status == 0 && !out.contains("❌"))
}
print("[2] mute rule (compiled)")
compileAndRun("mute", muteHarness)
print("[5] browser ownership (compiled)")
compileAndRun("pool", poolHarness)

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
