#!/usr/bin/env swift
// [FIX-261107-16] TestFlight 1.16(22) report: in a chat, open the terminal from
// the "..." menu, tap anything inside it, close it - the chat's title and its
// top buttons are gone until the chat is reopened.
//
// The chat's whole toolbar is registered from ChatToolbarHost, an
// `.equatable()`-gated `.background` child whose body runs only when
// ChatToolbarKey changes. If SwiftUI drops that registration while a
// full-screen cover is up, nothing in the key changes afterwards, so the
// builder never runs again and the bar stays empty (the same trap HelperSheet's
// transcript page documents, T-agent-transcript-navbar-lost).
//
// Two parts are pinned here:
//   1. the terminal cover's onDismiss bumps an epoch that is part of
//      ChatToolbarKey, so the toolbar is registered once more after it closes;
//   2. the chat page pins its navigation bar visible.
// Part [2] compiles a copy of the key's equality to show the bump really
// breaks the equatable gate exactly once per close.
//
// Run: swift TerminalCloseToolbarTests.swift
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
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return "" }
    return String(s[r0.upperBound..<r1.lowerBound])
}

let host = source("Views/Chat/AIChatView/Toolbar/ChatToolbarHost.swift")
let chat = source("Views/Chat/AIChatView/AIChatView.swift")
let navTitle = source("Views/Chat/AIChatView/AIChatView+NavigationTitle.swift")

print("[1] wiring")
let keyStruct = between(host, "struct ChatToolbarKey: Equatable {", "\n}\n")
check("ChatToolbarKey carries overlayCloseEpoch", keyStruct.contains("let overlayCloseEpoch: Int"))
check("the key is built with the chat's epoch",
      between(navTitle, "var chatToolbarKey: ChatToolbarKey {", "\n    }\n")
        .contains("overlayCloseEpoch: toolbarOverlayCloseEpoch,"))
check("the epoch is chat @State", chat.contains("@State var toolbarOverlayCloseEpoch = 0"))
let terminalDismiss = between(chat, ".fullScreenCover(isPresented: $showTerminal) {", "} content: {")
check("the terminal cover's onDismiss bumps the epoch",
      terminalDismiss.contains("toolbarOverlayCloseEpoch &+= 1"))
check("the toolbar host is still gated by its key",
      chat.contains("ChatToolbarHost(key: chatToolbarKey,") && chat.contains(".equatable()"))
check("DEBUG diff names the field", host.contains("diffs.append(\"overlayCloseEpoch\")"))
check("chat pins the navigation bar visible",
      chat.contains(".navigationBarTitleDisplayMode(.inline)\n        // [FIX-261107-16]")
        && chat.contains(".toolbar(.visible, for: .navigationBar)"))

print("[2] the epoch breaks the equatable gate")
// Copy of how ChatToolbarHost decides to re-run: synthesized Equatable on the
// key. Only the fields that matter here; the real struct is synthesized too.
struct Key: Equatable {
    let title: String
    let overlayCloseEpoch: Int
}
var epoch = 0
var lastKey = Key(title: "Chat", overlayCloseEpoch: epoch)
var builderRuns = 0
func pass() {
    let k = Key(title: "Chat", overlayCloseEpoch: epoch)
    if k != lastKey { builderRuns += 1; lastKey = k }
}
for _ in 0..<5 { pass() }
check("no rebuild while nothing changes", builderRuns == 0)
epoch &+= 1  // terminal closed
pass(); pass(); pass()
check("one rebuild after the terminal closes", builderRuns == 1)
epoch &+= 1
pass()
check("one more on the next close", builderRuns == 2)
epoch = Int.max
pass()
epoch &+= 1  // wraps instead of trapping
pass()
check("the counter wraps without trapping", epoch == Int.min && builderRuns == 4)

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
