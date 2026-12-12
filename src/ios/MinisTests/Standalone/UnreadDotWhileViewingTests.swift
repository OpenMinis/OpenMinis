#!/usr/bin/env swift
// [T-unread-dot-while-viewing]
//
// User report 2026-10-14: when a conversation's task finishes, its row in the
// session list gets the red unread dot even when that conversation is the one
// open on screen - the user has already seen it, so the dot is noise.
//
// The only gate was `AIChatViewModel.activeSessionId == sid`, an id
// comparison that misses whenever the global holds a different spelling of the
// same open chat. Concretely, on the split (iPad / Mac) path, tapping the row
// of a session that started as a new chat redirects the selection back to the
// draft id, so activeSessionId becomes "__new__…" while the vm's sessionId is
// the real id - and the finish badged the chat being looked at.
//
// This compiles the shipping UnreadBadgePolicy block and checks the wiring.
//
// Run: swift UnreadDotWhileViewingTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let bg = read("Agent/Chat/AIChatViewModel+BackgroundTask.swift")
let view = read("Views/Chat/AIChatView/AIChatView.swift")
let vmFile = read("Agent/Chat/AIChatViewModel.swift")

guard let b = bg.range(of: "// BEGIN UnreadBadgePolicy\n"),
      let e = bg.range(of: "// END UnreadBadgePolicy", range: b.upperBound..<bg.endIndex) else {
    print("❌ BEGIN/END UnreadBadgePolicy block not found in AIChatViewModel+BackgroundTask.swift")
    exit(1)
}
let policy = String(bg[b.upperBound..<e.lowerBound])

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
typealias P = UnreadBadgePolicy
print("▶️  is the user looking at the session that just finished?")
check("activeSessionId matches → viewing",
      P.userIsViewing(sessionId: "A", activeSessionId: "A", chatOnScreen: false, claimedOnScreen: false))
check("split-view draft redirect: active is the draft id, but this vm's chat is on screen → viewing",
      P.userIsViewing(sessionId: "REAL", activeSessionId: "__new__1", chatOnScreen: true, claimedOnScreen: false))
check("sub agent open in its sheet (on-screen claim) → viewing",
      P.userIsViewing(sessionId: "CHILD", activeSessionId: "PARENT", chatOnScreen: false, claimedOnScreen: true))
check("another chat open, this one not on screen → not viewing (dot shows)",
      !P.userIsViewing(sessionId: "B", activeSessionId: "A", chatOnScreen: false, claimedOnScreen: false))
check("back on the list (no active session) → not viewing",
      !P.userIsViewing(sessionId: "B", activeSessionId: nil, chatOnScreen: false, claimedOnScreen: false))
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("unread-dot-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (policy + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()

var failures = p.terminationStatus == 0 ? 0 : 1
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
print("\n▶️  wiring (source guards)")
check("the finish gate asks UnreadBadgePolicy with all three signals",
      bg.contains("UnreadBadgePolicy.userIsViewing(")
      && bg.contains("activeSessionId: Self.activeSessionId")
      && bg.contains("chatOnScreen: isChatOnScreen")
      && bg.contains("claimedOnScreen: ViewModelCache.shared.isOnScreen(sid)"))
check("the old id-only gate is gone", !bg.contains("if Self.activeSessionId == sid {"))
check("the vm counts its on-screen chats (a replacing view appears before the old one leaves)",
      vmFile.contains("var chatOnScreenCount = 0") && vmFile.contains("var isChatOnScreen: Bool { chatOnScreenCount > 0 }"))
check("AIChatView counts up on appear and down (never below 0) on disappear",
      view.contains("vm.chatOnScreenCount += 1")
      && view.contains("vm.chatOnScreenCount = max(0, vm.chatOnScreenCount - 1)"))
check("returning to the chat clears a dot raised while a page was pushed over it",
      view.contains("SessionBadgeStore.shared.remove(.unread, for: sid)"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
