#!/usr/bin/env swift
// [FIX-261028-10] The app-icon badge showed 1 with nothing unread in the list:
// the unread mark sat on a sub agent's own conversation (sessions.
// parent_session_id set), which is never a row in the home list, so it could
// never be opened and read, and the badge held it forever.
//
// Unread now means "a home-list chat with a reply not read yet", one rule for
// every reader: SessionBadgeStore refuses a mark on a sub agent's session at
// the one write funnel (pushFront), checks the session table after every new
// mark, and purges sub agents' and deleted chats' marks at a cold start and at
// every return to the foreground. The icon badge, the Unread section, the
// group cards and debug.unread.list all read that store.
//
// 1. compiles the shipping UnreadVisibility / AppBadge blocks and checks them;
// 2. pins the wiring.
//
// Run: swift SubAgentUnreadTests.swift   (needs swiftc)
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
func between(_ s: String, _ begin: String, _ end: String) -> String? {
    guard let b = s.range(of: begin), let e = s.range(of: end, range: b.upperBound..<s.endIndex) else { return nil }
    return String(s[b.upperBound..<e.lowerBound])
}

let store = source("Shared/SessionBadgeStore.swift")
let bka = source("Agent/Background/BackgroundKeepAliveManager.swift")
guard let visibility = between(store, "// BEGIN UnreadVisibility\n", "// END UnreadVisibility"),
      let appBadge = between(bka, "// BEGIN AppBadge\n", "// END AppBadge") else {
    print("❌ BEGIN/END UnreadVisibility or AppBadge block not found"); exit(1)
}

let tests = #"""
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
typealias K = UnreadVisibility.Kind
print("▶️  which marks stand")
let kinds: [String: K] = ["A": .visible, "EF25": .subAgent, "GONE": .missing]
check("a sub agent's mark goes, a home-list chat's stays",
      UnreadVisibility.toDrop(["A", "EF25"], kinds: kinds, dropMissing: false) == ["EF25"])
check("cold start / foreground: a deleted chat's mark goes too",
      UnreadVisibility.toDrop(["A", "EF25", "GONE"], kinds: kinds, dropMissing: true) == ["EF25", "GONE"])
check("right after a write a missing row is kept (it may still be being saved)",
      UnreadVisibility.toDrop(["GONE"], kinds: kinds, dropMissing: false).isEmpty)
check("an id not looked up is kept", UnreadVisibility.toDrop(["X"], kinds: kinds, dropMissing: true).isEmpty)
check("nothing marked, nothing to drop", UnreadVisibility.toDrop([], kinds: kinds, dropMissing: true).isEmpty)

print("\n▶️  the icon badge counts what the list shows")
// The user's phone: one mark, on a sub agent; the list shows nothing unread.
let marked: Set<String> = ["EF25"]
let after = marked.subtracting(UnreadVisibility.toDrop(marked, kinds: kinds, dropMissing: true))
check("after the purge the badge is 0, as the list",
      AppBadge.total(unreadSessions: after, runningSessions: [], notificationsEnabled: true) == 0)
// Two home-list chats unread, a sub agent's mark and a deleted chat's.
let mixed: Set<String> = ["A", "B", "EF25", "GONE"]
let kinds2 = kinds.merging(["B": .visible]) { a, _ in a }
let visible = mixed.subtracting(UnreadVisibility.toDrop(mixed, kinds: kinds2, dropMissing: true))
check("badge = the visible unread count (2)",
      AppBadge.total(unreadSessions: visible, runningSessions: [], notificationsEnabled: true) == visible.count
      && visible == ["A", "B"])
check("a running sub agent beside its parent still counts once (FIX-261028-01)",
      AppBadge.total(unreadSessions: ["A"], runningSessions: ["P", "EF25"], notificationsEnabled: true,
                     subAgentSessions: ["EF25"]) == 2)

print("\n▶️  shared cases (unreadVisibility)")
let root = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))) as! [String: Any]
let shared = (root["unreadVisibility"] as! [String: Any])["cases"] as! [[String: Any]]
for c in shared {
    let k = (c["kinds"] as! [String: String]).mapValues { v -> K in
        v == "subAgent" ? .subAgent : v == "missing" ? .missing : .visible
    }
    let got = UnreadVisibility.toDrop(Set(c["ids"] as! [String]), kinds: k, dropMissing: c["dropMissing"] as! Bool)
    check("#\(c["id"]!) \(c["name"]!)", got == Set(c["drop"] as! [String]))
}
exit(failures == 0 ? 0 : 1)
"""#
let casesPath = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("src/shared/session-list/unread-partition-cases.json").path

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("subagent-unread-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! ("import Foundation\n" + visibility + "\n" + appBadge + "\n" + tests).write(to: main, atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swift", main.path, casesPath]
try! proc.run(); proc.waitUntilExit()
if proc.terminationStatus != 0 { failures += 1 }

print("\n▶️  wiring")
check("pushFront refuses a known sub agent's unread mark (every source passes here)",
      store.contains("if state == .unread, isKnownSubAgent(sessionId) {"))
check("Mark as Unread, Undo and the debug server go through pushFront",
      store.contains("guard !hasUnread(for: sessionId) else { return }\n        pushFront(.unread, for: sessionId)")
      && store.contains("pushFront(.unread, for: sid)\n            badgeTimestamps[sid, default: [:]][.unread] = at"))
check("a new mark is checked against the session table",
      store.contains("if state == .unread { purgeHiddenUnread(trigger: \"write\", ids: [sessionId], dropMissing: false) }"))
check("known sub agents: those found in the table and those running now",
      store.contains("knownSubAgentIds.contains(sessionId)\n            || SessionActivityTracker.shared.subAgentSessions.contains(sessionId)"))
check("the lookup: a row with a parent is a sub agent, no row is missing",
      store.contains("kinds[sid] = s.isChild ? .subAgent : .visible")
      && store.contains("kinds[sid] = .missing"))
check("missing rows count only when the session table answers (protected data, db not open)",
      store.contains("await ChatStore.shared.listSessions(limit: 1).isEmpty {"))
check("cold start purges", store.contains("purgeHiddenUnread(trigger: \"coldStart\")"))
check("a return to the foreground purges",
      source("Views/ContentView/Sidebar/UnreadSectionModel.swift")
        .contains("badgeStore.sweepRead(trigger: trigger)\n        // [FIX-261028-10] And marks on sub agents' or deleted chats go.\n        badgeStore.purgeHiddenUnread(trigger: trigger)"))
check("a dropped sub agent mark leaves no read row behind",
      store.contains("readTimestamps.removeValue(forKey: sid)\n            dropped.append(sid)"))
check("a finished sub agent never marks itself; its parent does (unchanged)",
      source("Agent/Chat/AIChatViewModel+BackgroundTask.swift").contains("if let sid = sessionId, !sid.isEmpty, !isHelper {"))
check("the icon badge reads the store's unread set",
      bka.contains("unread: SessionBadgeStore.shared.unreadSessionIds,"))
check("the Unread section reads the store and skips sub agents",
      source("Views/ContentView/Sidebar/UnreadSectionModel.swift")
        .contains("UnreadSnapshot(unread: store.unreadTimestamps, readAt: store.readTimestamps")
      && source("Shared/UnreadPartition.swift").contains(".filter { !$0.isChild && unread[$0.id] != nil"))
let rpc = source("Debug/DebugRPCProviderChat.swift")
check("debug.unread.mark refuses a sub agent at once",
      rpc.contains("if isSubAgent { store.noteSubAgentSessions([id]) }")
      && rpc.contains("\"refused\": unread && !now"))
check("debug.unread.list reports visible / hidden unread and the icon's number",
      rpc.contains("out[\"visibleUnread\"]") && rpc.contains("out[\"hiddenUnread\"]")
      && rpc.contains("out[\"appBadge\"]"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
