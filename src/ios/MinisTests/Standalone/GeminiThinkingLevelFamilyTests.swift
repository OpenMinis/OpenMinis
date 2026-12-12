// [OpenMinis#470] gemini-4-argon answered every message with 400: the Gemini
// thinking rules keyed on `contains("gemini-3")`, so a Gemini 4 id fell into the
// unknown-model branch and sent `thinkingBudget`, which Gemini 4 rejects (0
// included). The rules now key on the major version, and a 400 that names the
// thinking parameter is retried once in the other format.
//
//   [1] the shipping GeminiThinkingFamily block (ThinkingRuleResolver.swift),
//       compiled as-is: the version parse, and every id x every level against a
//       table (Gemini 4 / 5 / prefixed / dashed 3.8 / 3.6 / 3-pro-preview /
//       3.1-pro-preview, plus 2.5 and unversioned ids unchanged)
//   [2] retryFormat: each thinking error text picks the right format; other
//       400s and non-400s do not retry; level recovery from a sent config
//   [3] the retry loop (a port of GeminiProvider.fetchData / openStream over a
//       fake server): one retry at most, the right format, the cache makes the
//       next request go out right first time
//   [4] source guards: every former `contains("gemini-3")` site uses the
//       family, GeminiProvider retries once and logs [GeminiThinkingRetry]
//
// Run: swift GeminiThinkingLevelFamilyTests.swift   (needs swiftc)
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

let resolver = source("Providers/Thinking/ThinkingRuleResolver.swift")
guard let block = between(resolver, "// BEGIN GeminiThinkingFamily", "// END GeminiThinkingFamily") else {
    print("❌ GeminiThinkingFamily block not found"); exit(1)
}

let harness = #"""
import Foundation
enum ThinkingLevel: String, CaseIterable { case off, low, medium, high, xhigh, max, ultra; var isEnabled: Bool { self != .off } }
"""# + block + #"""

var fails = 0
func CHECK(_ label: String, _ ok: Bool) { print("  \(ok ? "PASS" : "FAIL") \(label)"); if !ok { fails += 1 } }
func j(_ o: [String: Any]) -> String {
    String(data: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), encoding: .utf8)!
}

print("[1] version parse")
func V(_ id: String) -> String { GeminiThinkingFamily.version(of: id).map { "\($0.major).\($0.minor.map(String.init) ?? "-")" } ?? "nil" }
CHECK("gemini-4-argon -> 4.-", V("gemini-4-argon") == "4.-")
CHECK("google/gemini-4-argon -> 4.-", V("google/gemini-4-argon") == "4.-")
CHECK("models/Gemini-4-Flash (case) -> 4.-", V("models/Gemini-4-Flash") == "4.-")
CHECK("gemini-3-8-flash -> 3.8", V("gemini-3-8-flash") == "3.8")
CHECK("gemini-3.8-flash -> 3.8", V("gemini-3.8-flash") == "3.8")
CHECK("gemini-3-pro-preview -> 3.-", V("gemini-3-pro-preview") == "3.-")
CHECK("gemini-2.5-flash-lite -> 2.5", V("gemini-2.5-flash-lite") == "2.5")
CHECK("gemini-flash-latest -> nil", V("gemini-flash-latest") == "nil")
CHECK("gemini-exp-1206 -> nil", V("gemini-exp-1206") == "nil")

print("[1] id x level table")
let lowFloor = #"{"thinkingLevel":"low"}"#
let minimal = #"{"thinkingLevel":"minimal"}"#
func lv(_ s: String) -> String { j(["includeThoughts": true, "thinkingLevel": s]) }
func bd(_ n: Int) -> String { j(["includeThoughts": true, "thinkingBudget": n]) }
let levelNoMinimal = [lowFloor, lv("low"), lv("medium"), lv("high"), lv("high"), lv("high"), lv("high")]
let table: [(String, [String])] = [
    ("gemini-4-argon", levelNoMinimal),
    ("gemini-4-argon-cyber-permissive", levelNoMinimal),
    ("gemini-4-flash", levelNoMinimal),
    ("gemini-5-pro", levelNoMinimal),
    ("google/gemini-4-argon", levelNoMinimal),
    ("gemini-3-8-flash", levelNoMinimal),
    ("gemini-3.8-flash", levelNoMinimal),
    ("gemini-3.6-flash", [minimal, lv("low"), lv("medium"), lv("high"), lv("high"), lv("high"), lv("high")]),
    ("gemini-3-pro-preview", [lowFloor, lv("low"), lv("high"), lv("high"), lv("high"), lv("high"), lv("high")]),
    ("gemini-3.1-pro-preview", levelNoMinimal),
    ("gemini-3-flash-preview", [minimal, lv("low"), lv("medium"), lv("high"), lv("high"), lv("high"), lv("high")]),
    // 2.5 / unversioned: unchanged (the golden snapshot's rows)
    ("gemini-2.5-pro", [#"{"thinkingBudget":128}"#, bd(2048), bd(8192), bd(16384), bd(32768), bd(32768), bd(32768)]),
    ("gemini-2.5-flash", [#"{"thinkingBudget":0}"#, bd(1024), bd(4096), bd(8192), bd(16384), bd(16384), bd(16384)]),
    ("gemini-2.5-flash-lite", ["{}", bd(1024), bd(4096), bd(8192), bd(16384), bd(16384), bd(16384)]),
    ("gemini-flash-latest", [#"{"thinkingBudget":0}"#, bd(1024), bd(4096), bd(8192), bd(16384), bd(16384), bd(16384)]),
    // OpenMinis#226: no thinking parameter at all, any version
    ("gemini-4-argon-tts", Array(repeating: "{}", count: 7)),
]
for (id, expected) in table {
    for (i, level) in ThinkingLevel.allCases.enumerated() {
        let got = j(GeminiThinkingFamily.config(modelId: id, level: level))
        CHECK("\(id) / \(level.rawValue) -> \(expected[i])\(got == expected[i] ? "" : " (got \(got))")", got == expected[i])
    }
}
for id in table.map(\.0) {
    for level in ThinkingLevel.allCases {
        let c = GeminiThinkingFamily.config(modelId: id, level: level)
        if c["thinkingLevel"] != nil && c["thinkingBudget"] != nil { CHECK("\(id)/\(level) never sends both", false) }
    }
}
CHECK("no Gemini 4 id ever sends minimal",
      ["gemini-4-argon", "gemini-4-flash", "gemini-4-flash-lite", "gemini-5-flash"].allSatisfy { id in
          ThinkingLevel.allCases.allSatisfy { (GeminiThinkingFamily.config(modelId: id, level: $0)["thinkingLevel"] as? String) != "minimal" } })

print("[2] retryFormat")
let budgetSent: [String: Any] = ["thinkingBudget": 4096, "includeThoughts": true]
let levelSent: [String: Any] = ["thinkingLevel": "medium", "includeThoughts": true]
let minimalSent: [String: Any] = ["thinkingLevel": "minimal"]
let R = GeminiThinkingFamily.retryFormat
CHECK("'Thinking budget is not supported ... use thinking level' -> level",
      R(400, "Thinking budget is not supported for this model. Use thinking level instead.", budgetSent) == .levelNoMinimal)
CHECK("'thinking_budget is deprecated' -> level", R(400, "thinking_budget is deprecated for Gemini 3 and later", budgetSent) == .levelNoMinimal)
CHECK("'Thinking level is not supported' -> budget", R(400, "Thinking level is not supported for this model.", levelSent) == .budget)
CHECK("'THINKING_LEVEL_MINIMAL' -> level without minimal", R(400, "Thinking level is unsupported: THINKING_LEVEL_MINIMAL", minimalSent) == .levelNoMinimal)
CHECK("'level MINIMAL is not supported' -> level without minimal", R(400, "Thinking level MINIMAL is not supported for this model.", minimalSent) == .levelNoMinimal)
CHECK("unrelated 400 -> no retry", R(400, "Invalid JSON payload received. Unknown name \"foo\"", budgetSent) == nil)
CHECK("thinking text on a 500 -> no retry", R(500, "Thinking budget is not supported", budgetSent) == nil)
CHECK("budget error but a level was sent -> no retry", R(400, "Thinking budget is not supported", levelSent) == nil)
CHECK("nothing sent -> no retry", R(400, "Thinking level is not supported", [:]) == nil)
let L = GeminiThinkingFamily.level(fromSent:)
CHECK("level recovery: budget 0 / no includeThoughts -> off", L(["thinkingBudget": 0]) == .off)
CHECK("level recovery: 1024 -> low, 4096 -> medium, 8192 -> high, 16384 -> xhigh",
      L(["thinkingBudget": 1024, "includeThoughts": true]) == .low && L(["thinkingBudget": 4096, "includeThoughts": true]) == .medium
      && L(["thinkingBudget": 8192, "includeThoughts": true]) == .high && L(["thinkingBudget": 16384, "includeThoughts": true]) == .xhigh)
CHECK("level recovery: thinkingLevel medium -> medium", L(levelSent) == .medium)

print("[3] retry loop over a fake server")
// Port of GeminiProvider.fetchData + thinkingRetryBody (minus networking).
struct HTTPFail: Error { let status: Int; let body: String }
func send(modelId: String, scope: String, level: ThinkingLevel,
          server: ([String: Any]) -> (Int, String)) -> (calls: [[String: Any]], ok: Bool) {
    var cfg = GeminiThinkingFamily.config(modelId: modelId, level: level,
                                          preferred: GeminiThinkingFormatCache.shared.format(scope: scope, modelId: modelId))
    var calls: [[String: Any]] = []
    var retried = false
    while true {
        calls.append(cfg)
        let (status, body) = server(cfg)
        if !retried, status == 400,
           let format = GeminiThinkingFamily.retryFormat(status: status, errorText: body, sentConfig: cfg) {
            cfg = GeminiThinkingFamily.config(modelId: modelId, level: GeminiThinkingFamily.level(fromSent: cfg), preferred: format)
            GeminiThinkingFormatCache.shared.remember(format, scope: scope, modelId: modelId)
            retried = true
            continue
        }
        return (calls, status == 200)
    }
}
// A Gemini-4-like server behind an unversioned alias: rejects any budget and minimal.
let gemini4Server: ([String: Any]) -> (Int, String) = { c in
    if c["thinkingBudget"] != nil { return (400, "Thinking budget is not supported for this model. Use thinking level instead.") }
    if (c["thinkingLevel"] as? String) == "minimal" { return (400, "Thinking level is unsupported: THINKING_LEVEL_MINIMAL") }
    return (200, "")
}
let a = send(modelId: "gemini-argon-latest", scope: "prov:A", level: .medium, server: gemini4Server)
CHECK("unversioned alias: 2 calls, budget then level", a.calls.count == 2 && a.calls[0]["thinkingBudget"] != nil && (a.calls[1]["thinkingLevel"] as? String) == "medium" && a.ok)
CHECK("retried config carries no budget", a.calls[1]["thinkingBudget"] == nil)
let b = send(modelId: "gemini-argon-latest", scope: "prov:A", level: .off, server: gemini4Server)
CHECK("cache: next request goes out as level first (1 call), off -> low", b.calls.count == 1 && j(b.calls[0]) == lowFloor && b.ok)
let c = send(modelId: "gemini-argon-latest", scope: "prov:B", level: .off, server: gemini4Server)
CHECK("cache is per instance: another instance learns on its own", c.calls.count == 2)
let alwaysFails: ([String: Any]) -> (Int, String) = { _ in (400, "Thinking budget is not supported. Use thinking level.") }
let d = send(modelId: "gemini-new-x", scope: "prov:C", level: .high, server: alwaysFails)
CHECK("still failing after the retry: exactly 2 calls, then the error", d.calls.count == 2 && !d.ok)
let e = send(modelId: "gemini-2.5-flash", scope: "prov:D", level: .low, server: { _ in (400, "Request contains an invalid argument.") })
CHECK("non-thinking 400: no retry (1 call)", e.calls.count == 1 && !e.ok)
let f = send(modelId: "gemini-3-flash-preview", scope: "prov:E", level: .off, server: gemini4Server)
CHECK("minimal rejected -> retried once as low", f.calls.count == 2 && j(f.calls[1]) == lowFloor && f.ok)
let g = send(modelId: "gemini-4-argon", scope: "prov:F", level: .high, server: gemini4Server)
CHECK("gemini-4-argon goes out right first time (1 call, level high)", g.calls.count == 1 && j(g.calls[0]) == lv("high"))
exit(fails == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-level-family-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h")
try! harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, cout) = run("/usr/bin/xcrun", ["swiftc", "-O", "-o", bin.path, src.path])
if cc != 0 { print(cout); check("harness compiles", false); exit(1) }
let (rc, out) = run(bin.path, [])
for line in out.split(separator: "\n") {
    if line.hasPrefix("  PASS ") { check(String(line.dropFirst(7)), true) }
    else if line.hasPrefix("  FAIL ") { check(String(line.dropFirst(7)), false) }
    else { print(line) }
}
if rc != 0 && failures == 0 { check("harness exit 0", false) }

print("[4] wiring")
let ios = ["Providers/Thinking/ThinkingRuleResolver.swift", "Providers/Gemini/GeminiProvider.swift",
           "Providers/Gemini/GeminiAgentProvider.swift", "Providers/Antigravity/AntigravityProvider.swift",
           "Providers/Antigravity/AntigravityAgentProvider.swift"]
for f in ios {
    let code = source(f).split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
    check("\(f): no `contains(\"gemini-3\")` left in code", !code.contains(#"contains("gemini-3")"#))
}
check("geminiThinkingConfig delegates to the family", resolver.contains("GeminiThinkingFamily.config(modelId: modelId, level: level, preferred: preferred)"))
let gp = source("Providers/Gemini/GeminiProvider.swift")
check("GeminiAgentProvider signature gate uses the family", source("Providers/Gemini/GeminiAgentProvider.swift").contains("let requiresSig = GeminiThinkingFamily.usesThinkingLevel(model.id)"))
check("AntigravityAgentProvider signature gate uses the family", source("Providers/Antigravity/AntigravityAgentProvider.swift").contains("let requiresSig = GeminiThinkingFamily.usesThinkingLevel(model.id)"))
let ag = source("Providers/Antigravity/AntigravityProvider.swift")
check("Antigravity off: minimal only where accepted", ag.contains(#"GeminiThinkingFamily.acceptsMinimal(id) ? "minimal" : "low""#))
let fetch = between(gp, "private func fetchData(", "private func drainErrorBody(") ?? ""
check("fetchData and openStream both retry only when !retried", fetch.components(separatedBy: "if !retried").count - 1 == 2)
check("both set retried = true before retrying", fetch.components(separatedBy: "retried = true").count - 1 == 2)
check("both retry only on 400", fetch.components(separatedBy: "statusCode == 400").count - 1 == 2)
check("openStream checks the status before returning bytes (nothing yielded yet)",
      fetch.contains("guard let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) else { return bytes }"))
check("[GeminiThinkingRetry] log line, no key or body", gp.contains("[GeminiThinkingRetry] model=") && !gp.contains("[GeminiThinkingRetry]\\(request"))
check("learned format is read for every resolve", gp.components(separatedBy: "preferred: learnedThinkingFormat").count - 1 == 2)
check("all four entry points go through the retrying helpers",
      gp.components(separatedBy: "try await fetchData(path:").count - 1 == 2
      && gp.components(separatedBy: "try await openStream(path:").count - 1 == 2)
check("no direct .data/.bytes(for:) outside the helpers",
      gp.components(separatedBy: ".data(for: request)").count - 1 == 1 && gp.components(separatedBy: ".bytes(for: request)").count - 1 == 1)

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
