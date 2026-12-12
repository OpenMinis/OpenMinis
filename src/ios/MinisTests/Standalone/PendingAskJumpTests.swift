#!/usr/bin/env swift
// [FEAT-261030-09] The "questions waiting" button: where each tap goes
// (PendingAskJump, compiled as shipped from AIChatView/PendingAskJump.swift),
// then the wiring pinned in source: the card found by toolCallId as its own
// .assistantBlock item, its own cursor (the turn walk's lastJumpedUserId and
// scrollMode untouched), the placement, the vertical bar.
//
// Run: swift src/ios/MinisTests/Standalone/PendingAskJumpTests.swift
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
let jumpSrc = source("Views/Chat/AIChatView/PendingAskJump.swift")
guard let block = between(jumpSrc, "// BEGIN PendingAskJump", "// END PendingAskJump") else {
    print("❌ PendingAskJump block not found"); exit(1)
}

print("[1] the rules, run")
let harness = """
import Foundation
\(block)
typealias J = PendingAskJump
func c(_ id: String, _ p: Int) -> J.Card { .init(id: id, position: p) }
// three cards at items 10 (A, oldest), 40 (B), 80 (C, newest)
let cards = [c("A", 10), c("B", 40), c("C", 80)]
func tap(_ cards: [J.Card], top: Int, _ cur: J.Cursor?, sid: String = "S") -> (String, J.Cursor?) {
    guard let t = J.next(cards: cards, viewportTop: top, cursor: cur, sessionId: sid) else { return ("nil", nil) }
    return (t.id, .init(sessionId: sid, id: t.id, position: t.position))
}
func walk(_ cards: [J.Card], top: Int, taps: Int) -> String {
    var cur: J.Cursor? = nil; var out: [String] = []
    for _ in 0..<taps { let r = tap(cards, top: top, cur); out.append(r.0); cur = r.1 }
    return out.joined(separator: ",")
}
print("above.first=\\(tap(cards, top: 60, nil).0)")
print("aboveAtTop.first=\\(tap(cards, top: 100, nil).0)")
print("noneAbove.first=\\(tap(cards, top: 5, nil).0)")
print("between.first=\\(tap(cards, top: 30, nil).0)")
print("cardAtTop.first=\\(tap(cards, top: 40, nil).0)")
print("walk.fromBottom=\\(walk(cards, top: 100, taps: 5))")
print("walk.fromMiddle=\\(walk(cards, top: 60, taps: 4))")
print("walk.fromTop=\\(walk(cards, top: 0, taps: 4))")
// cursor on B, B answered: next goes on from B's place (A), not from the viewport
var cur = J.Cursor(sessionId: "S", id: "B", position: 40)
print("answered.next=\\(tap([c("A", 10), c("C", 80)], top: 100, cur).0)")
// cursor on A (oldest), A answered: wraps to the newest
cur = J.Cursor(sessionId: "S", id: "A", position: 10)
print("answeredOldest.next=\\(tap([c("B", 40), c("C", 80)], top: 0, cur).0)")
// all answered: nothing, and the cursor resets
print("allAnswered=\\(tap([], top: 0, cur).0)")
print("allAnswered.valid=\\(J.validCursor(cur, pendingIds: [], sessionId: "S") == nil)")
// a new ask D arrives (newest) while the cursor is on B: the cursor stays, the next tap is A
cur = J.Cursor(sessionId: "S", id: "B", position: 40)
print("newArrival.valid=\\(J.validCursor(cur, pendingIds: ["A", "B", "C", "D"], sessionId: "S")?.id ?? "nil")")
print("newArrival.next=\\(tap(cards + [c("D", 120)], top: 0, cur).0)")
print("newArrival.ordinal=\\(J.ordinal(of: "B", pendingIds: ["A", "B", "C", "D"]).map { "\\($0.index)/\\($0.count)" } ?? "nil")")
// ordinal follows answers: B answered -> no "k/N" for it; C is 2/2 once A..C minus B
print("ordinal.gone=\\(J.ordinal(of: "B", pendingIds: ["A", "C"]).map { "\\($0.index)/\\($0.count)" } ?? "nil")")
print("ordinal.after=\\(J.ordinal(of: "C", pendingIds: ["A", "C"]).map { "\\($0.index)/\\($0.count)" } ?? "nil")")
// another chat: the cursor does not apply (first-tap rules)
cur = J.Cursor(sessionId: "OTHER", id: "B", position: 40)
print("otherSession.next=\\(tap(cards, top: 100, cur, sid: "S").0)")
print("otherSession.valid=\\(J.validCursor(cur, pendingIds: ["A", "B"], sessionId: "S") == nil)")
// one card: every tap lands on it
print("single.walk=\\(walk([c("A", 10)], top: 50, taps: 3))")
// order comes from positions even if handed unsorted
print("unsorted.walk=\\(walk([c("C", 80), c("A", 10), c("B", 40)], top: 100, taps: 3))")
// [FIX-261030-19] the count and the jump use one lookup
let mA = UUID(), mB = UUID(), mC = UUID(), bA = UUID(), bB = UUID(), bC = UUID(), mU = UUID()
func shapes(_ withC: Bool) -> [J.MessageShape] {
    var out: [J.MessageShape] = [
        .init(id: mU, isAssistant: false, blocks: []),
        .init(id: mA, isAssistant: true, blocks: [(UUID(), nil), (bA, "tool-A")]),
        .init(id: mB, isAssistant: true, blocks: [(bB, "tool-B")]),
    ]
    if withC { out.append(.init(id: mC, isAssistant: true, blocks: [(bC, "tool-C")])) }
    return out
}
var rows: [J.ItemRef: Int] = [.message(mU): 0, .message(mA): 5, .block(message: mA, block: bA): 7,
                               .message(mB): 20, .block(message: mB, block: bB): 21, .message(mC): 40, .block(message: mC, block: bC): 41]
let pending3: [(id: String, toolCallId: String)] = [("A", "tool-A"), ("B", "tool-B"), ("C", "tool-C")]
// 3 pending, C's message missing (deleted / rolled back / not loaded): 2 counted, the walk never lands on C
var r = J.reachable(pending: pending3, messages: shapes(false), itemIndex: { rows[$0] })
print("orphan.cards=\\(r.cards.map { "\\($0.id)@\\($0.position)" }.joined(separator: ","))")
print("orphan.orphans=\\(r.orphans.map { "\\($0.id):\\($0.lookup == .noMessage ? "noMessage" : "noItem")" }.joined(separator: ","))")
print("orphan.count=\\(J.counted(pending: ["A", "B", "C"], reachable: r.cards.map(\\.id)).count)")
print("orphan.walk=\\(walk(r.cards, top: 100, taps: 5))")
// all three orphans: 0, the button hides
r = J.reachable(pending: pending3, messages: [.init(id: mU, isAssistant: false, blocks: [])], itemIndex: { rows[$0] })
print("allOrphans.count=\\(J.counted(pending: ["A", "B", "C"], reachable: r.cards.map(\\.id)).count)")
print("allOrphans.walk=\\(walk(r.cards, top: 0, taps: 1))")
// C's message loads later: the count comes back to 3
r = J.reachable(pending: pending3, messages: shapes(true), itemIndex: { rows[$0] })
print("loadedLater.count=\\(J.counted(pending: ["A", "B", "C"], reachable: r.cards.map(\\.id)).count)")
// a message with no row of its own: noItem, an orphan; the card row missing but the message there: its message's row
rows[.message(mB)] = nil; rows[.block(message: mB, block: bB)] = nil; rows[.block(message: mA, block: bA)] = nil
r = J.reachable(pending: pending3, messages: shapes(true), itemIndex: { rows[$0] })
print("noItem.orphans=\\(r.orphans.map { "\\($0.id):\\($0.lookup == .noItem ? "noItem" : "noMessage")" }.joined(separator: ","))")
print("fallback=\\(r.cards.filter { r.fallbacks.contains($0.id) }.map { "\\($0.id)@\\($0.position)" }.joined(separator: ","))")
// a user message with the same id string in its parts never counts (assistant only)
print("userIgnored=\\(J.locate(toolCallId: "tool-A", messages: [.init(id: mU, isAssistant: false, blocks: [(bA, "tool-A")])], itemIndex: { _ in 0 }) == .noMessage)")
// not loaded yet: nothing shown (no 0 -> N flash); the list keeps the last value while loading
print("notLoaded.first=\\(J.counted(pending: ["A", "B"], reachable: nil).count)")
var store: [String]? = nil
var shown: [Int] = []
for step in ["ready:A,B", "loading", "loading", "ready:A,B"] {
    if step.hasPrefix("ready:") { store = String(step.dropFirst(6)).split(separator: ",").map(String.init) }
    shown.append(J.counted(pending: ["A", "B"], reachable: store).count)
}
print("notLoaded.steps=\\(shown.map(String.init).joined(separator: ","))")
// answered while the last check is older: drops at once; a new ask waits for its card
print("answeredDrops=\\(J.counted(pending: ["B"], reachable: ["A", "B"]).joined())")
print("newWaits=\\(J.counted(pending: ["A", "B", "N"], reachable: ["A", "B"]).joined())")
// a multi-question ask is one ask, one card
print("multiQuestion=\\(J.counted(pending: ["A"], reachable: ["A"]).count)")
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("askjump-\(getpid())")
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
func is_(_ label: String, _ k: String, _ want: String) {
    check(label, o[k] == want, "got \(o[k] ?? "<missing>") want \(want)")
}
is_("first tap: the nearest card above the viewport", "above.first", "B")
is_("first tap at the bottom: the newest card (nearest above)", "aboveAtTop.first", "C")
is_("first tap with none above: the nearest one below", "noneAbove.first", "A")
is_("first tap between two cards: the one above", "between.first", "A")
is_("a card right at the viewport's top is not 'above': the one before it", "cardAtTop.first", "A")
is_("further taps: each earlier one, then wrap from the oldest to the newest", "walk.fromBottom", "C,B,A,C,B")
is_("…from the middle", "walk.fromMiddle", "B,A,C,B")
is_("…from the very top (none above: nearest below first)", "walk.fromTop", "A,C,B,A")
is_("the card on the cursor answered: on from its place", "answered.next", "A")
is_("the oldest card answered while on it: wrap to the newest", "answeredOldest.next", "C")
is_("all answered: nothing to jump to", "allAnswered", "nil")
is_("…and the cursor resets", "allAnswered.valid", "true")
is_("a new ask arriving keeps the cursor", "newArrival.valid", "B")
is_("…the next tap still goes to the earlier card", "newArrival.next", "A")
is_("…and the position shows 2/4", "newArrival.ordinal", "2/4")
is_("an answered card has no k/N", "ordinal.gone", "nil")
is_("…the others renumber", "ordinal.after", "2/2")
is_("another chat's cursor is ignored", "otherSession.next", "C")
is_("…and not valid here (switching chats resets it)", "otherSession.valid", "true")
is_("one card: every tap lands on it", "single.walk", "A,A,A")
is_("cards handed out of order are walked by position", "unsorted.walk", "C,B,A")
print("[1b] count = reachable cards (FIX-261030-19)")
is_("3 pending, 1 with no message: 2 cards found", "orphan.cards", "A@7,B@21")
is_("…the third is an orphan (no assistant message carries it)", "orphan.orphans", "C:noMessage")
is_("…the button says 2", "orphan.count", "2")
is_("…and taps walk between those 2, never onto the orphan", "orphan.walk", "B,A,B,A,B")
is_("all orphans: 0, the button is hidden", "allOrphans.count", "0")
is_("…and a tap has nowhere to go", "allOrphans.walk", "nil")
is_("the orphan's message loads later: back to 3", "loadedLater.count", "3")
is_("a message with no row in the list: an orphan (noItem)", "noItem.orphans", "B:noItem")
is_("the card's row missing but its message there: the message's row stands in", "fallback", "A@5")
is_("only assistant messages carry a card", "userIgnored", "true")
is_("chat not loaded yet: nothing shown, not a 0", "notLoaded.first", "0")
is_("loading after a check keeps the last count (no 2 -> 0 -> 2)", "notLoaded.steps", "2,2,2,2")
is_("an answer drops out at once, before the next check", "answeredDrops", "B")
is_("a new ask counts only once its card is found", "newWaits", "AB")
is_("a multi-question ask is one", "multiQuestion", "1")

print("[2] wiring")
let ext = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+PendingAsk.swift")
let bindings = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Bindings.swift")
let scroll = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Scroll.swift")
let chat = source("Views/Chat/AIChatView/AIChatView.swift")
let bar = source("Views/Chat/AIChatView/Toolbar/ChatVerticalBarItems.swift")
let planner = source("Agent/MessageList/ToolFoldPlanner.swift")
check("the card is found by the ask's toolCallId, as its own assistantBlock row (pure lookup)",
      jumpSrc.contains("m.isAssistant && m.blocks.contains { $0.toolUseId == toolCallId }")
      && jumpSrc.contains("itemIndex(.block(message: message.id, block: block.id))")
      && ext.contains("if case .assistantBlock(let mid, let bid) = item { index[.block(message: mid, block: bid)] = i }"))
check("[FIX-261030-19] the count and the jump come from the same function",
      ext.components(separatedBy: "PendingAskJump.reachable(").count - 1 == 1
      && ext.contains("guard let found = pendingAskCards(sessionId: sessionId) else {")
      && ext.contains("PendingAskReachability.shared.set(found.cards.sorted")
      && jumpSrc.contains("PendingAskJump.counted(pending: PendingAskSource.pending(inSession: sessionId).map(\\.requestId),\n                               reachable: sessionId.flatMap { reachability.reachable[$0] })"))
check("…the vertical-bar item uses the same count", jumpSrc.contains("let count = PendingAskJump.counted(pending:"))
check("not ready (no list, loading, another chat): no new value, the last one stays",
      ext.contains("vm.sessionId == sessionId, !vm.isLoadingSession else { return nil }"))
check("re-checked on asks, messages and load-state changes",
      bindings.contains("UserAskCenter.shared.$asks\n                .sink { [weak self] _ in self?.schedulePendingAskReachability() }")
      && bindings.contains("vm.$messages\n                .sink { [weak self] _ in self?.schedulePendingAskReachability() }")
      && bindings.contains("vm.$isLoadingSession\n                .sink { [weak self] _ in self?.schedulePendingAskReachability() }"))
check("orphans logged with [ScrollDiag][pendingAsk][ORPHAN], requestId 8 and toolCallId 16",
      ext.contains("[ScrollDiag][pendingAsk][ORPHAN] req=\\(orphan.id.prefix(8)) tool=\\((toolCallIds[orphan.id] ?? \"\").prefix(16))"))
let badgeStore = source("Shared/SessionBadgeStore.swift")
let bannerCenter = source("Views/ContentView/UserAskBanner/UserAskBannerCenter.swift")
check("the sidebar badge and the banner keep counting every pending ask (on purpose)",
      badgeStore.contains(".filter { $0.state == .pending && !$0.isExpired(at: now) }")
      && !badgeStore.contains("PendingAskReachability") && !bannerCenter.contains("PendingAskReachability")
      && jumpSrc.contains("This is the button's count only. The sidebar badge (UserAskPendingIndex)"))
check("…which holds because a user_ask block is never folded",
      planner.contains("case .info, .delegateTool, .userAskTool:  // [T-user-ask] never folded"))
check("card row not in the list: its message's row, logged; no message / no row: an ORPHAN, logged",
      ext.contains("card row not in the list - its message's row") && ext.contains("no assistant message carries it")
      && ext.contains("message has no row in the list"))
let extCode = ext.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
check("a browse action: leaves auto-scroll like a drag, never turns it on; the turn walk's lastJumpedUserId untouched",
      extCode.contains("if scrollMode == .autoScrolling { scrollMode = .userBrowsing }")
      && !extCode.replacingOccurrences(of: "== .autoScrolling", with: "").contains("= .autoScrolling")
      && !extCode.contains("lastJumpedUserId"))
check("scrollToPreviousUserTurn is not changed for it", !scroll.contains("pendingAsk"))
check("the pending source is UserAskCenter.asks (badge and banner's source), pending and not expired",
      jumpSrc.contains("$0.sessionId == sessionId && $0.state == .pending && !$0.isExpired(at: now)"))
check("the list listens for the button by session", bindings.contains("guard let sid = note.userInfo?[\"sessionId\"] as? String, sid == self?.vm?.sessionId else { return }"))
check("moves on the list's own scrollToItem path, then lands again once the far card is measured",
      ext.contains("cv.scrollToItem(at: ip, at: .top, animated: animated)")
      && ext.contains("cv.scrollToItem(at: ip, at: .top, animated: false)\n                cv.layoutIfNeeded()"))
check("the card lands below the button, not under it", ext.contains("static let pendingAskLandingGap: CGFloat = 48")
      && ext.contains("attrs.frame.minY - cv.adjustedContentInset.top - Self.pendingAskLandingGap"))
check("placed in the scroll buttons' column, on the capsule's row, protected from the read-replies capsule",
      jumpSrc.contains(".padding(.top, capsuleShown ? 6 : bannersHeight + 6)")
      && jumpSrc.contains(".frame(maxWidth: maxContentWidth ?? .infinity, alignment: .trailing)")
      && jumpSrc.contains(".capsuleProtectedFrame(\"pendingAskButton\")"))
check("mounted with the top banners, not in the vertical bar", chat.contains("if !chatUsesVerticalBar {\n                        PendingAskJumpSlot("))
check("in the vertical bar: a bar item", bar.contains("PendingAskBarItem(sessionId: key.sessionId)"))
check("VoiceOver: count as label, position as value", jumpSrc.contains("AppLocalized(\"%lld questions waiting\")")
      && jumpSrc.contains("AppLocalized(\"%lld of %lld\")"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
