#!/usr/bin/env swift
// [FIX-261106-09] (INV-261106-03 P0) Always strategy with nowhere to fall back to.
//
// Under the Always fallback strategy a network-type error (LLMError.isRetryable:
// -1001/-1004/-1005/-1009/-1200) used to skip the 3/5/10/15/30 s retry ladder
// and, in a one-member group, end the turn at once; a stream that broke midway
// was re-sent once with no wait. Now, with no member to move to, such an error
// gets the ladder once. A member to move to still gets the request at once, and
// non-retryable errors are unchanged.
//
// Compiles the shipping AlwaysStrategyRetryRule block, drives it through a
// small model of streamWithGroupFallback's Always branch, and guards the wiring
// in the two call sites.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'AlwaysSingleMemberRetry*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let fb = read("Agent/Chat/AIChatViewModel+Fallback.swift")
let loopSrc = read("Agent/Chat/AIChatViewModel+AgentLoop.swift")

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

guard let b = fb.range(of: "// BEGIN AlwaysStrategyRetryRule\n"),
      let e = fb.range(of: "// END AlwaysStrategyRetryRule", range: b.upperBound..<fb.endIndex) else {
    print("❌ BEGIN/END AlwaysStrategyRetryRule block not found"); exit(1)
}
let block = String(fb[b.upperBound..<e.lowerBound])

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

enum Err { case network, http401, http429, http400
    var isRetryable: Bool { self == .network }
    var isFallbackable: Bool { self != .network }
}

/// A model of streamWithGroupFallback's error handling under Always: each
/// request goes to `current`; on a failure the rule decides between the next
/// member and the ladder (which retries the same member `ladderLength` times).
/// Returns the sequence of events.
func runAlways(members: [String], failing: [String: Err], ladderLength: Int = 5,
               ladderAlreadySpent: Bool = false, userStopped: Bool = false) -> [String] {
    var events: [String] = []
    var current = members[0]
    var tried: Set<String> = [current]
    var ladderSpent = ladderAlreadySpent
    func next(after m: String) -> String? {
        guard members.count > 1, let i = members.firstIndex(of: m) else { return nil }
        return members[(i + 1) % members.count]
    }
    while events.count < 50 {
        events.append("req:\(current)")
        guard let err = failing[current] else { events.append("ok:\(current)"); return events }
        if userStopped { events.append("stopped"); return events }   // StopRouting runs first
        let n = next(after: current)
        let hasUntried = n.map { !tried.contains($0) } ?? false
        if err.isFallbackable && hasUntried {
            current = n!; tried.insert(current); events.append("advance:\(current)"); continue
        }
        if err.isFallbackable { events.append("exhausted"); return events }
        switch AlwaysStrategyRetryRule.preStream(isRetryable: err.isRetryable, hasUntriedNext: hasUntried,
                                                 ladderSpent: ladderSpent) {
        case .advance:
            if hasUntried { current = n!; tried.insert(current); events.append("advance:\(current)"); continue }
            events.append("exhausted"); return events
        case .retryLadder:
            ladderSpent = true
            for k in 1...ladderLength { events.append("ladder:\(k)/\(ladderLength):\(current)") }
            // The ladder's attempts all fail with the same error in this model,
            // then the limited-style exhaustion: no untried member -> exhausted.
            events.append("exhausted"); return events
        }
    }
    events.append("LOOP"); return events
}

print("▶️  1. the rule")
do {
    typealias R = AlwaysStrategyRetryRule
    check("no member to move to + network error + ladder unspent → ladder",
          R.preStream(isRetryable: true, hasUntriedNext: false, ladderSpent: false) == .retryLadder)
    check("ladder already spent → no second ladder",
          R.preStream(isRetryable: true, hasUntriedNext: false, ladderSpent: true) == .advance)
    check("a member to move to → move at once, even for a network error",
          R.preStream(isRetryable: true, hasUntriedNext: true, ladderSpent: false) == .advance)
    check("non-retryable error with nowhere to go → no ladder",
          R.preStream(isRetryable: false, hasUntriedNext: false, ladderSpent: false) == .advance)
    check("mid-stream: network break, no other member → ladder",
          R.midStreamUsesLadder(isRetryable: true, isFallbackable: false, hasNextMember: false))
    check("mid-stream: network break with another member → direct fallback",
          !R.midStreamUsesLadder(isRetryable: true, isFallbackable: false, hasNextMember: true))
    check("mid-stream: fallbackable error (401/429/4xx) → never the ladder",
          !R.midStreamUsesLadder(isRetryable: false, isFallbackable: true, hasNextMember: false))
}

print("▶️  2. single-member Always + network error")
do {
    let ev = runAlways(members: ["A"], failing: ["A": .network])
    check("enters the 5-step ladder on the same member",
          ev == ["req:A"] + (1...5).map { "ladder:\($0)/5:A" } + ["exhausted"])
    check("the ladder runs exactly once (no always → ladder → always loop)",
          ev.filter { $0.hasPrefix("ladder:1/") }.count == 1 && !ev.contains("LOOP"))
    let spent = runAlways(members: ["A"], failing: ["A": .network], ladderAlreadySpent: true)
    check("handed in with the ladder spent (mid-stream exhaustion) → no second ladder",
          spent == ["req:A", "exhausted"])
}

print("▶️  3. multi-member Always keeps moving at once")
do {
    let ev = runAlways(members: ["A", "B", "C"], failing: ["A": .network, "B": .network])
    check("A fails → B at once, B fails → C at once, C answers",
          ev == ["req:A", "advance:B", "req:B", "advance:C", "req:C", "ok:C"])
    let all = runAlways(members: ["A", "B"], failing: ["A": .network, "B": .network])
    check("every member failed → the last one gets the ladder once (next member already tried)",
          all == ["req:A", "advance:B", "req:B"] + (1...5).map { "ladder:\($0)/5:B" } + ["exhausted"])
}

print("▶️  4. non-retryable errors are unchanged")
do {
    for err in [Err.http401, .http429, .http400] {
        let ev = runAlways(members: ["A"], failing: ["A": err])
        check("\(err): single member → exhausted at once, no ladder", ev == ["req:A", "exhausted"])
    }
}

print("▶️  5. Stop")
do {
    let ev = runAlways(members: ["A"], failing: ["A": .network], userStopped: true)
    check("a user Stop ends the run before the rule is asked", ev == ["req:A", "stopped"])
}

exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("always-ladder-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (block + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1 }

func slice(_ src: String, from: String, to: String) -> String {
    guard let s = src.range(of: from), let e = src.range(of: to, range: s.upperBound..<src.endIndex) else { return "" }
    return String(src[s.lowerBound..<e.upperBound])
}

print("\n▶️  6. pre-stream wiring (AIChatViewModel+Fallback.swift)")
do {
    let generic = slice(fb, from: "                // Check if group uses \"always\" fallback strategy",
                        to: "Network error, unknown error, etc.: use auto-retry with countdown")
    check("the Always branch asks the rule", generic.contains("AlwaysStrategyRetryRule.preStream("))
    check("…with the error's isRetryable, the untried-next test and the spent flag",
          generic.contains("isRetryable: (error as? LLMError)?.isRetryable == true")
          && generic.contains("!triedEntries.contains(next), store.entry(for: next) != nil")
          && generic.contains("ladderSpent: alwaysLadderSpent"))
    check("taking the ladder marks it spent and falls through (no continue)",
          generic.contains("alwaysLadderSpent = true") && generic.contains("// Falls through to the auto-retry ladder below."))
    let ladderArm = slice(generic, from: "if groupFallbackStrategy == .always, alwaysStep == .retryLadder {",
                          to: "} else if groupFallbackStrategy == .always {")
    check("the ladder arm has no continue/throw", !ladderArm.isEmpty && !ladderArm.contains("continue") && !ladderArm.contains("throw"))
    let catchBlock = slice(fb, from: "            } catch {\n                if StopRouting.endsRun(", to: "AlwaysStrategyRetryRule.preStream(")
    check("a user Stop is handled before the Always rule (FIX-261031-04)", !catchBlock.isEmpty)
    check("the spent flag starts from the caller's retryLadderSpent",
          fb.contains("var alwaysLadderSpent = retryLadderSpent"))
    check("UntilContent hands retryLadderSpent through",
          fb.contains("retryLadderSpent: Bool = false\n    ) async throws -> StreamResult {")
          && fb.contains("priorError: pendingPriorError,\n                    retryLadderSpent: retryLadderSpent"))
    check("ROUTE start / trying lines carry strategy=",
          fb.contains("🔀ROUTE start: activeEntryId=\\(_aeid ?? \"nil\") activeGroupId=\\(_agid ?? \"nil\") strategy=")
          && fb.contains("🔀ROUTE trying entry=\\(currentEntryId ?? \"nil\") strategy="))
}

print("\n▶️  7. mid-stream wiring (AIChatViewModel+AgentLoop.swift)")
do {
    check("the mid-stream branch asks the rule", loopSrc.contains("AlwaysStrategyRetryRule.midStreamUsesLadder("))
    check("Always with the ladder takes the autoRetry else-branch",
          loopSrc.contains("if (midStreamFbStrategy == .always && !alwaysUsesLadder) || streamError.isFallbackable {"))
    check("…whose re-send waits first (afterAbandoned)", loopSrc.contains("afterAbandoned: streamError"))
    check("the retry-exhausted group call says the ladder is spent",
          loopSrc.contains("priorError: retryError,") && loopSrc.contains("retryLadderSpent: true"))
    let stopFirst = slice(loopSrc, from: "catch let streamError as LLMError", to: "AlwaysStrategyRetryRule.midStreamUsesLadder(")
    check("the user-stop exit comes before the mid-stream rule",
          stopFirst.contains("StopRouting.endsRun(") || stopFirst.contains("userDidCancel"))
}

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
