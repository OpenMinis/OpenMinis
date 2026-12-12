#!/usr/bin/env swift
// [T-bka-continued-card-status] The iOS 26 continued-processing card (the
// system banner shown while a run holds the app in the background) says what
// the run is doing, like the Live Activity: "Thinking deeply…", "Replying…",
// or the tool and its title, with the session count when several run. Task
// Status Privacy keeps the old content-free text.
//
//   [1] subtitle rules (ContinuedCardStatus compiled standalone)
//   [2] source guards: privacy branch, newest active session, thinking is
//       reported to the tracker, Always On names it, strings localized
//
// Run: swift ContinuedCardStatusTests.swift   (needs swiftc)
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

let bka = source("Agent/Background/BackgroundKeepAliveManager.swift")
guard let block = between(bka, "// BEGIN ContinuedCardStatus", "// END ContinuedCardStatus") else {
    print("❌ ContinuedCardStatus block not found"); exit(1)
}

print("[1] subtitle rules")
let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ l: String, _ c: Bool) { print(c ? "  ✅ \\(l)" : "  ❌ \\(l)"); if !c { fails += 1 } }
// Fake localization: mark every lookup so the test sees which key was used.
let L: (String) -> String = { "<\\($0)>" }
func T(_ n: String, _ s: String) -> String { ContinuedCardStatus.text(toolName: n, toolStatus: s, localize: L) }
CHECK("no tool yet: Working...", T("", "") == "<Working...>")
CHECK("thinking", T("thinking", "") == "<Thinking>")
CHECK("reply: the 'streaming' token never shows", T("text", "streaming") == "<Responding>")
CHECK("known tool + title", T("shell_execute", "Build the project") == "<Shell> · Build the project")
CHECK("known tool, no title", T("browser_use", "") == "<Browser>")
CHECK("unknown tool: Working + title", T("web_search", "Apple Q4 results") == "<Working> · Apple Q4 results")
CHECK("unknown tool, no title: Working", T("web_search", " ") == "<Working>")
CHECK("multi-line title is one line", T("file_edit", "a\\nb") == "<Edit File> · a b")
let long = String(repeating: "x", count: 100)
CHECK("long title cut with an ellipsis", T("file_read", long) == "<Read File> · " + String(repeating: "x", count: 60) + "…")
CHECK("one session: status alone", ContinuedCardStatus.subtitle(status: "S", sessionCount: 1, localize: L) == "S")
CHECK("several sessions: count prefix", ContinuedCardStatus.subtitle(status: "S", sessionCount: 3, localize: { $0 }) == "3 sessions · S")
// [T-bka-continued-card-title] title
func TT(_ t: String, _ started: Bool) -> String { ContinuedCardStatus.title(sessionTitle: t, started: started, assistantName: "Ada", localize: { $0 }) }
CHECK("before the first tool/reply: assistant name", TT("Trip plan", false) == "Ada is Processing…")
CHECK("started + titled: conversation title", TT("Trip plan", true) == "Trip plan")
CHECK("started, untitled: assistant name", TT(" ", true) == "Ada is Processing…")
CHECK("started, 'New Chat': assistant name", TT("New Chat", true) == "Ada is Processing…")
CHECK("usable title drops blank / New Chat", ContinuedCardStatus.usableTitle(" ", localize: { $0 }) == nil
      && ContinuedCardStatus.usableTitle("New Chat", localize: { $0 }) == nil
      && ContinuedCardStatus.usableTitle("a\\nb", localize: { $0 }) == "a b")
CHECK("finished: completed glyph", ContinuedCardStatus.finishedTitle("Trip", outcome: "completed") == "✅ Trip")
CHECK("finished: failed / stopped / paused glyphs",
      ContinuedCardStatus.finishedTitle("T", outcome: "failed") == "❌ T"
      && ContinuedCardStatus.finishedTitle("T", outcome: "stopped") == "⏹️ T"
      && ContinuedCardStatus.finishedTitle("T", outcome: "paused") == "⏸️ T")
// rotation
func C(_ id: String, _ sub: String) -> ContinuedCard { ContinuedCard(sessionId: id, title: id, subtitle: sub) }
var r = ContinuedCardRotator()
let t0 = Date(timeIntervalSince1970: 1000)
CHECK("first card shown at once", r.next(cards: [C("a", "1"), C("b", "1")], now: t0)?.sessionId == "a")
CHECK("held under 3s even though b is new", r.next(cards: [C("a", "2"), C("b", "1")], now: t0 + 2.9)?.subtitle == "1")
CHECK("after 3s: next changed session (b)", r.next(cards: [C("a", "2"), C("b", "1")], now: t0 + 3)?.sessionId == "b")
CHECK("b held under 3s", r.next(cards: [C("a", "3"), C("b", "2")], now: t0 + 5)?.subtitle == "1")
CHECK("then a with its newest text", r.next(cards: [C("a", "3"), C("b", "2")], now: t0 + 6) == C("a", "3"))
CHECK("then b's change", r.next(cards: [C("a", "3"), C("b", "2")], now: t0 + 9) == C("b", "2"))
CHECK("nothing changed: card stays", r.next(cards: [C("a", "3"), C("b", "2")], now: t0 + 20) == C("b", "2"))
CHECK("only the shown one changed: it updates", r.next(cards: [C("a", "3"), C("b", "4")], now: t0 + 21) == C("b", "4"))
CHECK("shown session ended: switch at once", r.next(cards: [C("a", "3")], now: t0 + 21.5)?.sessionId == "a")
var one = ContinuedCardRotator()
_ = one.next(cards: [C("a", "1")], now: t0)
CHECK("one session: updates spaced 3s", one.next(cards: [C("a", "2")], now: t0 + 1)?.subtitle == "1"
      && one.next(cards: [C("a", "2")], now: t0 + 3)?.subtitle == "2")
CHECK("no cards: nil", one.next(cards: [], now: t0 + 4) == nil)
exit(fails == 0 ? 0 : 1)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("card-status-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("status block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("status checks all pass", status == 0 && !out.contains("❌"))
}

print("[2] source guards")
let card = between(bka, "private func continuedCardText(", "var continuedTaskRunning") ?? ""
check("privacy keeps the content-free copy", card.contains("if liveActivityPrivacyMode {")
      && card.contains("AppLocalized(\"1 session running, please don't stop\")"))
check("title names the assistant (soul name)", card.contains("AgentLiveActivityManager.currentSoulName()")
      && card.contains("AppLocalized(\"%@ is Processing…\")") && !card.contains("Minis is Processing"))
check("every running session takes a turn via the rotator",
      card.contains("tracker.activeSessions.sorted()") && card.contains("continuedCardRotator.next("))
check("submit and every tick use the same text",
      bka.components(separatedBy: "let card = continuedCardText()").count - 1 >= 2)
check("the card is pushed only when it changes", bka.contains("!= continuedLastCard else { return }"))
check("an ended run keeps its result on the card, not the Processing fallback",
      card.contains("if tracker.activeSessions.isEmpty, let last = finished.values.max(by: { $0.at < $1.at }) {"))
check("the result is pushed before the task completes",
      (between(bka, "func finishContinuedTask(", "task.setTaskCompleted(success: success)") ?? "").contains("if !continuedFinished.isEmpty { refreshContinuedCard(task) }"))
check("the run's end reports its result to the card",
      source("Agent/Chat/AIChatViewModel+BackgroundTask.swift").contains("KeepAlive.continuedSessionEnded("))
let tracker = source("Agent/Chat/ChatLifecycleSupport.swift")
check("a tool or the reply (not thinking) marks the run started",
      tracker.contains("if !toolName.isEmpty, toolName != \"thinking\" {\n            info.hasStarted = true"))
check("a fallback title reaches the tracker too",
      source("Agent/Chat/AIChatViewModel+TitleGeneration.swift").contains("SessionActivityTracker.shared.updateSessionTitle(sessionId, title: fallback)"))
let bkaLA = between(bka, "private func buildSessionSnapshots()", "let waiting =") ?? ""
check("the Live Activity uses the same status line",
      bkaLA.contains("let statusText = ContinuedCardStatus.text(toolName: toolName, toolStatus: toolStatus,"))
check("Live Activity tool names come from the same table",
      source("Agent/Background/AgentLiveActivityManager.swift").contains("ContinuedCardStatus.toolLabel(toolName)"))
let sse = source("Agent/Chat/AIChatViewModel+SSEStream.swift")
check("a new thinking block reports 'thinking' to the tracker",
      (between(sse, "AssistantBlock(kind: .thinking, content: \"\")", "currentThinkingBlockIdx = idx") ?? "")
        .contains("updateToolInfo(sessionId: sid, toolName: \"thinking\", toolStatus: \"\")"))
let overlay = source("Views/Chat/AlwaysOnOverlay.swift")
check("Always On uses the Live Activity words", overlay.contains("if s.toolName == \"thinking\" { return AppLocalized(\"Thinking\") }")
      && overlay.contains("if s.toolName == \"text\" { return AppLocalized(\"Responding\") }"))
let catalog = source("Localizable.xcstrings")
for key in ["Thinking", "Responding", "Working", "Working...", "Shell", "Read File", "Write File", "Edit File", "Read Image",
            "Browser", "Memory", "Code", "%lld sessions · %@", "%@ is Processing…"] {
    guard let entry = between(catalog, "\"\(key)\" : {", "\n    },") else { check("localized: \(key)", false); continue }
    check("localized zh-Hans + zh-Hant: \(key)", entry.contains("\"zh-Hans\"") && entry.contains("\"zh-Hant\""))
}

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
