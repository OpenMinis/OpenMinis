// [FIX-261029-20] On the Anthropic protocol, picking "Extra high" for a Claude
// model sent output_config.effort = "max": thinkingEffort(for:) folded xhigh,
// max and ultra onto "max", written before Anthropic added the xhigh tier.
// Now Extra high is "xhigh" on Claude 4.7+, and on Claude 4.6 (no xhigh tier)
// falls back to "max"; Max and Ultra stay "max". Same rule as Windows
// (6984c39b1).
//
// parseClaudeVersion, supportsXhighEffort and thinkingEffort are cut out of
// the shipping files and compiled here. If the cut-out thinkingEffort has the
// old signature (no model id), the harness calls it the old way, so run on the
// code before the fix this test FAILS on the assertions, not on compilation.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift AnthropicXhighEffortTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

/// The text of the declaration starting at `signature`, through its matching brace.
func cut(_ s: String, _ signature: String) -> String? {
    guard let start = s.range(of: signature) else { return nil }
    var depth = 0, seen = false
    var i = start.lowerBound
    while i < s.endIndex {
        let c = s[i]
        if c == "{" { depth += 1; seen = true }
        if c == "}" { depth -= 1; if seen && depth == 0 { return String(s[start.lowerBound...i]) } }
        i = s.index(after: i)
    }
    return nil
}

let provider = source("Providers/Anthropic/AnthropicProvider.swift")
let agent = source("Providers/Anthropic/AnthropicAgentProvider.swift")
let resolver = source("Providers/Thinking/ThinkingRuleResolver.swift")
guard let parse = cut(provider, "static func parseClaudeVersion("),
      let effort = cut(agent, "static func thinkingEffort(for level: ThinkingLevel") else {
    print("❌ parseClaudeVersion / thinkingEffort not found"); exit(1)
}
let supports = cut(provider, "static func supportsXhighEffort(")
let newSignature = effort.contains("modelId: String")
let call = newSignature
    ? "AnthropicAgentProvider.thinkingEffort(for: l, modelId: m)"
    : "AnthropicAgentProvider.thinkingEffort(for: l)"
let supportsCall = supports != nil ? "AnthropicProvider.supportsXhighEffort(m)" : "false"

let harness = """
import Foundation
enum ThinkingLevel: String { case off, low, medium, high, xhigh, max, ultra }
enum AnthropicProvider {
\(parse)
\(supports ?? "")
}
enum AnthropicAgentProvider {
\(effort)
}
func effort(_ m: String, _ l: ThinkingLevel) -> String { \(call) }
func supportsXhigh(_ m: String) -> Bool { \(supportsCall) }
let levels: [ThinkingLevel] = [.low, .medium, .high, .xhigh, .max, .ultra]
for m in CommandLine.arguments.dropFirst() {
    print("R \\(m)=" + levels.map { effort(m, $0) }.joined(separator: ",") + "|" + String(supportsXhigh(m)))
}
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("xhigh_\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let mainFile = tmp.appendingPathComponent("main.swift")
try? harness.write(to: mainFile, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}
let models47 = ["claude-opus-4-7", "claude-opus-4-8", "claude-opus-4.8", "anthropic/claude-opus-4.7",
                "claude-opus-4-8-20260115", "claude-opus-5", "claude-opus-5-5", "claude-sonnet-5-5", "claude-fable-5-1"]
let models46 = ["claude-opus-4-6", "claude-sonnet-4-6", "anthropic/claude-opus-4.6", "claude-sonnet-4-6-thinking"]
let others = ["claude-sonnet-4-5", "claude-sonnet-4-20250514", "relay-deepseek-x", "v2-gateway/claude-opus-4-6"]
let bin = tmp.appendingPathComponent("h").path
let (cs, co) = run("/usr/bin/env", ["swiftc", "-o", bin, mainFile.path])
guard cs == 0 else { print("❌ the cut-out code did not compile\n\(co)"); exit(1) }
let (status, output) = run(bin, models47 + models46 + others)
guard status == 0 else { print("❌ harness failed\n\(output)"); exit(1) }
var r: [String: (efforts: String, xhigh: Bool)] = [:]
for line in output.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    let parts = kv[1].split(separator: "|")
    r[String(kv[0])] = (String(parts[0]), parts[1] == "true")
}
print("code under test: thinkingEffort \(newSignature ? "(for:modelId:)" : "(for:) - the code before FIX-261029-20")")

print("\n▶️  Claude 4.7 and later: Extra high is its own tier")
for m in models47 {
    check("\(m): low,medium,high,xhigh,max,max", r[m]?.efforts == "low,medium,high,xhigh,max,max")
}
print("\n▶️  Claude 4.6 (no xhigh tier): Extra high falls back to max, no 400")
for m in models46 {
    check("\(m): low,medium,high,max,max,max", r[m]?.efforts == "low,medium,high,max,max,max")
}
print("\n▶️  supportsXhighEffort")
check("4.7+ ids → true", models47.allSatisfy { r[$0]?.xhigh == true })
check("4.6 ids, 4.5, Sonnet 4.0 snapshot, non-Claude, digits before 'claude' → false",
      (models46 + others).allSatisfy { r[$0]?.xhigh == false })

print("\n▶️  wiring")
check("the resolver passes the model id to thinkingEffort",
      resolver.contains("AnthropicAgentProvider.thinkingEffort(for: level, modelId: modelId)"))
check("supportsXhighEffort uses parseClaudeVersion with a 4.7 floor",
      (supports ?? "").contains("parseClaudeVersion(modelId)") && (supports ?? "").contains("v.minor >= 7"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
