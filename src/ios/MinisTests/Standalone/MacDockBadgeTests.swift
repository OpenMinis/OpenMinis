#!/usr/bin/env swift
// [T-mac-dock-badge] On a Mac (iPad app), the Dock badge showed the running
// task count and vanished when the task ended.
//
// Two causes:
//   - an iPad app on a Mac stays `.active` while another app is frontmost, so
//     "task finished while you were away" never fired: no notification, no +1;
//   - the badge was SET to the running count by one path and INCREMENTED by
//     notifications on another, so the next refresh wiped the increments.
//
// [FIX-261027-33] The badge is now the sidebar's unread conversations plus the
// running ones, each conversation once (it was running + a counter of
// notifications posted while away, which drifted from the sidebar: Unread 3
// beside a 1 on the icon).
//
// 1. compiles the shipping UserAttention / AppBadge block and checks it;
// 2. pins the wiring: one ledger for every badge writer, read from the unread
//    and running sets and refreshed on both, "away" from userIsAway, Mac
//    frontmost from the AppKit notifications.
//
// Run: swift MacDockBadgeTests.swift   (needs swiftc)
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
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

let bka = source("Agent/Background/BackgroundKeepAliveManager.swift")
guard let b = bka.range(of: "// [T-mac-dock-badge] BEGIN user-attention-badge"),
      let e = bka.range(of: "// [T-mac-dock-badge] END user-attention-badge") else {
    print("❌ block not found"); exit(1)
}
let block = String(bka[b.lowerBound..<e.upperBound])

// UIApplication.State stand-in: the block only reads the type and `.active`.
let stubs = """
import Foundation
enum UIApplication { enum State { case active, inactive, background } }
"""

let tests = #"""
var fails = 0
func expect(_ label: String, _ cond: Bool) { print(cond ? "RESULT pass \(label)" : "RESULT fail \(label)"); if !cond { fails += 1 } }

// Away
expect("iPhone, app in front: not away", !UserAttention.isAway(appState: .active, onMac: false, macAppIsFrontmost: false))
expect("iPhone, backgrounded: away", UserAttention.isAway(appState: .background, onMac: false, macAppIsFrontmost: true))
expect("iPhone, inactive (switcher / lock): away, as before", UserAttention.isAway(appState: .inactive, onMac: false, macAppIsFrontmost: true))
expect("Mac, Minis frontmost: not away", !UserAttention.isAway(appState: .active, onMac: true, macAppIsFrontmost: true))
expect("Mac, another app in front while UIKit still says .active: away",
       UserAttention.isAway(appState: .active, onMac: true, macAppIsFrontmost: false))
expect("Mac, hidden / minimised: away", UserAttention.isAway(appState: .background, onMac: true, macAppIsFrontmost: true))
expect("the AppKit names are the app-level activate/resign ones",
       UserAttention.macDidBecomeActive.rawValue == "NSApplicationDidBecomeActiveNotification"
       && UserAttention.macDidResignActive.rawValue == "NSApplicationDidResignActiveNotification")

// Badge [FIX-261027-33]: unread ∪ running, each conversation once
func badge(_ unread: Set<String>, _ running: Set<String>, on: Bool = true) -> Int {
    AppBadge.total(unreadSessions: unread, runningSessions: running, notificationsEnabled: on)
}
expect("nothing unread, nothing running: no badge", badge([], []) == 0)
expect("the reported case: Unread 3 in the sidebar, nothing running -> 3 (was 1)", badge(["a", "b", "c"], []) == 3)
expect("nothing unread, two running -> 2", badge([], ["r1", "r2"]) == 2)
expect("unread and running apart add up: 2 + 1 -> 3", badge(["a", "b"], ["r"]) == 3)
expect("a conversation both unread (last turn) and running again counts once: {a,b} ∪ {b,r} -> 3",
       badge(["a", "b"], ["b", "r"]) == 3)
expect("every running one also unread: still just the conversations -> 2", badge(["a", "b"], ["a", "b"]) == 2)
expect("notifications off: running not counted, unread still is (the sidebar's dots)",
       badge(["a", "b"], ["r1", "r2"], on: false) == 2)
expect("notifications off, nothing unread: no badge however many run", badge([], ["r1", "r2", "r3"], on: false) == 0)
expect("reading one goes down by one: 3 -> 2", badge(["a", "b", "c"], []) == 3 && badge(["a", "b"], []) == 2)
expect("reading a running one keeps it counted while it runs", badge(["a"], ["a"]) == 1 && badge([], ["a"]) == 1)
expect("a deleted conversation leaves the unread set and the count", badge(["a", "gone"], ["r"]) == 3 && badge(["a"], ["r"]) == 2)
expect("a scheduled task finishing again is still one conversation", badge(["s"], []) == badge(["s"], []) && badge(["s"], []) == 1)

// [FIX-261028-01] Both sets reduced to the sidebar's conversations first.
func badgeN(_ unread: Set<String>, _ running: Set<String>, aliases: [String: String] = [:],
            sub: Set<String> = [], on: Bool = true) -> Int {
    AppBadge.total(unreadSessions: unread, runningSessions: running, notificationsEnabled: on,
                   draftAliases: aliases, subAgentSessions: sub)
}
let alias = ["draft-1": "real-1"]
expect("one chat: running under its draft id, unread under its real id -> 1",
       badgeN(["real-1"], ["draft-1"], aliases: alias) == 1)
expect("one chat: running under its real id, unread under its draft id -> 1",
       badgeN(["draft-1"], ["real-1"], aliases: alias) == 1)
expect("first send: draft and real both in the running set for a moment -> 1",
       badgeN([], ["draft-1", "real-1"], aliases: alias) == 1)
expect("two different chats stay two", badgeN(["real-1"], ["real-2"], aliases: alias) == 2)
expect("no alias known: the draft counts on its own (2, never a crash, never below the true count)",
       badgeN(["real-1"], ["draft-1"]) == 2 && badgeN([], []) == 0)
expect("a parent delegating to five sub agents is one running chat",
       badgeN([], ["parent", "c1", "c2", "c3", "c4", "c5"], sub: ["c1", "c2", "c3", "c4", "c5"]) == 1)
expect("a sub agent's leftover unread mark does not count either",
       badgeN(["c1", "real-1"], [], sub: ["c1"]) == 1)
expect("a running id that is neither a sub agent nor an alias still counts (no way to tell it is not a chat)",
       badgeN([], ["parent", "unknown"], sub: ["c1"]) == 2)
expect("notifications off: still the unread chats, aliases and sub agents applied",
       badgeN(["draft-1", "c1"], ["real-1", "r"], aliases: alias, sub: ["c1"], on: false) == 1)
if fails > 0 { print("RESULT fail \(fails) check(s)") }
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mac-dock-badge-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
try stubs.write(to: tmp.appendingPathComponent("stubs.swift"), atomically: true, encoding: .utf8)
try ("import Foundation\n" + block).write(to: tmp.appendingPathComponent("block.swift"), atomically: true, encoding: .utf8)
try ("import Foundation\n" + tests).write(to: tmp.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
let bin = tmp.appendingPathComponent("t")

print("1. Away + badge math (shipping block)")
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc"] + ["stubs.swift", "block.swift", "main.swift"]
                        .map { tmp.appendingPathComponent($0).path } + ["-o", bin.path])
check("block + tests compile standalone", cc == 0)
if cc != 0 { print(ccOut); exit(1) }
let (_, out) = run(bin.path, [])
for line in out.split(separator: "\n") where line.hasPrefix("RESULT") {
    check(String(line.dropFirst(12)), line.hasPrefix("RESULT pass"))
}

print("\n2. Wiring")
let bgTask = source("Agent/Chat/AIChatViewModel+BackgroundTask.swift")
let app = source("MinisApp.swift")
let gate = source("Shared/Config/Confirm/ConfigConfirmationGate.swift")
let shortcut = source("Agent/Intents/SendPromptIntent.swift")
let badgeWriters = [("BackgroundKeepAliveManager", bka), ("ConfigConfirmationGate", gate), ("SendPromptIntent", shortcut), ("MinisApp", app)]
check("no badge writer does \"icon + 1\" any more",
      badgeWriters.allSatisfy { !$0.1.contains("applicationIconBadgeNumber") })
check("the only setBadgeCount is the ledger's refresh",
      badgeWriters.map { $0.1.components(separatedBy: "setBadgeCount(").count - 1 }.reduce(0, +) == 1
      && bka.contains("UNUserNotificationCenter.current().setBadgeCount(total)"))
let store = source("Shared/SessionBadgeStore.swift")
let keepAlive = source("Shared/Platform/KeepAlive.swift")
check("the refresh counts the unread and running sets with the notifications toggle",
      bka.contains("let total = AppBadge.total(unreadSessions: unread, runningSessions: sessions, notificationsEnabled: enabled,")
      && bka.contains("unread: SessionBadgeStore.shared.unreadSessionIds,\n            sessions: SessionActivityTracker.shared.busySessions,"))
check("refreshed when the unread set, the running set or the toggle changes - and once on subscribing (launch)",
      bka.contains("Publishers.CombineLatest3(\n            SessionBadgeStore.shared.$badgeStates.map(SessionBadgeStore.unreadIds(in:)).removeDuplicates(),\n            SessionActivityTracker.shared.$busySessions,\n            $backgroundNotificationsEnabled\n        )"))
check("the unread set is the one the sidebar reads (one helper for both)",
      store.contains("var unreadSessionIds: Set<String> {\n        Self.unreadIds(in: badgeStates)\n    }")
      && store.contains("for (sid, queue) in states where queue.contains(.unread)"))
check("the old notification counter is gone everywhere: no key, no +1, no clear",
      [bka, app, gate, shortcut, keepAlive].allSatisfy {
          !$0.contains("appBadgeUnseenNotificationCount") && !$0.contains("noteUnseenNotification")
          && !$0.contains("clearUnseenBadge") && !$0.contains("unseenBadgeCount")
      })
check("completion, config-approval and shortcut notifications carry the badge as it stands",
      bka.contains("content.badge = NSNumber(value: appBadgeTotal())")
      && gate.contains("content.badge = NSNumber(value: KeepAlive.appBadgeTotal())")
      && shortcut.contains("content.badge = NSNumber(value: KeepAlive.appBadgeTotal())"))
check("a finished turn is marked unread before its notification is posted (so the badge includes it)",
      bgTask.range(of: "SessionBadgeStore.shared.pushFront(.unread, for: sid)").map { mark in
          bgTask.range(of: "KeepAlive.postBackgroundTaskNotification(").map { mark.lowerBound < $0.lowerBound } ?? false
      } ?? false)
check("[FIX-261028-01] the refresh reduces both sets with the tracker's aliases and the registry's sub agents, read at refresh time",
      bka.contains("draftAliases: SessionActivityTracker.shared.draftAliases,\n                                   subAgentSessions: SessionActivityTracker.shared.subAgentSessions)")
      && !bka.contains("AgentJobRegistry"))
let registry = source("Agent/Jobs/AgentJobRegistry.swift")
check("[FIX-261028-01] sub agent conversations are the run sessions of jobs with a parent",
      registry.contains("Set(jobs.values.compactMap { $0.target.parentSessionId != nil ? $0.runSessionId : nil })"))
let tracker = source("Agent/Chat/ChatLifecycleSupport.swift")
check("[FIX-261028-01] a change of the sub agent set alone recounts (iOS and Mac)",
      bka.contains("SessionActivityTracker.shared.$subAgentSessions\n            .removeDuplicates()\n            .dropFirst()\n            .receive(on: DispatchQueue.main)\n            .sink { [weak self] _ in self?.refreshActiveTaskBadge() }")
      && source("../macos/System/MacNotifications.swift").contains("SessionActivityTracker.shared.$subAgentSessions\n            .removeDuplicates()\n            .dropFirst()\n            .sink { _ in refreshBadge() }"))
check("[FIX-261028-01] the registry pushes them to the tracker on every job change",
      registry.contains("delegating: parentsWithActiveChildren)\n        // [FIX-261028-01] For the app-icon badge (it recounts when this changes).\n        SessionActivityTracker.shared.setSubAgentSessions(subAgentSessionIds)"))
check("[FIX-261028-01] the tracker's own sets are untouched: busy is still active ∪ scheduled ∪ delegating",
      tracker.contains("let busy = activeSessions.union(scheduledSessions).union(delegatingSessions)")
      && !tracker.contains("subtracting(subAgentSessions)"))
check("a sub agent's own conversation is never marked unread (not a sidebar row)",
      bgTask.contains("if let sid = sessionId, !sid.isEmpty, !isHelper {"))
check("a scheduled task's repeat run replaces its entry and adds nothing (no delivered-list +1 path)",
      !bka.contains("isNewEntry") && !bka.contains("deliveredNotifications()"))
check("task completion decides \"away\" with userIsAway, not applicationState",
      bgTask.contains("let wasBackground = KeepAlive.userIsAway")
      && bka.contains("let isBackground = wasBackground ?? userIsAway"))
check("userIsAway combines app state with the Mac frontmost flag",
      bka.contains("UserAttention.isAway(appState: UIApplication.shared.applicationState,\n                             onMac: ProcessInfo.processInfo.isiOSAppOnMac,\n                             macAppIsFrontmost: macAppIsFrontmost)"))
check("Mac frontmost is observed (Mac only) from setup",
      bka.contains("observeMacFrontmost()\n")
      && bka.contains("guard ProcessInfo.processInfo.isiOSAppOnMac else { return }")
      && bka.contains("(UserAttention.macDidBecomeActive, true), (UserAttention.macDidResignActive, false)"))
check("Mac (iPad app): coming back to the window recomputes, clears nothing",
      bka.contains("if frontmost { refreshActiveTaskBadge() }"))
check("iPhone/iPad: foregrounding recomputes (instead of clearing a counter or zeroing everything)",
      app.contains("BackgroundKeepAliveManager.shared.refreshActiveTaskBadge()")
      && !app.contains("setBadgeCount(0)"))

let askCenter = source("Agent/Chat/UserAskCenter.swift")
check("user_ask notifications post when away (incl. a Mac with another app in front)",
      askCenter.contains("if KeepAlive.userIsAway(fromSession: r.ask.sessionId) { postNotification(for: r.ask) }")
      && askCenter.components(separatedBy: "if KeepAlive.userIsAway(fromSession: ask.sessionId) { postNotification(for: ask, sound: false) }").count == 3
      && !askCenter.contains("applicationState != .active"))
check("…and are presented on a Mac when away, hidden when the card is on screen",
      shortcut.contains("let away = MainActor.assumeIsolated { KeepAlive.userIsAway }\n                completionHandler(away ? [.banner, .sound] : [])")
      && shortcut.contains("DispatchQueue.main.async {\n                let away"))
check("config-approval notification gates on userIsAway",
      gate.contains("guard KeepAlive.userIsAway else { return }")
      && !gate.contains("applicationState != .active"))

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
