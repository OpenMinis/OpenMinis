#!/usr/bin/env swift
// [FEAT-261020-17] The agent loop's hard turn cap is 500 and has one source:
// AIChatViewModel.maxAgentTurns. Sub-agent helpers and scheduled jobs use it
// through HelperRunner.helperMaxTurns, and the stop message prints the cap
// that applied rather than a literal.
//
// Run: swift AgentTurnCapTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "  ❌ \(l)"); if !ok { failures += 1 } }

let vm = source("Agent/Chat/AIChatViewModel.swift")
let helper = source("Agent/Jobs/HelperRunner.swift")
let loop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")
check("maxAgentTurns = 500", vm.contains("static let maxAgentTurns = 500"))
check("helper cap follows maxAgentTurns", helper.contains("static let helperMaxTurns = maxAgentTurns"))
check("loop reads the cap from helperConfig or maxAgentTurns",
      loop.contains("let turnCap = helperConfig?.maxTurns ?? Self.maxAgentTurns"))
check("stop message prints the applied cap", loop.contains("Stopped after \\(turnCap) agent turns"))
check("no literal 200 cap left", !vm.contains("maxAgentTurns = 200") && !helper.contains("helperMaxTurns = 200"))
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
