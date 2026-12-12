#!/usr/bin/env swift
// [T-la-finish-hold] [T-la-finish-single-flight] [T-la-finish-own-bgtask]
// [T-la-finish-without-grant] [T-la-final-state] [T-la-stale]
// [T-la-completion-bypass]
//
// A task ending while Minis is in the background often left the Live Activity
// on "running" (or removed it with no final state). Causes, from the
// investigation:
//   1. the keep-alive (location, continued task) was torn down BEFORE the
//      final update, and iOS 26/27 renders background updates only while one
//      of those holds the app;
//   2. a second finish caller returned at once and released its background
//      task while the first was still awaiting;
//   3. a run whose finite task was given up mid-run (.endOnly) skipped its
//      finish and notification entirely;
//   4. interrupted runs ended `.immediate` and failed runs showed green;
//   5. no staleDate, and per-session completions waited out the throttle.
//
//   [1] LiveSessionSnapshot / LiveSessionEndOutcome compiled standalone:
//       states saved before `endOutcome` existed still decode
//   [2..5] source guards on the ordering and wiring above
//
// Run: swift LiveActivityFinishTests.swift   (needs swiftc)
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

let shared = source("Shared/LiveSessionModels.swift")
let manager = source("Agent/Background/AgentLiveActivityManager.swift")
let bka = source("Agent/Background/BackgroundKeepAliveManager.swift")
let bg = source("Agent/Chat/AIChatViewModel+BackgroundTask.swift")
let widget = source("AgentWidget/AgentLiveActivityWidget.swift")
let catalog = source("Localizable.xcstrings")

// MARK: [1] decoding
// The slice holds LiveSessionSnapshot and LiveSessionEndOutcome (no ActivityKit).
guard let snapshot = between(shared, "import Foundation\n", "// END LiveSessionEndOutcome"),
      snapshot.contains("enum LiveSessionEndOutcome") else {
    print("❌ LiveSessionSnapshot / LiveSessionEndOutcome not found"); exit(1)
}
let harness = "import Foundation\n" + snapshot + #"""

var fails = 0
func CHECK(_ label: String, _ ok: Bool) { print("  \(ok ? "PASS" : "FAIL") \(label)"); if !ok { fails += 1 } }
func decode(_ json: String) -> LiveSessionSnapshot? { try? JSONDecoder().decode(LiveSessionSnapshot.self, from: Data(json.utf8)) }
let old = #"{"sessionId":"s","title":"t","toolIcon":"terminal","toolStatus":"run","loopIteration":3,"isCompleted":true,"lastMessage":"done"}"#
CHECK("a snapshot saved before endOutcome decodes, as completed", decode(old)?.endKind == .completed && decode(old)?.endOutcome == nil)
let stopped = #"{"sessionId":"s","title":"t","toolIcon":"x","toolStatus":"","loopIteration":0,"isCompleted":true,"lastMessage":"","endOutcome":"stopped"}"#
CHECK("endOutcome \"stopped\" reads as stopped", decode(stopped)?.endKind == .stopped)
let future = #"{"sessionId":"s","title":"t","toolIcon":"x","toolStatus":"","loopIteration":0,"isCompleted":true,"lastMessage":"","endOutcome":"exploded"}"#
CHECK("an outcome a later build adds still decodes (as completed)", decode(future)?.endKind == .completed)
var snap = LiveSessionSnapshot(sessionId: "a", title: "t", toolIcon: "x", toolStatus: "", loopIteration: 1)
snap.isCompleted = true; snap.endOutcome = LiveSessionEndOutcome.paused.rawValue
let round = (try? JSONEncoder().encode(snap)).flatMap { try? JSONDecoder().decode(LiveSessionSnapshot.self, from: $0) }
CHECK("round trip keeps the outcome", round?.endKind == .paused && round == snap)
exit(fails == 0 ? 0 : 1)
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("la-finish-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h")
try! harness.write(to: src, atomically: true, encoding: .utf8)
print("[1] decoding")
let (cc, cout) = run("/usr/bin/xcrun", ["swiftc", "-O", "-o", bin.path, src.path])
if cc != 0 { print(cout); check("harness compiles", false) } else {
    let (rc, out) = run(bin.path, [])
    for line in out.split(separator: "\n") {
        if line.hasPrefix("  PASS ") { check(String(line.dropFirst(7)), true) }
        else if line.hasPrefix("  FAIL ") { check(String(line.dropFirst(7)), false) }
        else { print(line) }
    }
    if rc != 0 && failures == 0 { check("harness exit 0", false) }
}

// MARK: [2] keep-alive held through the final update
print("[2] keep-alive holds until the final state was pushed")
let deactivate = between(bka, "logger.info(\"[BackgroundKeepAlive] Deactivating keep-alive\")", "// [T-bka-la-before-task] Evaluated after") ?? ""
check("deactivate begins the hold and finishes the Live Activity through it",
      deactivate.contains("beginFinishHold(reason: \"deactivate\", finishLiveActivity: true)"))
check("deactivate no longer tears location / the continued task down itself",
      !deactivate.contains("disarmBackgroundLocation()") && !deactivate.contains("evaluateBackgroundActivitySession()")
      && !deactivate.contains("evaluateContinuedProcessing(caller: \"deactivate\")"))
let hold = between(bka, "private func beginFinishHold(", "private func cancelFinishHold(") ?? ""
check("the hold awaits the finish, THEN waits finishHold, THEN ends", {
    guard let f = hold.range(of: "await AgentLiveActivityManager.shared.finishActivity(awaitCallerDetails: true)"),
          let w = hold.range(of: "AgentLiveActivityManager.finishHold"),
          let e = hold.range(of: "self?.endFinishHold(generation: generation)") else { return false }
    return f.lowerBound < w.lowerBound && w.lowerBound < e.lowerBound }())
let endHold = between(bka, "private func endFinishHold(generation: Int) {", "// MARK: - App Icon Badge") ?? ""
check("a run that started during the hold cancels the teardown",
      endHold.contains("generation == finishHoldGeneration") && endHold.contains("guard !isActive, !continuedBusy")
      && bka.contains("cancelFinishHold(reason: \"activate\")") && bka.contains("cancelFinishHold(reason: \"runStart\")"))
check("teardown keeps the original order: continued task, disarm, location, session, retract", {
    let steps = ["evaluateContinuedProcessing(caller: \"deactivate\")", "disarmBackgroundLocation()",
                 "evaluateLocationUpdates()", "evaluateBackgroundActivitySession()",
                 "retractOrphanedLocationSession(caller: \"deactivate\")"]
    let idx = steps.compactMap { endHold.range(of: $0)?.lowerBound }
    return idx.count == steps.count && zip(idx, idx.dropFirst()).allSatisfy { $0 < $1 } }())
check("during the hold, running location updates / session stay (nothing new starts)",
      bka.contains("let shouldUpdate = (isActive || (finishHolding && locationUpdating))")
      && bka.contains("let shouldRun = (isActive || (finishHolding && liveUpdatesTask != nil))"))
check("during the hold, the continued task is kept and nothing new is submitted",
      bka.contains("if finishHolding && !continuedBusy { return }"))
check("run end without Enhanced Background also holds the continued task",
      bka.contains("beginFinishHold(reason: \"runEnd\", finishLiveActivity: false)"))

// MARK: [3] one finish, awaited by every caller
print("[3] finish: single flight, own background task, final states")
let pub = between(manager, "func finishActivity(lastMessages: [String: String] = [:],", "/// [T-ios-delete-session-live-activity] Called when a session is deleted.") ?? ""
check("a second caller waits for the finish in flight (no early return)",
      pub.contains("await previous?.value") && pub.contains("await task.value") && !manager.contains("already finishing — skip duplicate call"))
check("summary and outcome are recorded BEFORE waiting", {
    guard let r = pub.range(of: "finishDetails[sid] = detail"), let w = pub.range(of: "await task.value") else { return false }
    return r.lowerBound < w.lowerBound }())
let fin = between(manager, "private func _finishActivity(awaitCallerDetails: Bool) async {", "/// Collapse a stored last-message body") ?? ""
check("the finish takes its own background task, ended after the hold",
      fin.contains("let finishTask = beginFinishBackgroundTask()") && fin.contains("Self.finishHold") && fin.contains("finishTask.end()"))
check("the keep-alive's finish waits briefly for the session's own details",
      fin.contains("if awaitCallerDetails {") && fin.contains("freshFinishDetail($0.sessionId) != nil"))
check("stopped / paused: final state pushed, then ended .default (not .immediate)",
      fin.contains("allSatisfy({ $0.endKind.isInterrupted })") && fin.contains("await activity.end(content, dismissalPolicy: .default)")
      && !fin.contains("dismissalPolicy: .immediate"))
check("a lingering final card is not wiped by a later finish",
      fin.contains("if endedLingering {"))
check("the push is dropped if the activity was replaced meanwhile",
      fin.contains("(self.currentActivity as? Activity<AgentActivityAttributes>)?.id == activity.id"))

// MARK: [4] session end
print("[4] session end")
check(".endOnly expiry leaves the run's finish pending, not skipped",
      bg.contains("self.finishPendingWithoutGrant = true")
      && bg.contains("guard backgroundTaskID != .invalid || finishPendingWithoutGrant else { return }"))
let endTask = between(bg, "let liveMessage = liveOutcome.isInterrupted ? \"\" : responseSummary", "// MARK: - Background Status Timer") ?? ""
check("the session releases its background task only AFTER the finish returned", {
    guard let f = endTask.range(of: "await KeepAlive.LiveActivity.finishActivity("),
          let e = endTask.range(of: "AppLifecycle.endBackgroundTask(bgTaskID)") else { return false }
    return f.lowerBound < e.lowerBound }())
check("an invalid task id is never ended", endTask.contains("if bgTaskID != .invalid {"))
// Seen in the simulator: the activity started under the draft id, the run
// failed before any push re-keyed it, and the finish showed "completed".
check("details are given under the draft id too (card may still be keyed by it)",
      bg.contains("let liveKeys = [sid, draftId ?? \"\"].filter { !$0.isEmpty }")
      && endTask.contains("lastMessages: liveMessages") && endTask.contains("outcomes: liveOutcomes"))
check("interrupted runs no longer end the activity outright", !endTask.contains("KeepAlive.LiveActivity.endActivity()"))

// MARK: [5] staleness, throttle, widget
print("[5] staleness, throttle, widget")
check("running states carry a staleDate, finished ones none",
      manager.contains("let stale: Date? = state.allCompleted ? nil : Date().addingTimeInterval(Self.staleWindow)"))
check("start, push, renew, restart and recovery all use it",
      manager.components(separatedBy: "liveContent(state)").count - 1 >= 5)
check("an unchanged state is re-pushed once staleRefreshAfter old",
      manager.contains("sinceLastPush < Self.staleRefreshAfter"))
check("a session's completion skips the throttle",
      manager.contains("forceNextPush = true") && manager.contains("let bypassRateLimit = bypassRateLimit || forceNextPush"))
check("Privacy Mode keeps the outcome glyph", manager.contains("Self.finishedIcon(snap.endKind)"))
check("the widget reads context.isStale and shows the notice",
      widget.contains("isStale: context.isStale") && widget.contains("if context.isStale, !context.state.allCompleted")
      && widget.contains("struct StaleNotice"))
check("finished rows and badges use the outcome, not a fixed green check",
      widget.contains("Image(systemName: session.endKind.symbolName)") && widget.contains("outcomeColor(session.endKind)")
      && widget.contains("context.state.sharedEndOutcome"))
for key in ["live_activity.outcome.completed", "live_activity.outcome.failed", "live_activity.outcome.stopped",
            "live_activity.outcome.paused", "live_activity.stale"] {
    let entry = between(catalog, "\"\(key)\" : {", "\n    },") ?? ""
    check("catalog: \(key) has en + zh-Hans", entry.contains("\"en\"") && entry.contains("\"zh-Hans\""))
}

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
