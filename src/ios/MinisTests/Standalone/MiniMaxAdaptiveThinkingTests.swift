// Tests for [FIX-261031-07, GH #311] - MiniMax M3+ thinking on the Anthropic
// protocol.
//
// MiniMax documents `thinking: {"type":"adaptive"}` as "on" for M3 and an
// absent field as "off". Minis used to send Claude's legacy `enabled` +
// budget_tokens shape (or, with the capability unknown, no intent at all), so
// M3 mostly did not think even with thinking switched on.
//
// Ports (kept in sync by the source guards at the end):
//   ThinkingRuleResolver.miniMaxUsesAdaptiveSwitch
//   the MiniMax branch of ThinkingRuleResolver.anthropicThinkingShape
//   the MiniMax branch of RequestBodyPatcher.injectThinkingConfig
//
// Standalone (`swift MiniMaxAdaptiveThinkingTests.swift`) like its neighbours.
import Foundation

var failures = 0
func check(_ l: String, _ a: Bool, _ e: Bool = true) {
    if a == e { print("  ✅ \(l)") } else { print("  ❌ \(l) — expected \(e), got \(a)"); failures += 1 }
}
func source(_ rel: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

// MARK: - Ports

func miniMaxUsesAdaptiveSwitch(_ modelId: String) -> Bool {
    let lower = modelId.lowercased()
    guard let range = lower.range(of: #"minimax[-_/ .]?m[0-9]+"#, options: .regularExpression) else {
        return false
    }
    let digits = lower[range].reversed().prefix(while: \.isNumber).reversed()
    return (Int(String(digits)) ?? 0) >= 3
}

/// Shape: an enable intent for MiniMax M3+ unless the capability is known false.
func miniMaxShape(_ id: String, enabled: Bool, supportsReasoning: Bool?) -> [String: String]? {
    guard enabled, supportsReasoning != false, miniMaxUsesAdaptiveSwitch(id) else { return nil }
    return ["effort": "medium"]
}

// MARK: - Cases

print("MiniMax version match")
check("MiniMax-M3", miniMaxUsesAdaptiveSwitch("MiniMax-M3"))
check("minimax-m3.5", miniMaxUsesAdaptiveSwitch("minimax-m3.5"))
check("openrouter/minimax/minimax-m3", miniMaxUsesAdaptiveSwitch("openrouter/minimax/minimax-m3"))
check("MiniMax-M4", miniMaxUsesAdaptiveSwitch("MiniMax-M4"))
check("MiniMax-M10", miniMaxUsesAdaptiveSwitch("MiniMax-M10"))
check("MiniMax-M2.7 keeps the old shape", miniMaxUsesAdaptiveSwitch("MiniMax-M2.7"), false)
check("minimax-text-01 (no M version)", miniMaxUsesAdaptiveSwitch("minimax-text-01"), false)
check("claude-sonnet-5-5", miniMaxUsesAdaptiveSwitch("claude-sonnet-5-5"), false)

print("Shape")
check("M3 on, capability unknown -> intent", miniMaxShape("MiniMax-M3", enabled: true, supportsReasoning: nil) != nil)
check("M3 on, capability true -> intent", miniMaxShape("MiniMax-M3", enabled: true, supportsReasoning: true) != nil)
check("M3 on, capability false -> none", miniMaxShape("MiniMax-M3", enabled: true, supportsReasoning: false) == nil)
check("M3 off -> none", miniMaxShape("MiniMax-M3", enabled: false, supportsReasoning: true) == nil)

print("Source guards")
let resolver = source("Providers/Thinking/ThinkingRuleResolver.swift")
let patcher = source("Providers/Anthropic/OAuthHTTPClient.swift")
check("resolver has the same version regex", resolver.contains(#"minimax[-_/ .]?m[0-9]+"#))
check("resolver: M3+ is version >= 3", resolver.contains("return (Int(String(digits)) ?? 0) >= 3"))
check("shape: only an explicit false blocks it",
      resolver.contains("if level.isEnabled, supportsReasoning != false,\n           miniMaxUsesAdaptiveSwitch(modelId) {"))
check("patcher sends {type: adaptive} for MiniMax",
      patcher.contains("ThinkingRuleResolver.miniMaxUsesAdaptiveSwitch(modelId)")
          && patcher.contains(#"json["thinking"] = ["type": "adaptive"]"#))
check("patcher drops output_config for MiniMax", patcher.contains(#"json.removeValue(forKey: "output_config")"#))

if failures == 0 { print("ALL PASSED") } else { print("\(failures) FAILED"); exit(1) }
