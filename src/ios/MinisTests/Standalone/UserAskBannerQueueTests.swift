#!/usr/bin/env swift
// [FEAT-261030-08] The in-app ask banner's rules (UserAskBannerQueue), run
// as shipped: the block is extracted from
// Views/ContentView/UserAskBanner/UserAskBannerQueue.swift and compiled with
// a harness that plays each scenario; then the wiring is pinned in source
// (answers through UserAskCenter.answerAction, the notification's own path).
//
// Run: swift src/ios/MinisTests/Standalone/UserAskBannerQueueTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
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
let queueSrc = source("Views/ContentView/UserAskBanner/UserAskBannerQueue.swift")
guard let block = between(queueSrc, "// BEGIN UserAskBannerQueue", "// END UserAskBannerQueue") else {
    print("❌ UserAskBannerQueue block not found"); exit(1)
}

print("[1] the state machine, run")
let harness = """
import Foundation
\(block)
typealias Q = UserAskBannerQueue
func it(_ r: String, _ s: String = "S1", q: Int = 0, at: Double = 0, target: String? = nil) -> Q.Item {
    .init(requestId: r, sessionId: s, targetSessionId: target ?? s, questionIndex: q, arrivedAt: at)
}
func show(_ q: Q) -> String {
    let ph: String
    switch q.phase {
    case .idle: ph = "idle"
    case .showing(let d): ph = "showing@\\(d)"
    case .expanded(let r): ph = "expanded(\\(r))"
    }
    return "\\(q.current.map { "\\($0.requestId)q\\($0.questionIndex)" } ?? "-")|\\(ph)|+\\(q.waitingCount)|queue=\\(q.queue.map(\\.requestId).joined(separator: ","))"
}
func p(_ k: String, _ q: Q) { print("\\(k)=\\(show(q))") }
var q = Q()
// 1 basic: arrives -> shown with 5 s; 5 s later it ends and is not bannered again
q.handle(.asks([it("A", at: 1)]), now: 10); p("basic.shown", q)
q.handle(.tick, now: 14.9); p("basic.at4.9", q)
q.handle(.tick, now: 15); p("basic.at5", q)
q.handle(.asks([it("A", at: 1)]), now: 20); p("basic.notAgain", q)
// 2 A expanded (the user is choosing), B arrives: A untouched, B queued
q = Q(); q.handle(.asks([it("A", at: 1)]), now: 10); q.handle(.expand, now: 11)
q.handle(.asks([it("A", at: 1), it("B", "S2", at: 2)]), now: 12); p("opA.Barrives", q)
// 3 A being typed in (keyboard up), B then C arrive: A unchanged, +2
q.handle(.context(.init(keyboardUp: true)), now: 12.5)
q.handle(.asks([it("A", at: 1), it("B", "S2", at: 2), it("C", "S3", at: 3)]), now: 13); p("typingA.BC", q)
// 4 A answered (resolved): gap 0.3 s, then B; C still queued
q.handle(.context(.init(keyboardUp: false)), now: 14)
q.handle(.asks([it("B", "S2", at: 2), it("C", "S3", at: 3)]), now: 14); p("Aended.gap", q)
q.handle(.tick, now: 14.3); p("Aended.B", q)
// 5 B times out while queued: A ends -> straight to C
q = Q(); q.handle(.asks([it("A", at: 1), it("B", "S2", at: 2), it("C", "S3", at: 3)]), now: 10)
q.handle(.asks([it("A", at: 1), it("C", "S3", at: 3)]), now: 11)  // B resolved elsewhere
q.handle(.swipe, now: 12); q.handle(.tick, now: 12.3); p("Bgone.C", q)
// 6 5 s auto-hide of A: B comes up, A never again
q = Q(); q.handle(.asks([it("A", at: 1), it("B", "S2", at: 2)]), now: 10)
q.handle(.tick, now: 15); q.handle(.tick, now: 15.3); p("autoA.B", q)
q.handle(.tick, now: 20.3); q.handle(.tick, now: 20.6); p("autoB.none", q)
q.handle(.asks([it("A", at: 1), it("B", "S2", at: 2)]), now: 21); p("autoAgain.none", q)
// 7 expand pauses the 5 s, collapse resumes with what was left
q = Q(); q.handle(.asks([it("A", at: 1)]), now: 10); q.handle(.expand, now: 12)
q.handle(.tick, now: 100); p("expanded.paused", q)
q.handle(.collapse, now: 100); p("collapsed.resumed", q)
q.handle(.tick, now: 102.9); p("collapsed.at2.9", q); q.handle(.tick, now: 103); p("collapsed.at3", q)
// 7b collapse with almost nothing left: at least 1 s
q = Q(); q.handle(.asks([it("A", at: 1)]), now: 10); q.handle(.expand, now: 14.9); q.handle(.collapse, now: 50); p("collapse.min", q)
// 8 multi-question: q1 answered -> q2 in place, not queued, own 5 s, stays expanded
q = Q(); q.handle(.asks([it("A", at: 1), it("B", "S2", at: 2)]), now: 10); q.handle(.expand, now: 11)
q.handle(.asks([it("A", q: 1, at: 1), it("B", "S2", at: 2)]), now: 12); p("multi.expanded", q)
q = Q(); q.handle(.asks([it("A", at: 1)]), now: 10)
q.handle(.asks([it("A", q: 1, at: 1)]), now: 13); p("multi.showing", q)
// 9 same session, several asks: FIFO by arrival, not by list order
q = Q(); q.handle(.asks([it("Z", at: 3), it("Y", at: 2), it("X", at: 1)]), now: 10); p("fifo", q)
// 10 viewing: the chat on screen is not bannered; entering it takes the banner down
q = Q(); q.handle(.context(.init(viewing: ["S1"])), now: 9); q.handle(.asks([it("A", at: 1)]), now: 10); p("viewing.none", q)
q = Q(); q.handle(.asks([it("A", at: 1), it("B", "S2", at: 2)]), now: 10)
q.handle(.context(.init(viewing: ["S1"])), now: 11); p("enter.down", q); q.handle(.tick, now: 11.3); p("enter.next", q)
// 11 sub agent: bannered, tap goes to the parent; viewing the parent counts
q = Q(); q.handle(.asks([it("K", "CHILD", at: 1, target: "PARENT")]), now: 10); p("sub.shown", q)
print("sub.target=\\(q.current?.targetSessionId ?? "-")")
q.handle(.context(.init(viewing: ["PARENT"])), now: 11); p("sub.parentViewed", q)
// 12 keyboard up: nothing new; down: the waiting one comes up
q = Q(); q.handle(.context(.init(keyboardUp: true)), now: 9); q.handle(.asks([it("A", at: 1)]), now: 10); p("kb.up", q)
q.handle(.context(.init(keyboardUp: false)), now: 11); p("kb.down", q)
// 13 background: banner gone, nothing comes back on the return (notified)
q = Q(); q.handle(.asks([it("A", at: 1), it("B", "S2", at: 2)]), now: 10)
q.handle(.context(.init(background: true)), now: 11); p("bg", q)
q.handle(.context(.init()), now: 20); q.handle(.asks([it("A", at: 1), it("B", "S2", at: 2)]), now: 20); p("bg.back", q)
// 14 resolved elsewhere while shown (chat answer, timeout, stop, new message): down at once
q = Q(); q.handle(.asks([it("A", at: 1)]), now: 10); q.handle(.expand, now: 11); q.handle(.asks([]), now: 12); p("resolved.down", q)
// 15 a new arrival during the gap waits for the gap
q = Q(); q.handle(.asks([it("A", at: 1)]), now: 10); q.handle(.swipe, now: 11)
q.handle(.asks([it("A", at: 1), it("B", "S2", at: 2)]), now: 11.1); p("gap.wait", q); q.handle(.tick, now: 11.3); p("gap.done", q)
// 16 nextWake: the deadline, or the gap
q = Q(); q.handle(.asks([it("A", at: 1), it("B", "S2", at: 2)]), now: 10); print("wake.deadline=\\(q.nextWake ?? -1)")
q.handle(.swipe, now: 11); print("wake.gap=\\(q.nextWake ?? -1)")
q.handle(.expand, now: 11.5); print("wake.idleExpand=\\(show(q))")
// 17 shouldBanner
let c0 = Q.Context()
print("should.plain=\\(Q.shouldBanner(it("A"), context: c0))")
print("should.kb=\\(Q.shouldBanner(it("A"), context: .init(keyboardUp: true)))")
print("should.bg=\\(Q.shouldBanner(it("A"), context: .init(background: true)))")
print("should.viewing=\\(Q.shouldBanner(it("A"), context: .init(viewing: ["S1"])))")
print("should.otherViewing=\\(Q.shouldBanner(it("A"), context: .init(viewing: ["S9"])))")
// 18 done forgets resolved asks
q = Q(); q.handle(.asks([it("A", at: 1)]), now: 10); q.handle(.swipe, now: 11); q.handle(.asks([]), now: 12)
print("done.forgotten=\\(q.done.isEmpty)")
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("askbanner-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! harness.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-o", exe, file.path])
check("the shipped block compiles", cc == 0, ccOut)
if cc != 0 { exit(1) }
var o: [String: String] = [:]
for line in run(exe, []).1.split(separator: "\n") {
    let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
    if parts.count == 2 { o[parts[0]] = parts[1] }
}
func r(_ k: String) -> String { o[k] ?? "<missing>" }
func is_(_ label: String, _ k: String, _ want: String) { check(label, r(k) == want, "got \(r(k)) want \(want)") }

is_("an ask arrives: bannered for 5 s", "basic.shown", "Aq0|showing@15.0|+0|queue=")
is_("…still up at 4.9 s", "basic.at4.9", "Aq0|showing@15.0|+0|queue=")
is_("…gone at 5 s", "basic.at5", "-|idle|+0|queue=")
is_("…and never bannered again while it keeps waiting", "basic.notAgain", "-|idle|+0|queue=")
is_("A: being operated (expanded), B arrives -> A unchanged, B queued, +1", "opA.Barrives", "Aq0|expanded(4.0)|+1|queue=B")
is_("A: typing (keyboard up), B and C arrive -> A unchanged and expanded, +2", "typingA.BC", "Aq0|expanded(4.0)|+2|queue=B,C")
is_("A ends: nothing for 0.3 s", "Aended.gap", "-|idle|+2|queue=B,C")
is_("…then B comes up, C still queued", "Aended.B", "Bq0|showing@19.3|+1|queue=C")
is_("B resolved while queued: after A, straight to C", "Bgone.C", "Cq0|showing@17.3|+0|queue=")
is_("A hides by itself at 5 s: B comes up", "autoA.B", "Bq0|showing@20.3|+0|queue=")
is_("…B hides too, nothing left", "autoB.none", "-|idle|+0|queue=")
is_("…A (still waiting) is not bannered a second time", "autoAgain.none", "-|idle|+0|queue=")
is_("expanded: the countdown is paused (3 s left, even 88 s later)", "expanded.paused", "Aq0|expanded(3.0)|+0|queue=")
is_("collapsed: it resumes with the 3 s left", "collapsed.resumed", "Aq0|showing@103.0|+0|queue=")
is_("…still up at 2.9 s", "collapsed.at2.9", "Aq0|showing@103.0|+0|queue=")
is_("…gone at 3 s", "collapsed.at3", "-|idle|+0|queue=")
is_("collapsed with ~0 s left: at least 1 s more", "collapse.min", "Aq0|showing@51.0|+0|queue=")
is_("multi-question: q1 answered -> q2 in place, still expanded, not queued", "multi.expanded", "Aq1|expanded(4.0)|+1|queue=B")
is_("multi-question while showing: q2 gets its own 5 s", "multi.showing", "Aq1|showing@18.0|+0|queue=")
is_("several asks in one session: first come, first served", "fifo", "Xq0|showing@15.0|+2|queue=Y,Z")
is_("the chat on screen: its ask is not bannered", "viewing.none", "-|idle|+0|queue=")
is_("opening the chat the banner is for: down at once", "enter.down", "-|idle|+1|queue=B")
is_("…then the next one after the gap", "enter.next", "Bq0|showing@16.3|+0|queue=")
is_("a sub agent's ask is bannered", "sub.shown", "Kq0|showing@15.0|+0|queue=")
is_("…its tap goes to the parent", "sub.target", "PARENT")
is_("…and viewing the parent takes it down", "sub.parentViewed", "-|idle|+0|queue=")
is_("keyboard up: nothing new comes up", "kb.up", "-|idle|+1|queue=A")
is_("keyboard down: the waiting ask comes up", "kb.down", "Aq0|showing@16.0|+0|queue=")
is_("background: the banner and the queue go (the notification takes over)", "bg", "-|idle|+0|queue=")
is_("back in front: nothing notified comes back as a banner", "bg.back", "-|idle|+0|queue=")
is_("resolved elsewhere while expanded: down at once", "resolved.down", "-|idle|+0|queue=")
is_("an arrival during the gap waits for it", "gap.wait", "-|idle|+1|queue=B")
is_("…and comes up when it is over", "gap.done", "Bq0|showing@16.3|+0|queue=")
is_("next wake: the deadline", "wake.deadline", "15.0")
is_("next wake: the end of the gap", "wake.gap", "11.3")
is_("past the gap any event brings the next one up (and the expand is not applied to it)", "wake.idleExpand", "Bq0|showing@16.5|+0|queue=")
is_("shouldBanner: another chat on screen or the list", "should.plain", "true")
is_("shouldBanner: not with the keyboard up", "should.kb", "false")
is_("shouldBanner: not in the background", "should.bg", "false")
is_("shouldBanner: not for the chat on screen", "should.viewing", "false")
is_("shouldBanner: yes while another chat is on screen", "should.otherViewing", "true")
is_("resolved asks are forgotten (the set does not grow)", "done.forgotten", "true")

print("[2] wiring")
let center = source("Agent/Chat/UserAskCenter.swift")
let bc = source("Views/ContentView/UserAskBanner/UserAskBannerCenter.swift")
let view = source("Views/ContentView/UserAskBanner/UserAskBannerView.swift")
let content = source("Views/ContentView/ContentView.swift")
check("the notification and the banner answer through one function",
      center.contains("return answerAction(requestId: requestId, questionIndex: info[\"userAskQuestionIndex\"] as? Int ?? 0,")
      && bc.contains("UserAskCenter.shared.answerAction(requestId: item.requestId, questionIndex: item.questionIndex,"))
check("a swipe on a notification still only puts it away", center.contains("if action == UNNotificationDismissActionIdentifier { return .handled }  // swiped away: keep waiting"))
check("answering an ask already resolved or on another question is ignored there (first come, first served)",
      center.contains("guard ask.state == .pending, !ask.isExpired(at: Date()) else {")
      && center.contains("guard index == UserAskNotificationPlan.notifiedIndex(ask) else {"))
check("the banner follows UserAskCenter.asks (the badge's source)", bc.contains("UserAskCenter.shared.$asks"))
check("one light haptic, no sound", bc.contains("UIImpactFeedbackGenerator(style: .light).impactOccurred()") && !bc.contains("AudioServices"))
check("the panel offers the notification's own actions", view.contains("UserAskNotificationPlan.dynamicCategory(for: ask, index: item.questionIndex,")
      && view.contains("UserAskNotificationPlan.actionAllow") && view.contains("UserAskNotificationPlan.actionCancel"))
check("one view identity per ask: +N or the next question never resets what is typed", view.contains(".id(item.requestId)"))
check("+N is an overlay (no layout jump)", view.contains(".overlay(alignment: .topTrailing) {\n            if waiting > 0 {"))
check("mounted last over the top overlays; the other banners step aside",
      content.contains(".overlay(alignment: .top) { UserAskBannerYield { NetworkAlertBanner() } }")
      && content.contains(".overlay(alignment: .top) { UserAskBannerHost() }")
      && content.contains("UserAskBannerYield {\n                        ForceSyncToastBanner(text: toast)"))
check("iPhone Duo by the vertical-bar trait, not the model", view.contains("VerticalBarProbe(usesVerticalBar: $usesVerticalBar)") && !view.contains("Duo\")"))
check("the debug ask is never saved", center.contains("guard !ephemeral.contains(r.ask.requestId) else { return }"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
