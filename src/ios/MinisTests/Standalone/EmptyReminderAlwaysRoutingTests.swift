#!/usr/bin/env swift
// [T-b13-reminder-always] B13 step 3
//
// When a model returns nothing right after a tool result (or a bare agent
// callback), the agent loop injects a one-shot <system-reminder> and sends one
// more round. That round always went to the SAME model through
// streamWithAutoRetry, whatever the group's strategy (B13 R3). Owner decision:
// under "Always" it must not stay on that model - it goes straight to the next
// member; under "limited" nothing changes. With no other member to go to, the
// old same-model send is kept.
//
// The routing itself is EmptyResponseGroupLoop with skipCurrent (covered by
// EmptyResponseAlwaysSkipTests); this checks the reminder branch is wired to
// it, in the right order, and that the rest of the branch is untouched.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'EmptyReminderAlwaysRouting*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let src = (try? String(contentsOf: iosRoot.appendingPathComponent("Agent/Chat/AIChatViewModel+AgentLoop.swift"), encoding: .utf8)) ?? ""

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

// The reminder branch: from the one-shot flag to the "still empty" error.
let branch: String = {
    guard let s = src.range(of: "didInjectEmptyToolReminderThisRun = true"),
          let e = src.range(of: "if isEmptyResponse(reminderResult) {", range: s.upperBound..<src.endIndex) else { return "" }
    return String(src[s.lowerBound..<e.lowerBound])
}()
check("reminder branch found", !branch.isEmpty)
func pos(_ s: String) -> String.Index? { branch.range(of: s)?.lowerBound }

print("▶️  routing by strategy")
check("Always with a next member: the reminder round goes through the group loop, skipping the empty member",
      branch.contains("streamWithGroupFallbackUntilContent(")
      && branch.contains("messages: reminderHistory,")
      && branch.contains("skipCurrent: true"))
check("…only when the strategy is Always AND there is another member",
      branch.contains("if reminderStrategy == .always, reminderHasNextMember {"))
check("…the member that came back empty is put in the trail",
      branch.contains("fallbackReasons.append((model: entry.model.displayName, instance: inst, reason: AppLocalized(\"Empty response\")))"))
check("…and the switch is applied afterwards (provider, prompt, notice)",
      { () -> Bool in
          guard let call = pos("skipCurrent: true"), let apply = branch.range(of: "await applyFallbackSwitch()", range: call..<branch.endIndex) else { return false }
          return apply.lowerBound > call
      }())
check("limited (or no other member): still streamWithAutoRetry on the same model",
      branch.contains("reminderStream = try await streamWithAutoRetry(")
      || branch.contains("let reminderStream = try await streamWithAutoRetry("))

print("\n▶️  order and the parts that must not change")
if let problem = pos("if providerProblem(forEntryId: activeEntryId) != nil {"),
   let always = pos("if reminderStrategy == .always, reminderHasNextMember {") {
    check("a removed/disabled provider is still handled first", problem < always)
} else { check("branch landmarks found", false) }
check("the reminder history is built once, before routing",
      branch.contains("let reminderHistory = applyRequestImageBudget("))
check("the one-shot flag is still set before any reminder request", branch.hasPrefix("didInjectEmptyToolReminderThisRun = true"))
check("still-empty after the reminder still reports the error (not silent)",
      src.contains("if isEmptyResponse(reminderResult) {")
      && src.contains("throw LLMError.providerError(message: Self.emptyResultFailureMessage(reminderResult, afterReminder: true))"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
