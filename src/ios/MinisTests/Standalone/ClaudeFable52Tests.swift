// Tests for [FIX-261110-02] - Claude Fable 5.2 (claude-fable-5-2) and the
// Claude Code 2.1.321 fingerprint it needs, after CLIProxyAPI 19a0a854
// (registry entry), b4e7dbd2 (CLI baseline 2.1.321) and 6db7d4b8.
//
// Anthropic rejects claude-fable-5-2 from Claude Code older than 2.1.290:
//   400 "Claude Code 2.1.280 does not support this model"
//
// Compiles the REAL ThinkingLevelCatalog and the REAL Claude version gates
// (extracted from AnthropicProvider.swift) and runs the new id through them;
// reads the shipped ClaudeCLIMimicry headers and the OAuth beta list.
//
// Standalone: `swift ClaudeFable52Tests.swift` from this directory.
import Foundation

var failures = 0
func check(_ l: String, _ ok: Bool) {
    if ok { print("  ✅ \(l)") } else { print("  ❌ \(l)"); failures += 1 }
}
let root = FileManager.default.currentDirectoryPath + "/../../"
func src(_ p: String) -> String { (try? String(contentsOfFile: root + p, encoding: .utf8)) ?? "" }
let types = src("Providers/LLMTypes.swift")
let catalog = src("Providers/ThinkingLevelCatalog.swift")
let provider = src("Providers/Anthropic/AnthropicProvider.swift")
let client = src("Providers/Anthropic/OAuthHTTPClient.swift")
check("sources readable", !types.isEmpty && !catalog.isEmpty && !provider.isEmpty && !client.isEmpty)

print("▶️  catalog entry (19a0a854)")
let entry: String = {
    guard let r = types.range(of: "static let claudeFable52 = LLMModel(") else { return "" }
    return String(types[r.lowerBound...].prefix(260))
}()
check("claudeFable52 is claude-fable-5-2 / \"Claude Fable 5.2\" / Anthropic",
      entry.contains("id: \"claude-fable-5-2\"") && entry.contains("displayName: \"Claude Fable 5.2\"")
      && entry.contains("provider: \"Anthropic\""))
check("1M context, 128K output", entry.contains("contextWindow: 1_000_000") && entry.contains("maxOutputTokens: 128_000"))
check("no modality override: Claude's default (text + image in, text out) applies", !entry.contains("modalityOverride"))
let list: String = {
    guard let s = types.range(of: "static let allAnthropic: [LLMModel] = ["),
          let e = types.range(of: "]", range: s.upperBound..<types.endIndex) else { return "" }
    return String(types[s.upperBound..<e.lowerBound])
}()
check("allAnthropic lists it first, ahead of Fable 5.1",
      list.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(".claudeFable52, .claudeFable51,"))

print("▶️  real ThinkingLevelCatalog + real Claude version gates")
func extract(_ text: String, from start: String, through endMarker: String) -> String? {
    guard let s = text.range(of: start),
          let e = text.range(of: endMarker, range: s.upperBound..<text.endIndex) else { return nil }
    return String(text[s.lowerBound..<e.upperBound])
}
guard let gates = extract(provider, from: "    static func parseClaudeVersion(",
                          through: "        return .lowEffort\n    }") else {
    print("❌ could not extract the Claude version gates"); exit(1)
}
let harness = """
import Foundation
enum ThinkingLevel: String { case off, low, medium, high, xhigh, max, ultra }
\(catalog)
enum Gates {
\(gates)
}
for id in CommandLine.arguments.dropFirst() {
    let v = Gates.parseClaudeVersion(id).map { "\\($0.major).\\($0.minor)" } ?? "nil"
    print("\\(id) ceiling=\\(ThinkingLevelCatalog.declaredMaxLevel(for: id)?.rawValue ?? "nil") version=\\(v) noTemp=\\(Gates.modelRejectsTemperature(id)) adaptive=\\(Gates.modelUsesAdaptiveThinking(id)) xhigh=\\(Gates.supportsXhighEffort(id)) off=\\(Gates.offThinking(for: id))")
}
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("f52-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let main = tmp.appendingPathComponent("main.swift"); try! harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try! p.run(); p.waitUntilExit()
    return (p.terminationStatus, String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
}
let bin = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-o", bin, main.path])
check("catalog + gates compile standalone", cs == 0)
if cs != 0 { print(cout); exit(1) }
let (_, o) = run(bin, ["claude-fable-5-2", "claude-fable-5.2", "anthropic/claude-fable-5.2", "claude-fable-5-1"])
func line(_ id: String) -> String { o.split(separator: "\n").first { $0.hasPrefix(id + " ") }.map(String.init) ?? "" }
let f52 = line("claude-fable-5-2")
check("thinking levels reach max: ceiling .max for claude-fable-5-2", f52.contains("ceiling=max"))
check("…also for the dotted spelling (claude-fable-5.2)", line("claude-fable-5.2").contains("ceiling=max"))
check("…not for a vendor-prefixed relay id, like the other claude rules",
      line("anthropic/claude-fable-5.2").contains("ceiling=nil"))
check("the rule is scoped to 5-2: claude-fable-5-1 gets no rule", line("claude-fable-5-1").contains("ceiling=nil"))
check("parsed as Claude 5.2", f52.contains("version=5.2"))
check("Claude-5 wire path: no temperature, adaptive thinking, xhigh accepted",
      f52.contains("noTemp=true") && f52.contains("adaptive=true") && f52.contains("xhigh=true"))
// Upstream `zero_allowed: false`: thinking cannot be switched off, so "off"
// must never become `disabled`.
check("thinking off: adaptive + low effort, never disabled", f52.contains("off=lowEffort"))

print("▶️  CLI fingerprint (b4e7dbd2)")
func header(_ name: String) -> String? {
    guard let r = client.range(of: "\"\(name)\": \"") else { return nil }
    let rest = client[r.upperBound...]
    return rest.firstIndex(of: "\"").map { String(rest[rest.startIndex..<$0]) }
}
check("User-Agent claude-cli/2.1.321 (external, cli)", header("User-Agent") == "claude-cli/2.1.321 (external, cli)")
check("Stainless package 0.128.0", header("X-Stainless-Package-Version") == "0.128.0")
check("Stainless runtime v26.12.1", header("X-Stainless-Runtime-Version") == "v26.12.1")
if let v = header("User-Agent")?.split(separator: "/").dropFirst().first?.split(separator: " ").first {
    let parts = v.split(separator: ".").compactMap { Int($0) }
    check("version clears Fable 5.2's 2.1.290 floor (and Opus 5.5's 2.1.280)",
          !parts.lexicographicallyPrecedes([2, 1, 290]))
}

print("▶️  anthropic-beta order (2.1.321 captures)")
let betas: [String] = {
    guard let s = client.range(of: "let mimicryBetas = ["),
          let e = client.range(of: "]", range: s.upperBound..<client.endIndex) else { return [] }
    return client[s.upperBound..<e.lowerBound].components(separatedBy: "\n").compactMap { l in
        let t = l.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("\"") else { return nil }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: "\","))
    }
}()
check("beta list follows 2.1.321's order", betas == [
    "claude-code-20250219",
    "oauth-2025-04-20",
    "interleaved-thinking-2025-05-14",
    "context-management-2025-06-27",
    "prompt-caching-scope-2026-01-05",
    "thinking-token-count-2026-05-13",
    "effort-2025-11-24",
    "extended-cache-ttl-2025-04-11",
])
check("redact-thinking stays omitted (thinking text must stay visible)",
      !betas.contains("redact-thinking-2026-02-12"))
check("mid-conversation-system is not sent unasked (2.1.321 dropped it)",
      !betas.contains("mid-conversation-system-2026-04-07"))

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
