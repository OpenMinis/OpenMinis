#!/usr/bin/env swift
// [FIX-261030-11] One interrupted-tail rule for the session list's .paused
// badge and the open chat's Resume. Compiles the shipped InterruptedTail block
// from Agent/Chat/ChatStore+Messages.swift and runs it, then guards in source
// that both readers use it and nothing else (they had drifted: only the chat
// knew an unanswered user turn).
//
//   [1] every shape, and the finished tails that must stay nil
//   [2] source guards: both callers on the one rule, both part mappings the
//       same, the Continue marker matches what Stop writes, live sessions
//       excluded on both paths
//
// Run: swift InterruptedTailTests.swift   (needs swiftc)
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

let store = source("Agent/Chat/ChatStore+Messages.swift")
let persistence = source("Agent/Chat/AIChatViewModel+Persistence.swift")
let send = source("Agent/Chat/AIChatViewModel+Send.swift")
let app = source("MinisApp.swift")
guard let block = between(store, "// BEGIN InterruptedTail", "// END InterruptedTail") else {
    print("❌ InterruptedTail block not found"); exit(1)
}

print("[1] shapes")
let harness = """
import Foundation
\(block)
func s(_ user: Bool, _ parts: [InterruptedTail.Part]) -> String { InterruptedTail.shape(isUser: user, parts: parts)?.rawValue ?? "nil" }
print("toolResults=" + s(true, [.toolResult, .toolResult]))
print("toolResultsMixed=" + s(true, [.toolResult, .text("note")]))
print("stopContinue=" + s(true, [.text("<system-reminder>The user stopped the previous response but now wants to continue.</system-reminder>")]))
print("unanswered=" + s(true, [.text("Summarise this file")]))
print("unansweredImage=" + s(true, [.text("What is this?"), .other]))
print("unansweredEmpty=" + s(true, []))
print("pendingToolUse=" + s(false, [.text("Let me look."), .toolUse]))
print("finishedText=" + s(false, [.text("Here is the summary.")]))
print("finishedMedia=" + s(false, [.other]))
print("emptyAssistant=" + s(false, []))
print("blankAssistant=" + s(false, [.text("  \\n ")]))
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("itail-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! harness.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-o", exe, file.path])
check("the shipped block compiles on its own", cc == 0, ccOut)
let out = Set(run(exe, []).1.split(separator: "\n").map(String.init))
func has(_ l: String) -> Bool { out.contains(l) }
check("user row of tool results: the next model call never happened", has("toolResults=tool_results"))
check("tool results mixed with text are not that shape (an unanswered user turn instead)", has("toolResultsMixed=unanswered_user"))
check("Stop's Continue row", has("stopContinue=stop_continue"))
check("a plain user turn with no reply - also what a crash mid plain-text round leaves", has("unanswered=unanswered_user"))
check("…with an image too", has("unansweredImage=unanswered_user"))
check("…and an empty user row", has("unansweredEmpty=unanswered_user"))
check("assistant asking for tools that never ran", has("pendingToolUse=pending_tool_use"))
check("an assistant reply with text: finished", has("finishedText=nil"))
check("an assistant reply with only media: finished", has("finishedMedia=nil"))
check("an assistant row with nothing in it (the error carrier row): resumable", has("emptyAssistant=empty_assistant"))
check("…whitespace only counts as nothing", has("blankAssistant=empty_assistant"))

print("[2] source guards")
check("the list badge asks the one rule",
      store.contains("static func isInterruptedTail(role: MessageRole, parts: [ContentPart]) -> Bool {\n        interruptedTailShape(role: role, parts: parts) != nil")
      && store.contains("InterruptedTail.shape(isUser: role == .user, parts: parts.map {")
      && store.contains("if Self.isInterruptedTail(role: entry.role, parts: entry.parts) {"))
let recheck = between(persistence, "private func recheckCanResumeFromHistory() {", "if isInterrupted {") ?? ""
check("the chat's Resume asks the same rule",
      recheck.contains("let tailShape = InterruptedTail.shape(isUser: lastEntry.role == .user, parts: lastEntry.parts.map {")
      && recheck.contains("let isInterrupted = tailShape != nil"))
check("no second copy of the rule left in either reader (no inline toolResult / marker / toolUse test)",
      !recheck.contains("allSatisfy") && !recheck.contains("The user stopped the previous response")
      && !recheck.contains("isUnansweredUserTurn")
      && !(between(store, "static func isInterruptedTail(", "// BEGIN InterruptedTail") ?? "").contains("allSatisfy"))
// Both mappings send text / toolUse / toolResult to the same Part; the other
// cases (mediaRef, imageData) to .other.
let storeMap = between(store, "InterruptedTail.shape(isUser: role == .user, parts: parts.map {", "})") ?? ""
let chatMap = between(recheck, "parts: lastEntry.parts.map {", "})") ?? ""
func mapping(_ s: String) -> [String] {
    s.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { $0.hasPrefix("case ") }
        .map { line in
            let target = line.components(separatedBy: "return ").last ?? ""
            let source = line.replacingOccurrences(of: "(let t)", with: "").components(separatedBy: ":").first ?? ""
            return source + "->" + target
        }.sorted()
}
check("both readers map parts the same way",
      mapping(storeMap) == ["case .mediaRef->.other", "case .text->.text(t)", "case .toolResult->.toolResult", "case .toolUse->.toolUse"]
      && mapping(chatMap) == ["case .imageData->.other", "case .text->.text(t)", "case .toolResult->.toolResult", "case .toolUse->.toolUse"],
      "\(mapping(storeMap)) \(mapping(chatMap))")
check("the Continue marker is in the row Stop writes",
      block.contains("static let stopContinueMarker = \"The user stopped the previous response\"")
      && send.contains(".text(\"<system-reminder>The user stopped the previous response but now wants to continue."))
check("a live session is never paused: the list excludes active sessions, the chat checks !isProcessing and the tracker",
      app.contains("interruptedSessions.subtracting(activeNow)")
      && persistence.contains("guard let sessionId, !isProcessing, let lastEntry = agentHistory.last else { return }")
      && persistence.contains("if SessionActivityTracker.shared.isActive(sessionId) {"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
