#!/usr/bin/env swift
// [B02-wire-tool-id] A session that ran on an OpenAI Responses model and then
// switched to an Anthropic-protocol model failed with a 502; its tool ids
// looked like `call_xxx|fc_yyy`. iOS Chat Completions cut those ids to 40
// chars by prefix, which keeps the `|` (call_ + 24 chars = 29, so char 30 is
// the pipe), and the native Anthropic path replaced `|` with `-` but never
// capped the ~80-char result. A relay that forwards either body to a strict
// upstream gets a 400 and answers 502.
//
// wireToolId(raw) is the one rule both platforms apply when a request is
// encoded (stored history keeps the raw id, so switching back to Responses
// can still split call_id / fc_id):
//   1. keep the part before the first `|`
//   2. every code point outside [A-Za-z0-9_-] becomes `-`
//   3. empty or longer than 40 -> "call_" + first 35 hex of SHA-256(raw)
//
//   [1] the shipping WireToolId block (BEGIN/END in Providers/AgentProvider.swift),
//       compiled standalone and run against the cross-platform vectors in
//       src/shared/tool-id/wire_tool_id_vectors.json
//   [2] WireToolIds: two raw ids that share a call_id get DIFFERENT wire ids
//   [3] source guards: every Anthropic / Chat Completions tool id goes through it,
//       the Responses path keeps capResponsesId, renamedId still caps its suffix
//
// Run: swift WireToolIdTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let vectorsURL = iosRoot.deletingLastPathComponent()
    .appendingPathComponent("shared/tool-id/wire_tool_id_vectors.json")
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

let agentProvider = source("Providers/AgentProvider.swift")
let anthropic = source("Providers/Anthropic/AnthropicAgentProvider.swift")
let openai = source("Providers/OpenAI/OpenAIAgentProvider.swift")

// MARK: - [1] + [2] behaviour of the shipping block

print("[1] wireToolId against the shared vectors")
if let block = between(agentProvider, "// BEGIN WireToolId", "// END WireToolId") {
    // The harness prints one `V <index> <output>` line per vector and one
    // `C <a> <b>` line per collision pair, so the parent compares exact strings.
    let harness = #"""
    import CryptoKit
    import Foundation
    \#(block)

    struct Vector: Decodable { let name: String; let input: String; let expected: String }
    struct File: Decodable { let cap: Int; let vectors: [Vector]; let collision_pairs: [[String]] }
    let file = try! JSONDecoder().decode(File.self, from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1])))
    print("CAP \(wireToolIdMaxLength) \(file.cap)")
    for (i, v) in file.vectors.enumerated() {
        let a = wireToolId(v.input), b = wireToolId(v.input)
        print("V \(i) \(a == b ? "same" : "DIFF") \(a)")
    }
    for pair in file.collision_pairs {
        let ids = WireToolIds(rawIds: pair + pair)
        print("C \(ids.wire(pair[0])) \(ids.wire(pair[1])) \(ids.rewritten.count)")
    }
    """#
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wiretoolid-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let src = dir.appendingPathComponent("main.swift"), exe = dir.appendingPathComponent("h")
    try! harness.write(to: src, atomically: true, encoding: .utf8)
    let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-O", src.path, "-o", exe.path])
    check("block compiles standalone", cs == 0)
    if cs != 0 { print(cout) }
    let (rs, out) = cs == 0 ? run(exe.path, [vectorsURL.path]) : (-1, "")
    check("harness ran", rs == 0)
    let lines = out.split(separator: "\n").map(String.init)

    struct Vector: Decodable { let name: String; let input: String; let expected: String }
    struct File: Decodable { let cap: Int; let vectors: [Vector]; let collision_pairs: [[String]] }
    let file = try! JSONDecoder().decode(File.self, from: Data(contentsOf: vectorsURL))
    check("cap in source equals the shared cap (40)", lines.contains("CAP 40 \(file.cap)") && file.cap == 40)
    let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
    for (i, v) in file.vectors.enumerated() {
        let got = lines.first { $0.hasPrefix("V \(i) ") }.map { String($0.dropFirst("V \(i) ".count)) }
        let parts = got?.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let det = parts?.first == "same"
        let wire = parts.flatMap { $0.count > 1 ? $0[1] : "" } ?? "<missing>"
        check("\(v.name): \(wire == v.expected ? "matches" : "got \(wire)")", wire == v.expected)
        check("  deterministic, legal charset, 1...40 chars",
              det && !wire.isEmpty && wire.count <= 40 && wire.allSatisfy { allowed.contains($0) })
    }

    print("[2] WireToolIds keeps a shared call_id apart")
    for pair in file.collision_pairs {
        let c = lines.first { $0.hasPrefix("C ") }?.split(separator: " ").map(String.init) ?? []
        check("\(pair[0]) / \(pair[1]) get different wire ids", c.count == 4 && c[1] != c[2])
        check("  the first keeps the plain call_id", c.count == 4 && c[1] == "call_dup")
        check("  the second is the 40-char hash form", c.count == 4 && c[2].hasPrefix("call_") && c[2].count == 40)
        check("  repeated raw ids reuse their wire id (2 distinct rewrites)", c.count == 4 && c[3] == "2")
    }
} else {
    check("// BEGIN WireToolId block present in Providers/AgentProvider.swift", false)
}

// MARK: - [3] source guards

print("[3] every outbound tool id goes through wireToolId")
check("Anthropic tool_use uses the request's wire id map",
      anthropic.contains("return .toolUse(wireIds.wire(id), name, convertToInput(input))"))
check("Anthropic tool_result uses the request's wire id map (image keyed by it too)",
      anthropic.contains("let safeId = wireIds.wire(id)"))
check("Anthropic builds the map from the healed history",
      anthropic.contains("let wireIds = WireToolIds(messages: cleaned)"))
check("Anthropic no longer calls sanitizeToolId", !anthropic.contains("sanitizeToolId("))

// Every `"tool_call_id":` / `"id":` value in the Chat Completions encoders.
let chatFuncs = ["private func convertMessagesChatCompletions(", "func flattenChatCompletionsMessages(",
                 "private func convertSingleMessageChatCompletions("]
var chatBodies: [String] = []
for f in chatFuncs {
    if let r = openai.range(of: f) {
        let rest = openai[r.lowerBound...]
        let end = rest.range(of: "\n    }\n")?.upperBound ?? rest.endIndex
        chatBodies.append(String(rest[..<end]))
    } else { check("found \(f)", false) }
}
let idLines = chatBodies.joined().split(separator: "\n").filter {
    $0.contains("\"tool_call_id\":") || $0.contains("\"id\":")
}
check("found the Chat Completions id sites (4)", idLines.count == 4)
for l in idLines {
    check("  wire id: \(l.trimmingCharacters(in: .whitespaces))", l.contains("wireIds.wire(") || l.contains("wireToolId("))
}
check("capChatId is gone", !openai.contains("capChatId"))
check("Responses path still uses capResponsesId (64)",
      openai.contains("Self.capResponsesId(callId)") && openai.contains("maxResponsesAPIIdLength"))
check("renamedId still leaves room for its -N suffix within the cap",
      openai.contains("func renamedId(rawId: String, n: Int) -> String")
      && openai.contains("let baseRoom = max(0, cap - suffix.count)"))
check("Chat Completions wire map is built from the whole request",
      openai.contains("let wireIds = WireToolIds(messages: messages)"))
check("[ToolId] diagnostic logs lengths, never the id itself",
      anthropic.contains("[ToolId] protocol=anthropic") && openai.contains("[ToolId] protocol=chat")
      && !anthropic.contains("rawId)\"") && !openai.contains("[ToolId] protocol=chat raw="))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
