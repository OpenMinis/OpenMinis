#!/usr/bin/env swift
// [FIX-261030-18] The four user_ask regressions asked for after 72b82c205
// (FIX-261029-03, GH #493): over OpenAI Responses a strict-normalized schema
// makes every optional field required, so each confirm arrived with two filler
// options, default "0" and multi_select false; the old runtime rejected it, no
// card appeared and the model kept rephrasing the payload.
//
//   [1] a confirm, bare or strict-normalized, parses and gets the Cancel /
//       Allow card (UserAskNotificationPlan); only Allow approves
//   [2] an options question keeps and shows its options
//   [3] the shipped schema (AIChatViewModel+UserAsk.swift, rendered by the real
//       AgentSchemaNode.jsonSchema) requires only type and question; options
//       keeps 2..4 without being required; no provider sends "strict"
//   [4] ToolLoopDetector: the same validation error 3 times in a row from one
//       tool appends a stop warning (repeated_validation_error)
//
// Each part compiles the REAL source blocks with swiftc and runs them.
// Run: swift UserAskRegressionTests.swift   (needs swiftc)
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
/// `start` through the first top-level closing brace after it.
func declaration(_ s: String, _ start: String) -> String? {
    guard let r0 = s.range(of: start), let r1 = s.range(of: "\n}\n", range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.lowerBound..<r1.upperBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("userask-regression-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
/// Compile `code` and run it; its own CHECK lines are printed, "FAIL " marks a failure.
func compileAndRun(_ name: String, _ code: String) {
    let src = tmp.appendingPathComponent("\(name).swift"), bin = tmp.appendingPathComponent(name).path
    try? code.write(to: src, atomically: true, encoding: .utf8)
    let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-O", "-o", bin, src.path])
    check("\(name): the shipped sources compile", cc == 0)
    if cc != 0 { print(ccOut.split(separator: "\n").prefix(20).joined(separator: "\n")); return }
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("\(name): every check passes", status == 0 && !out.contains("FAIL "))
}
let harnessPrelude = """
var fails = 0
func CHECK(_ label: String, _ cond: Bool) {
    if cond { print("  ✅ \\(label)") } else { print("  FAIL \\(label)"); fails += 1 }
}

"""

// MARK: - [1] [2] card

print("[1][2] the card a parsed ask shows")
let core = source("Agent/Chat/UserAskCore.swift")
if let coreBlock = between(core, "// BEGIN UserAskCore", "// END UserAskCore") {
    compileAndRun("card", "import Foundation\n" + coreBlock + harnessPrelude + #"""
let now = Date(timeIntervalSince1970: 1_000_000)
func parse(_ q: [String: Any]) -> Result<UserAskRequest, UserAskParseError> { UserAskParser.parse(["questions": [q]]) }
func ask(_ q: [String: Any]) -> PendingAsk? {
    guard case .success(let r) = parse(q) else { return nil }
    return PendingAsk(requestId: "req", sessionId: "sess", toolCallId: "call", questions: r.questions, createdAt: now, timeoutMinutes: 0)
}
func errorText(_ q: [String: Any]) -> String {
    if case .failure(let e) = parse(q) { return e.message }
    return "OK"
}
func resultAfter(_ a: PendingAsk, _ answer: UserAskAnswer) -> String {
    var a = a
    a.setAnswer(answer, at: 0)
    _ = a.submit(0, now: now)
    _ = a.resolveAnswered(source: .app)
    return a.resultJSON ?? ""
}
let statics = UserAskNotificationPlan.staticCategories(titles: (cancel: "Cancel", allow: "Allow", open: "Open"))

// [1] bare and strict-normalized confirm
let bare: [String: Any] = ["type": "confirm", "question": "rm -rf build/", "impact": "Deletes build output; it can be rebuilt."]
var strictNormalized = bare
strictNormalized["header"] = "Delete"
strictNormalized["risk"] = "medium"
strictNormalized["options"] = [["label": "Allow", "description": "Confirm"], ["label": "Cancel", "description": "Cancel"]]
strictNormalized["default"] = "0"
strictNormalized["multi_select"] = false
for (label, raw) in [("bare confirm", bare), ("strict-normalized confirm", strictNormalized)] {
    guard let a = ask(raw) else { CHECK("1 \(label) parses (got: \(errorText(raw)))", false); continue }
    CHECK("1 \(label) parses", true)
    let q = a.questions[0]
    CHECK("1 \(label): type confirm, no options, no multi-select", q.type == .confirm && q.options == nil && !q.multiSelect)
    let cat = UserAskNotificationPlan.categoryId(for: a)
    let actions = statics.first { $0.id == cat }?.actions.map(\.title) ?? []
    CHECK("1 \(label): card is Cancel / Allow (\(cat): \(actions))", cat == UserAskNotificationPlan.confirmCategory && actions == ["Cancel", "Allow"])
    CHECK("1 \(label): no option buttons", UserAskNotificationPlan.dynamicCategories(for: a, otherTitle: "Other").isEmpty)
    CHECK("1 \(label): Allow -> approved", resultAfter(a, UserAskAnswer(confirmChoice: .approve)).contains("\"approved\""))
    CHECK("1 \(label): Cancel -> denied", resultAfter(a, UserAskAnswer(confirmChoice: .deny)).contains("\"denied\""))
}

// [2] options questions keep their options
if let a = ask(["type": "options", "question": "Which database?", "options": [["label": "Postgres"], ["label": "SQLite"]]]) {
    let q = a.questions[0]
    CHECK("2 options question keeps its options", q.type == .options && q.options?.map(\.label) == ["Postgres", "SQLite"])
    let cats = UserAskNotificationPlan.dynamicCategories(for: a, otherTitle: "Other")
    CHECK("2 card shows one button per option plus Other: \(cats.first?.actions.map(\.title) ?? [])",
          cats.count == 1 && cats[0].actions.map(\.title) == ["Postgres", "SQLite", "Other"])
    CHECK("2 not the confirm card", UserAskNotificationPlan.categoryId(for: a) != UserAskNotificationPlan.confirmCategory)
    CHECK("2 picking an option answers it", resultAfter(a, UserAskAnswer(selected: [1])).contains("\"answered\""))
} else { CHECK("2 options question parses", false) }
let lookalike: [String: Any] = ["type": "options", "question": "Proceed how?", "header": "Next",
    "options": [["label": "Allow"], ["label": "Cancel"]], "default": "0", "multi_select": false]
CHECK("2 Allow/Cancel-looking labels plus filler fields stay an options question",
      ask(lookalike).map { $0.questions[0].type == .options && $0.questions[0].options?.count == 2 } ?? false)
CHECK("2 a missing type with options infers options",
      ask(["question": "x", "options": [["label": "A"], ["label": "B"]]])?.questions[0].type == .options)
CHECK("2 one option is still an error", errorText(["type": "options", "question": "x", "options": [["label": "A"]]]).contains("at least 2"))
CHECK("2 five options is still an error",
      errorText(["type": "options", "question": "x", "options": (0..<5).map { ["label": "L\($0)"] }]).contains("at most 4"))
exit(fails == 0 ? 0 : 1)
"""#)
} else { check("UserAskCore block found", false) }

// MARK: - [3] schema

print("[3] the shipped user_ask schema")
let agentProvider = source("Providers/AgentProvider.swift")
let userAskVM = source("Agent/Chat/AIChatViewModel+UserAsk.swift")
let openAI = source("Providers/OpenAI/OpenAIAgentProvider.swift")
if let node = declaration(agentProvider, "indirect enum AgentSchemaNode {"),
   let def = between(userAskVM, "static var userAskToolDefinition: AgentToolDefinition {", "        return AgentToolDefinition(") {
    compileAndRun("schema", "import Foundation\n" + node + harnessPrelude + "func shipped() -> AgentSchemaNode {\n" + def + "\n    return question\n}\n" + #"""
let forbidden = ["options", "default", "multi_select", "impact", "risk", "header"]
for (dialect, s) in [("standard", shipped().jsonSchema()), ("gemini", shipped().jsonSchema(uppercaseTypes: true, bounds: false))] {
    let required = s["required"] as? [String] ?? []
    CHECK("3 \(dialect): question.required == [type, question] (got \(required))", required == ["type", "question"])
    for f in forbidden { CHECK("3 \(dialect): `\(f)` is not required", !required.contains(f)) }
    let props = s["properties"] as? [String: Any] ?? [:]
    CHECK("3 \(dialect): every field is declared", (["type", "question"] + forbidden).allSatisfy { props[$0] != nil })
    let options = props["options"] as? [String: Any] ?? [:]
    if dialect == "standard" {
        CHECK("3 options keeps minItems 2 / maxItems 4", options["minItems"] as? Int == 2 && options["maxItems"] as? Int == 4)
    } else {
        CHECK("3 gemini: no bounds", options["minItems"] == nil && options["maxItems"] == nil)
    }
    CHECK("3 \(dialect): option.required == [label]",
          ((options["items"] as? [String: Any])?["required"] as? [String]) == ["label"])
}
exit(fails == 0 ? 0 : 1)
"""#)
} else { check("AgentSchemaNode / userAskToolDefinition found", false) }
check("3 the tool requires only `questions`, bounded 1..4",
      userAskVM.contains("schema: .array(description: nil, items: question, minItems: 1, maxItems: 4)),")
      && userAskVM.contains("            required: [\"questions\"]\n        )"))
let chat = between(openAI, "private func convertToolsChatCompletions(", "private func convertToolsResponsesAPI(") ?? ""
let responses = between(openAI, "private func convertToolsResponsesAPI(", "\n    }\n") ?? ""
check("3 OpenAI Chat Completions and Responses send no \"strict\" (strict makes every field required)",
      !chat.isEmpty && !responses.isEmpty && !chat.contains("strict") && !responses.contains("strict"))

// MARK: - [4] loop detector

print("[4] ToolLoopDetector: repeated validation error")
let detector = source("Agent/ToolLoopDetector.swift")
let tools = source("Agent/Chat/AIChatViewModel+ConcurrentTools.swift")
if let s = tools.range(of: "enum ToolTitleReminder {"),
   let e = tools.range(of: "// END ToolTitleReminder", range: s.upperBound..<tools.endIndex) {
    compileAndRun("loop", """
import Foundation
import CryptoKit
struct AppLogger {
    init(category: String) {}
    func info(_ s: String) {}; func warning(_ s: String) {}; func error(_ s: String) {}; func debug(_ s: String) {}
}

""" + String(tools[s.lowerBound..<e.lowerBound]) + "\n"
        + detector.replacingOccurrences(of: "import Foundation\n", with: "").replacingOccurrences(of: "import CryptoKit\n", with: "")
        + harnessPrelude + #"""
let confirmTakesNoOptions = "Error: questions[0] is a confirm: it takes no `options` (the card shows Cancel / Allow). Put the exact action in `question` and the consequence in `impact`."
func confirmArgs(_ i: Int) -> [String: Any] {
    ["questions": [["type": "confirm", "question": "Delete build output (attempt \(i))?", "options": [["label": "Allow"], ["label": "Cancel"]]]]]
}

let d1 = ToolLoopDetector()
let levels = (1...3).map { i -> LoopCheckResult in
    _ = d1.check(toolName: "user_ask", params: confirmArgs(i))
    return d1.record(toolName: "user_ask", params: confirmArgs(i), result: nil, errorMessage: confirmTakesNoOptions)
}
CHECK("4 1st and 2nd rejection: no warning", levels[0].level == .none && levels[1].level == .none)
CHECK("4 3rd rejection of the same field: warning", levels[2].level == .warning)
CHECK("4 the stop text (got: \(levels[2].message ?? "nil"))",
      levels[2].message == "[LOOP WARNING] user_ask rejected the same field 3 times in a row; stop rephrasing the payload and report the problem instead.")

let d2 = ToolLoopDetector()
let warnedAt = (1...7).filter { i in
    let err = confirmTakesNoOptions.replacingOccurrences(of: "questions[0]", with: "questions[\(i % 2)]")
    return d2.record(toolName: "user_ask", params: confirmArgs(i), result: nil, errorMessage: err).level == .warning
}
CHECK("4 again every third, across question indices (got \(warnedAt))", warnedAt == [3, 6])

let other = "Error: questions[0].options needs at least 2 genuinely different choices."
let d3 = ToolLoopDetector()
let alt = (1...6).map { i in
    d3.record(toolName: "user_ask", params: confirmArgs(i), result: nil, errorMessage: i % 2 == 0 ? other : confirmTakesNoOptions).level
}
CHECK("4 alternating different errors never warn", alt.allSatisfy { $0 == .none })

let d4 = ToolLoopDetector()
_ = d4.record(toolName: "user_ask", params: confirmArgs(1), result: nil, errorMessage: confirmTakesNoOptions)
_ = d4.record(toolName: "user_ask", params: confirmArgs(2), result: nil, errorMessage: confirmTakesNoOptions)
_ = d4.record(toolName: "user_ask", params: confirmArgs(3), result: "[{\"status\":\"approved\"}]", errorMessage: nil)
CHECK("4 a success resets the streak",
      d4.record(toolName: "user_ask", params: confirmArgs(4), result: nil, errorMessage: confirmTakesNoOptions).level == .none)

let d5 = ToolLoopDetector()
_ = d5.record(toolName: "user_ask", params: confirmArgs(1), result: nil, errorMessage: confirmTakesNoOptions)
_ = d5.record(toolName: "file_read", params: ["path": "/a"], result: "ok")
_ = d5.record(toolName: "user_ask", params: confirmArgs(2), result: nil, errorMessage: confirmTakesNoOptions)
CHECK("4 another tool's call in between neither counts nor resets",
      d5.record(toolName: "user_ask", params: confirmArgs(3), result: nil, errorMessage: confirmTakesNoOptions).level == .warning)

let d6 = ToolLoopDetector()
let inv = (1...3).map { i in
    d6.record(toolName: "shell_execute", params: ["command": "apple-healthkit log --metadata x\(i)"],
              result: "{\"action\":\"log\",\"error\":{\"code\":\"invalid_args\",\"message\":\"unknown option: --metadata. log accepts --type, --value\"},\"ok\":false} (try \(i))").level
}
CHECK("4 an offload invalid_args envelope 3 times in a row warns", inv == [.none, .none, .warning])
let d7 = ToolLoopDetector()
let fails5 = (1...5).map { i in
    d7.record(toolName: "shell_execute", params: ["command": "grep -q needle\(i) file"], result: nil,
              errorMessage: "Error: command exited with status 1").level
}
CHECK("4 ordinary failures are not this warning", fails5.allSatisfy { $0 == .none })

let c = ToolLoopConfig()
CHECK("4 existing thresholds unchanged (10/10/20/30/30)",
      [c.warningThreshold, c.unknownToolThreshold, c.criticalThreshold, c.globalCircuitBreakerThreshold, c.historySize] == [10, 10, 20, 30, 30])
exit(fails == 0 ? 0 : 1)
"""#)
} else { check("ToolTitleReminder found", false) }

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
