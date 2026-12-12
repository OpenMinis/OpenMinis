#!/usr/bin/env swift
// [FIX-261030-11 F5] An early failure's error carrier row is stored.
//
// persistErrorInfo writes an empty assistant row to hold error_info for a turn
// that failed before any output. ChatStore.appendMessages dropped every
// assistant row with nothing to echo (the `400 content or tool_calls must be
// set` guard), so the carrier never reached the store and the following
// UPDATE found no row: the error was lost on every reload. Now the carrier
// carries its error from the INSERT on, and the filter keeps such a row.
//
//   [1] StoredAssistantRow (compiled from ChatStore+Messages.swift)
//   [2] source guards: the filter asks it, the carrier is inserted with its
//       error, and every provider still skips an empty assistant turn when it
//       builds a request (so a stored carrier cannot bring the 400 back)
//
// Run: swift ErrorCarrierRowTests.swift   (needs swiftc)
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
guard let block = between(store, "// BEGIN StoredAssistantRow", "// END StoredAssistantRow") else {
    print("❌ StoredAssistantRow block not found"); exit(1)
}

print("[1] which assistant rows are stored")
let harness = """
\(block)
print("content=\\(StoredAssistantRow.isKept(hasEchoableContent: true, errorInfo: nil))")
print("contentAndError=\\(StoredAssistantRow.isKept(hasEchoableContent: true, errorInfo: "HTTP 401"))")
print("carrier=\\(StoredAssistantRow.isKept(hasEchoableContent: false, errorInfo: "HTTP 401 Invalid API key"))")
print("emptyNoError=\\(StoredAssistantRow.isKept(hasEchoableContent: false, errorInfo: nil))")
print("emptyBlankError=\\(StoredAssistantRow.isKept(hasEchoableContent: false, errorInfo: ""))")
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("carrier-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! harness.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-o", exe, file.path])
check("the shipped block compiles on its own", cc == 0, ccOut)
let out = Set(run(exe, []).1.split(separator: "\n").map(String.init))
check("a reply with content is stored", out.contains("content=true") && out.contains("contentAndError=true"))
check("the error carrier (no content, an error) is stored", out.contains("carrier=true"))
check("an aborted stream's empty row (no content, no error) is still dropped", out.contains("emptyNoError=false"))
check("an empty error string does not make a row worth storing", out.contains("emptyBlankError=false"))

print("[2] source guards")
let filter = between(store, "func appendMessages(_ messages: [RawMessage]) {", "guard !messages.isEmpty else {\n            logger.info(\"[Store] appendMessages: all messages dropped") ?? ""
check("appendMessages' filter asks StoredAssistantRow with the row's error",
      filter.contains("return StoredAssistantRow.isKept(hasEchoableContent: msg.parts.contains { part in")
      && filter.contains("}, errorInfo: msg.errorInfo)"))
check("the INSERT stores error_info from the row", store.contains("bindOptionalText(stmt, index: 11, value: message.errorInfo)"))
check("persistAgentMessage puts errorInfo on the row before it is appended",
      persistence.contains("pastedParts: [String: [ContentPart]] = [:], errorInfo: String? = nil) async -> String? {")
      && (between(persistence, "guard var raw = await buildRawMessage(", "await ChatStore.shared.appendMessage(raw)") ?? "")
        .contains("if let errorInfo { raw.errorInfo = errorInfo }"))
check("the carrier is inserted with its error", persistence.contains("let carrier = AgentMessage(role: .assistant, parts: [])")
      && persistence.contains("guard let newId = await persistAgentMessage(carrier, errorInfo: error) else {"))
// The 400 guard moved, it did not go away: requests still skip it.
let openai = source("Providers/OpenAI/OpenAIAgentProvider.swift")
let anthropic = source("Providers/Anthropic/AnthropicAgentProvider.swift")
let gemini = source("Providers/Gemini/GeminiAgentProvider.swift")
check("OpenAI-compatible requests skip an assistant turn with nothing to echo",
      openai.contains("if !hasEcho { continue }"))
check("Anthropic requests drop messages without parts", anthropic.contains("return result.filter { !$0.parts.isEmpty }"))
check("Gemini requests handle a turn without parts", gemini.contains("if parts.isEmpty {"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
