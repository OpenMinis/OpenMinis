#!/usr/bin/env swift
// [FIX-261030-16] A sub agent's callback the parent declined
// (`submitProgrammaticPrompt` -> .rejected) was dropped: the delivery was
// marked failed and the parent model never saw the result. Now a decline that
// can clear by itself is retried: after the parent's compaction for
// `session_compacting`, after 2 / 5 / 15 s for a declined enqueue / send /
// exhausted context; anything else still gives up.
//
//   [1] FollowUpRetry (AgentJobRegistry.swift), compiled as shipped
//   [2] source guards: every attempt re-checks the parent (deleted /
//       stopped), the waits, the logs and the delivery states
//
// Run: swift SubAgentCallbackRetryTests.swift   (needs swiftc)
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
let registry = source("Agent/Jobs/AgentJobRegistry.swift")
let pp = source("Agent/Chat/AIChatViewModel+ProgrammaticPrompt.swift")
guard let block = between(registry, "// BEGIN FollowUpRetry", "// END FollowUpRetry") else {
    print("❌ FollowUpRetry block not found"); exit(1)
}

print("[1] the retry policy")
let harness = """
import Foundation
\(block)
func d(_ r: FollowUpRetry) -> String {
    switch r { case .waitForCompaction: return "wait"; case .after(let t): return "after\\(Int(t))"; case .giveUp: return "giveUp" }
}
for reason in ["session_compacting", "enqueue_declined", "send_declined", "context_exhausted",
               "read_only_remote_session", "empty_prompt", "attachments_not_ready", "something_new"] {
    print("\\(reason)=" + (0...3).map { d(FollowUpRetry.next(reason: reason, attempt: $0)) }.joined(separator: ","))
}
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("followup-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! harness.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-o", exe, file.path])
check("the shipped block compiles", cc == 0, ccOut)
if cc != 0 { exit(1) }
var o: [String: String] = [:]
for line in run(exe, []).1.split(separator: "\n") {
    let p = line.split(separator: "=", maxSplits: 1).map(String.init)
    if p.count == 2 { o[p[0]] = p[1] }
}
func r(_ k: String) -> String { o[k] ?? "<missing>" }
check("session_compacting: wait for the compaction to end, up to 3 times, then give up",
      r("session_compacting") == "wait,wait,wait,giveUp", r("session_compacting"))
check("a declined enqueue / send / exhausted context: 2 s, 5 s, 15 s, then give up",
      r("enqueue_declined") == "after2,after5,after15,giveUp" && r("send_declined") == "after2,after5,after15,giveUp"
      && r("context_exhausted") == "after2,after5,after15,giveUp")
check("declines a retry cannot fix give up at once (read-only remote, empty prompt, attachments)",
      r("read_only_remote_session") == "giveUp,giveUp,giveUp,giveUp" && r("empty_prompt") == "giveUp,giveUp,giveUp,giveUp"
      && r("attachments_not_ready") == "giveUp,giveUp,giveUp,giveUp")
check("an unknown reason gives up (no retry loop on something new)", r("something_new") == "giveUp,giveUp,giveUp,giveUp")
// The reasons it names are the ones submitProgrammaticPrompt can return.
for reason in ["session_compacting", "enqueue_declined", "send_declined", "context_exhausted"] {
    let produced = pp.contains("\"\(reason)\"")
    check("'\(reason)' is a reason submitProgrammaticPrompt really returns", produced)
}

print("[2] delivery")
let deliver = between(registry, "static func deliverFollowUp(", "/// [T-sub-agents-sibling-status]") ?? ""
check("runThen hands the callback to deliverFollowUp (attempt 0)",
      registry.contains("await Self.deliverFollowUp(payload: payload, jobId: jobId, parent: parent, childSid: childSid, attempt: 0)"))
check("every attempt re-checks that the parent still exists and was not stopped",
      deliver.contains("guard await ChatStore.shared.sessionExists(id: parent) else {")
      && deliver.contains("guard !vm.delegationResultsAreMuted else {"))
check("compacting: polls isCompacting (1 s, at most 300 s), then delivers",
      deliver.contains("while vm.isCompacting, waited < FollowUpRetry.compactionWaitLimit {")
      && block.contains("static let compactionPoll: TimeInterval = 1") && block.contains("static let compactionWaitLimit: TimeInterval = 300"))
check("backoff: sleeps the delay, then delivers again with attempt + 1",
      deliver.contains("try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))")
      && deliver.components(separatedBy: "attempt: attempt + 1)").count - 1 == 2)
check("while retrying the child shows queued with the reason, not failed",
      deliver.contains("detail: \"waiting for the parent to finish compacting\")")
      && deliver.contains("detail: \"parent declined (\\(reason)), retrying in \\(Int(delay))s\")"))
check("failed only when the policy gives up, with a log line for each step",
      deliver.contains("case .giveUp:") && deliver.contains("giving up after")
      && deliver.contains("retry \\(attempt + 1) in") && deliver.contains("delivering once it finishes"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
