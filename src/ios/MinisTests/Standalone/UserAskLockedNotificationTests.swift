#!/usr/bin/env swift
// [FEAT-261108-12] A question notification of a LOCKED chat (Face ID / Touch ID
// protection on, chat locked). iOS behaviour change, shared with the Mac (M-7):
//
//   [1] UserAskNotificationPlan.categoryId(for:locked:) - an options question
//       of a locked chat gets the open-only category (no buttons carrying the
//       option labels); a confirm keeps Allow / Cancel; unlocked = unchanged
//   [2] UserAskCenter uses it, registers no dynamic category for a locked
//       chat, and puts "This session is locked" in the body instead of the
//       question
//
// Run: swift UserAskLockedNotificationTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
func source(_ rel: String) -> String {
    let here = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: here.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let core = source("Agent/Chat/UserAskCore.swift")
guard let b = core.range(of: "// BEGIN UserAskCore"), let e = core.range(of: "// END UserAskCore") else {
    print("❌ UserAskCore block not found"); exit(1)
}
let block = "import Foundation\n" + core[b.upperBound..<e.lowerBound]

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) { print(cond ? "  ✅ \(label)" : "  ❌ \(label)"); if !cond { failures += 1 } }
func q(_ dict: [String: Any]) -> UserAskQuestion {
    if case .success(let r) = UserAskParser.parse(["questions": [dict]]) { return r.questions[0] }
    fatalError("bad question \(dict)")
}
let t0 = Date(timeIntervalSince1970: 1_000_000)
func ask(_ id: String, _ qs: [UserAskQuestion]) -> PendingAsk {
    PendingAsk(requestId: id, sessionId: "s", toolCallId: "t", questions: qs, createdAt: t0, timeoutMinutes: 5)
}
let opt = q(["type": "options", "question": "Which?", "options": [["label": "Secret plan A"], ["label": "Secret plan B"]]])
let multi = q(["type": "options", "question": "Pick", "multi_select": true, "options": [["label": "A"], ["label": "B"]]])
let confirm = q(["type": "confirm", "question": "Delete the files?", "risk": "high"])
let P = UserAskNotificationPlan.self

print("▶️  [1] category of a locked chat's question")
let single = ask("abc", [opt])
check("unlocked options question: dynamic category (option buttons), as before",
      P.categoryId(for: single, locked: false) == P.categoryId(for: single) && P.categoryId(for: single).hasPrefix(P.dynamicPrefix)
      && P.categoryId(for: single) != P.openOnlyCategory)
check("locked options question: open only - no option labels on buttons",
      P.categoryId(for: single, locked: true) == P.openOnlyCategory)
let c = ask("c1", [confirm])
check("locked confirm: keeps Allow / Cancel (generic labels)", P.categoryId(for: c, locked: true) == P.confirmCategory)
check("unlocked confirm: unchanged", P.categoryId(for: c, locked: false) == P.confirmCategory)
let m = ask("m1", [multi])
check("multi-select: open only either way", P.categoryId(for: m, locked: true) == P.openOnlyCategory
      && P.categoryId(for: m, locked: false) == P.openOnlyCategory)
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("user-ask-locked-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
try! (block + "\n" + harness).write(to: tmp.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swiftc", "-O", tmp.appendingPathComponent("main.swift").path, "-o", tmp.appendingPathComponent("t").path]
try! proc.run(); proc.waitUntilExit()
if proc.terminationStatus != 0 { print("❌ compile failed"); exit(1) }
let run = Process()
run.executableURL = tmp.appendingPathComponent("t")
try! run.run(); run.waitUntilExit()
if run.terminationStatus != 0 { failures += 1 }

print("▶️  [2] UserAskCenter wiring")
let center = source("Agent/Chat/UserAskCenter.swift")
check("locked = the chat's protection is active", center.contains("let locked = SessionLockStore.shared.isProtectionActive(for: ask.sessionId)"))
check("the category comes from the locked-aware rule", center.contains("UserAskNotificationPlan.categoryId(for: ask, locked: locked)"))
check("no dynamic (option) category is registered for a locked chat", center.contains("if !locked,\n           let spec = UserAskNotificationPlan.dynamicCategory("))
check("the body says the chat is locked instead of the question",
      center.contains("content.body = locked ? AppLocalized(\"This session is locked\") : Self.notificationBody(ask)"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
