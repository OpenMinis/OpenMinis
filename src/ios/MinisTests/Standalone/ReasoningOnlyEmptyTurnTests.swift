#!/usr/bin/env swift
// [T-ios-reasoning-only-silent-exit] A turn that produced only reasoning and
// then stopped ended the run silently on one path (B15 R1).
//
// 627f7c403 made the main loop's `isEmptyResponse` treat a reasoning-only stop
// as empty (reminder → transient retry → group fallback). Two places still
// counted the reasoning as content:
//   * `streamWithGroupFallbackUntilContent` (AIChatViewModel+Fallback.swift)
//     had its own copy of the check with `!hasReasoning`, so a reasoning-only
//     result coming back from the fallback was returned as a success;
//   * the no-tool exit's "empty endTurn" branch required
//     `reasoningContent` to be empty, so that result set no error and left
//     `canResume` false (it is cleared just above) — the run simply stopped.
// DeepSeek's DSML leak (tool call written inside the thinking) reaches exactly
// this path on its second occurrence in a run.
//
//   [1] the shared classifier (model of the shipping predicate)
//   [2] the fallback loop uses the same classifier, no reasoning exemption
//   [3] the no-tool exit: reasoning-only → error + Resume, exemptions kept
//
// Judged per request, not per bubble: `isEmptyResponse` reads one StreamResult
// (this request's text / tool entries) and the no-tool exit reads this turn's
// `assistantText`, so text from an earlier turn of the same bubble cannot mask
// an empty turn (the Android e664f4092 `turnHasText` bug does not exist here).
//
// Run: swift ReasoningOnlyEmptyTurnTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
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

let loop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")
let fallback = source("Agent/Chat/AIChatViewModel+Fallback.swift")
check("sources found", !loop.isEmpty && !fallback.isEmpty)

// MARK: - [1] classifier model

print("\n[1] the shared empty-turn classifier")
enum Stop { case endTurn, toolUse, maxTokens, refusal }
struct R { var text = ""; var entries = 0; var reasoning: String? = nil; var interrupted = false; var stop: Stop? = nil }
/// Port of `AIChatViewModel.isEmptyStreamResult`.
func isEmptyStreamResult(_ r: R) -> Bool {
    r.text.isEmpty && r.entries == 0 && !r.interrupted && r.stop != .maxTokens && r.stop != .refusal
}
check("reasoning-only endTurn is empty", isEmptyStreamResult(R(reasoning: "…</｜｜DSML｜｜ parameter>", stop: .endTurn)))
check("reasoning-only nil stop is empty", isEmptyStreamResult(R(reasoning: "thinking", stop: nil)))
check("reasoning + a tool call is not empty", !isEmptyStreamResult(R(entries: 1, reasoning: "read it", stop: .toolUse)))
check("text is not empty", !isEmptyStreamResult(R(text: "done", reasoning: "x", stop: .endTurn)))
check("max tokens and refusal keep their own paths",
      !isEmptyStreamResult(R(stop: .maxTokens)) && !isEmptyStreamResult(R(stop: .refusal)))
check("an interrupted stream is not empty (it is retried as interrupted)",
      !isEmptyStreamResult(R(interrupted: true, stop: nil)))
let predicate = between(loop, "static func isEmptyStreamResult(_ r: StreamResult) -> Bool {", "\n    }\n") ?? ""
check("source: one shared predicate with exactly these terms",
      predicate.contains("return r.assistantText.isEmpty && r.toolEntries.isEmpty\n            && !r.isStreamInterrupted\n            && r.stopReason != .maxTokens")
      && predicate.contains("&& r.stopReason != .refusal")
      && !predicate.contains("let hasReasoning") && !predicate.contains("r.reasoningContent"))
check("source: the loop's isEmptyResponse delegates to it",
      loop.contains("func isEmptyResponse(_ r: StreamResult) -> Bool {\n                Self.isEmptyStreamResult(r)\n            }"))

// MARK: - [2] fallback loop

print("\n[2] streamWithGroupFallbackUntilContent")
// [T-b13-empty-fallback] The loop moved into EmptyResponseGroupLoop; the
// view model passes it the empty predicate.
let untilContent = between(fallback, "func streamWithGroupFallbackUntilContent(", "// BEGIN EmptyResponseGroupLoop") ?? ""
check("found the fallback empty check", !untilContent.isEmpty)
check("no reasoning exemption left in the fallback check",
      !untilContent.contains("let hasReasoning") && !untilContent.contains("!hasReasoning &&")
      && !untilContent.contains("result.reasoningContent"))
check("the fallback check is the shared classifier",
      untilContent.contains("isEmpty: { Self.isEmptyStreamResult($0) }"))

// MARK: - [3] no-tool exit

print("\n[3] the no-tool exit")
let exitBranch = between(loop, "} else if stopReason == .endTurn && assistantText.isEmpty", "// Flush any remaining unspoken text") ?? ""
check("found the empty-endTurn branch", !exitBranch.isEmpty)
check("a reasoning-only stop is no longer exempt",
      !exitBranch.contains("(streamResult.reasoningContent ?? \"\").isEmpty"))
check("the deliberate exemptions are kept",
      exitBranch.contains("&& !droppedBridgeEcho") && exitBranch.contains("&& !textAskNudgeSent")
      && exitBranch.contains("&& !(userAskDeferred && userAskAskedThisRun)"))
check("the branch shows a hint and offers Resume",
      exitBranch.contains("messages[msgIdx].error = AppLocalized(\"Model returned an empty response. Please try again or switch models.\")")
      && exitBranch.contains("canResume = true"))
check("a reasoning-only stop is logged as such",
      exitBranch.contains("[ReasoningOnly]"))

// MARK: - [4] wording when retries are spent (B15 step 3)

print("\n[4] no \"overloaded\" for a reasoning-only stop")
// The retry path threw providerError("Server is overloaded") and the reminder
// path "…It may be overloaded…" for ANY empty result. That text lands in the
// group-fallback trail ("Provider error: Server is overloaded") and in the
// group-exhausted error, blaming the provider for a model that answered with
// thinking only. A DSML leak never gets here (isEmptyStreamResult exempts it).
func failureMessage(_ r: R, afterReminder: Bool) -> String {
    let reasoningOnly = !(r.reasoning ?? "").isEmpty
    if afterReminder {
        return reasoningOnly
            ? "The model returned only its thinking after a tool result, even after a reminder — no reply and no tool call."
            : "The model returned no response after a tool result, even after a reminder. It may be overloaded — please retry or switch models."
    }
    return reasoningOnly ? "The model returned only its thinking — no reply and no tool call." : "Server is overloaded"
}
check("reasoning-only after retries: no overload claim",
      !failureMessage(R(reasoning: "x", stop: .endTurn), afterReminder: false).contains("overloaded"))
check("reasoning-only after the reminder: no overload claim",
      !failureMessage(R(reasoning: "x", stop: .endTurn), afterReminder: true).contains("overloaded"))
check("a truly empty result keeps the old wording",
      failureMessage(R(stop: .endTurn), afterReminder: false) == "Server is overloaded"
      && failureMessage(R(stop: .endTurn), afterReminder: true).contains("It may be overloaded"))
let helper = between(loop, "static func emptyResultFailureMessage(_ r: StreamResult, afterReminder: Bool) -> String {", "\n    }\n") ?? ""
check("source: one helper with exactly this wording",
      helper.contains("let reasoningOnly = !(r.reasoningContent ?? \"\").isEmpty")
      && helper.contains("\"The model returned only its thinking after a tool result, even after a reminder — no reply and no tool call.\"")
      && helper.contains("\"The model returned no response after a tool result, even after a reminder. It may be overloaded — please retry or switch models.\"")
      && helper.contains("\"The model returned only its thinking — no reply and no tool call.\"")
      && helper.contains("\"Server is overloaded\""))
check("source: the retry path uses it",
      loop.contains("throw LLMError.providerError(message: Self.emptyResultFailureMessage(retryResult, afterReminder: false))")
      && !loop.contains("throw LLMError.providerError(message: \"Server is overloaded\")"))
check("source: the reminder path uses it",
      loop.contains("throw LLMError.providerError(message: Self.emptyResultFailureMessage(reminderResult, afterReminder: true))"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
