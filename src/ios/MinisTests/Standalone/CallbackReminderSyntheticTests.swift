#!/usr/bin/env swift
// [FIX-261030-16 3c] The request reminder about queued sub agent results was
// dropped (logged "SKIPPED") when the request's last message could not carry
// it. Now a synthetic user message carries it, in the request copy only.
//
// Compiles the shipping historyAppendingRequestReminder against minimal
// stand-ins for AgentMessage / AgentContentPart and runs every tail shape.
//
// Run: swift CallbackReminderSyntheticTests.swift   (needs swiftc)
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
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let pp = source("Agent/Chat/AIChatViewModel+ProgrammaticPrompt.swift")
guard let r0 = pp.range(of: "    static func historyAppendingRequestReminder("),
      let r1 = pp.range(of: "\n    }\n", range: r0.upperBound..<pp.endIndex) else {
    print("❌ historyAppendingRequestReminder not found"); exit(1)
}
let helper = String(pp[r0.lowerBound..<r1.upperBound])

let harness = """
import Foundation
struct ReasoningEcho {}
enum AgentContentPart {
    case text(String)
    case toolUse(id: String, name: String, input: [String: Any], isOffloadedArgument: Bool = false)
    case toolResult(id: String, name: String, content: String, isError: Bool, imageData: Data? = nil, imageMimeType: String? = nil,
                    pageURL: String? = nil, imageLinuxPath: String? = nil, isOffloadReadback: Bool = false)
    case imageData(data: Data, mimeType: String, linuxPath: String? = nil)
}
struct AgentMessage {
    enum Role: String { case user, assistant }
    let role: Role
    var parts: [AgentContentPart]
    var isInterrupted: Bool = false
    var reasoningContent: String?
    var reasoningEcho: ReasoningEcho?
    var dbMessageId: String? = nil
}
enum H {
\(helper)
}
func describe(_ h: [AgentMessage]) -> String {
    h.map { m in
        m.role.rawValue + "[" + m.parts.map { p -> String in
            switch p {
            case .text(let t): return "text:" + t.replacingOccurrences(of: "\\n", with: "/")
            case .toolUse: return "toolUse"
            case .toolResult(_, _, let c, _, _, _, _, _, _): return "result:" + c.replacingOccurrences(of: "\\n", with: "/")
            case .imageData: return "image"
            }
        }.joined(separator: ",") + "]"
    }.joined(separator: " ")
}
let R = "REM"
let u = AgentMessage(role: .user, parts: [.text("hi")])
let a = AgentMessage(role: .assistant, parts: [.text("working"), .toolUse(id: "1", name: "x", input: [:])])
let tr = AgentMessage(role: .user, parts: [.toolResult(id: "1", name: "x", content: "out", isError: false)])
let img = AgentMessage(role: .user, parts: [.imageData(data: Data(), mimeType: "image/png")])
print("toolResultTail=" + describe(H.historyAppendingRequestReminder(R, to: [u, a, tr])))
print("userTextTail=" + describe(H.historyAppendingRequestReminder(R, to: [u])))
print("assistantTail=" + describe(H.historyAppendingRequestReminder(R, to: [u, a])))
print("imageOnlyTail=" + describe(H.historyAppendingRequestReminder(R, to: [img])))
print("empty=" + describe(H.historyAppendingRequestReminder(R, to: [])))
let original = [u, a]
_ = H.historyAppendingRequestReminder(R, to: original)
print("inputUntouched=" + describe(original))
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cbsynth-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! harness.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-o", exe, file.path])
check("the shipping helper compiles against the stand-ins", cc == 0, ccOut)
if cc != 0 { exit(1) }
var o: [String: String] = [:]
for line in run(exe, []).1.split(separator: "\n") {
    let p = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    if p.count == 2 { o[p[0]] = p[1] }
}
func r(_ k: String) -> String { o[k] ?? "<missing>" }
check("tool-result tail: appended inside the result, no new message (unchanged)",
      r("toolResultTail") == "user[text:hi] assistant[text:working,toolUse] user[result:out//REM]", r("toolResultTail"))
check("user text tail: appended to the text (unchanged)", r("userTextTail") == "user[text:hi//REM]", r("userTextTail"))
check("assistant tail: a synthetic user message carries it (was: dropped)",
      r("assistantTail") == "user[text:hi] assistant[text:working,toolUse] user[text:REM]", r("assistantTail"))
check("user tail with only an image: a synthetic user message carries it (was: dropped)",
      r("imageOnlyTail") == "user[image] user[text:REM]", r("imageOnlyTail"))
check("empty history: a synthetic user message", r("empty") == "user[text:REM]", r("empty"))
check("the input history is not modified (value copy)", r("inputUntouched") == "user[text:hi] assistant[text:working,toolUse]", r("inputUntouched"))
check("the helper never touches agentHistory / messages", !helper.contains("agentHistory") && !helper.contains("messages"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
