#!/usr/bin/env swift
// [FIX-261030-15] The chat page's "..." sometimes disappeared on iOS 26+,
// where ChatNavMenuBarItemInstaller puts it on the navigation item by hand and
// the SwiftUI trailing item was left out entirely. Three holes:
//   - the anchor leaving the window (a push on top, a sheet, a column change)
//     removed the item, and nothing put it back when the anchor returned
//     under the same controller;
//   - an attach that found no host controller, and ensureInstalled with no
//     host, returned silently, and the host was only compared on window
//     changes;
//   - with the installer on there was no other "..." at all.
// These are UIKit objects, so this pins the source: no detach on leaving the
// window, retries with backoff and a log line each, the host check on every
// update, and the SwiftUI fallback that shows only while the item is missing.
// [FIX-261102-07] adds the gate that keeps a write from re-entering itself; that
// part compiles the real gate and drives it with real KVO.
//
// Run: swift NavMenuInstallerResilienceTests.swift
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
let menu = source("Views/Chat/AIChatView/AIChatView+TrailingMenu.swift")
let attach = between(host, "func attach(from view: AnchorView) {", "let target = vc.navigationItem")
let ensure = between(host, "func ensureInstalled(reason: String) {", "private func isOwned(")
let update = between(host, "func updateUIView(_ view: AnchorView, context: Context) {", "static func dismantleUIView(")

print("[1] leaving the window keeps the item")
check("no detach when the anchor leaves the window; logged and kept for the return",
      attach.contains("guard view.window != nil else {") && !attach.contains("detach(reason: \"left window\")")
      && attach.contains("[NavMenu] left window, keeping the item"))
check("the page going away for good still detaches", host.contains("coordinator.detach(reason: \"dismantle\")"))
check("a different host still detaches the old one first", host.contains("detach(reason: \"host changed\")"))

print("[2] attach failures retry, the host is checked on every update")
check("no host controller: retry with backoff instead of returning",
      attach.contains("guard let vc = Self.hostController(of: view) else {\n                scheduleAttachRetry(reason: \"no host controller yet\")"))
check("the backoff is 0.05 / 0.15 / 0.4 / 1 / 2.5 s and each retry is logged",
      host.contains("static let retryDelays: [TimeInterval] = [0.05, 0.15, 0.4, 1.0, 2.5]")
      && host.contains("[NavMenu] attach retry \\(attachRetries)/\\(Self.retryDelays.count) in \\(delay)s: \\(reason)"))
check("giving up is logged once per failure run, and reset by a success",
      host.contains("if !gaveUpLogged {") && host.contains("attachRetries = 0\n            gaveUpLogged = false"))
check("ensureInstalled with no host re-attaches instead of returning silently",
      ensure.contains("guard let navItem else {") && ensure.contains("scheduleAttachRetry(reason: \"ensureInstalled(\\(reason)) without a host\")"))
check("every SwiftUI update checks the host before ensuring the item",
      update.contains("coordinator?.verifyHost()\n            coordinator?.ensureInstalled(reason: \"update\")"))
check("the host check re-attaches on a different or missing host, logged",
      host.contains("guard current !== navItem else { return }")
      && host.contains("[NavMenu] host check on update:"))
check("attach and detach keep their log lines",
      host.contains("[NavMenu] attach host=") && host.contains("[NavMenu] detach reason="))

print("[3] the SwiftUI fallback")
check("the toolbar always has the trailing item; collapsed while the installer's item is in place",
      chat.contains("trailingCollapsed: ChatNavMenuBarItem.isEnabled && !navMenuFallbackShown")
      && !chat.contains("showsTrailing: !ChatNavMenuBarItem.isEnabled"))
check("collapsed = zero size, disabled, no hit testing, hidden from VoiceOver, no glass on iOS 26",
      host.contains(".frame(width: 0, height: 0)\n            .opacity(0)\n            .disabled(true)\n            .allowsHitTesting(false)\n            .accessibilityHidden(true)")
      && host.contains(".sharedBackgroundVisibility(.hidden)"))
check("the collapsed state is part of the toolbar host's equality (else the change would never render)",
      host.contains("&& lhs.trailingCollapsed == rhs.trailingCollapsed"))
check("the installer reports it: fallback after 1 s without the item, off as soon as it is in place",
      host.contains("static let fallbackGrace: TimeInterval = 1.0")
      && host.contains("[NavMenu] fallback on: item not on the navigation item")
      && host.contains("[NavMenu] fallback off (item installed)")
      && ensure.contains("defer { updateFallback() }"))
check("the page wires the report to its state", menu.contains("onFallbackNeeded: { navMenuFallbackShown = $0 })")
      && chat.contains("@State var navMenuFallbackShown = false"))
check("iOS before 26 is unchanged: the installer is off there, so nothing collapses",
      host.contains("guard #available(iOS 26, *) else { return false }"))

print("[4] a write never re-enters itself (FIX-261102-07)")
// The crash: rightBarButtonItems = ... -> KVO -> ensureInstalled -> the same
// write, until the stack ran out, on a bar that read back differently from what
// it was given. The real NavMenuInstallGate is compiled against a fake
// navigation item with real KVO, whose read-back can refuse the write. `ensure`
// below mirrors ensureInstalled; the pins after it hold the two together.
let gateSource = between(host, "struct NavMenuInstallGate {", "\n}\n")
check("the gate is found in the source", !gateSource.isEmpty)
check("ensureInstalled ignores its own write, before anything else",
      ensure.hasPrefix("\n            // [FIX-261102-07] The notification of this installer's own write.\n            guard !installGate.isWriting else { return }\n            guard let navItem else {"))
check("the write sits between beginWrite and endWrite, and a miss rechecks on a later turn",
      ensure.contains("guard installGate.beginWrite(now: Date()) else { return }")
      && ensure.contains("let outcome = installGate.endWrite(converged: isInPlace(navItem), now: Date())")
      && ensure.contains("DispatchQueue.main.async { [weak self] in self?.ensureInstalled(reason: \"recheck\") }"))
check("the pause is logged with what the bar read back",
      ensure.contains("[NavMenu] bar does not keep the items after"))
check("the host and the vertical bar start the gate over",
      host.contains("usesVerticalBar = vertical\n            installGate.reset()")
      && host.contains("observations = []\n            installGate.reset()"))

let driver = #"""
import Foundation

final class FakeNavItem: NSObject {
    /// What a read returns for what was written.
    var readBack: ([String]) -> [String] = { $0 }
    private var stored: [String] = []
    @objc dynamic var rightBarButtonItems: [String] {
        get { readBack(stored) }
        set { stored = newValue }
    }
    func wipe() {
        willChangeValue(forKey: "rightBarButtonItems")
        stored = ["swiftui"]
        didChangeValue(forKey: "rightBarButtonItems")
    }
}

final class Harness {
    let nav = FakeNavItem()
    let owned = ["menu", "share", "search"]
    var gate = NavMenuInstallGate()
    var useGate = true
    var writes = 0, depth = 0, deepest = 0, rechecks = 0
    var now = Date(timeIntervalSince1970: 1000)
    var observation: NSKeyValueObservation?
    static let stackLimit = 200

    init() {
        observation = nav.observe(\.rightBarButtonItems, options: [.new]) { [unowned self] _, _ in self.ensure() }
    }
    func inPlace() -> Bool {
        let items = nav.rightBarButtonItems
        return items.count >= owned.count && zip(items, owned).allSatisfy { $0 == $1 }
            && !items.dropFirst(owned.count).contains { owned.contains($0) }
    }
    func ensure() {
        depth += 1
        deepest = max(deepest, depth)
        defer { depth -= 1 }
        guard depth < Self.stackLimit else { return }
        if useGate {
            guard !gate.isWriting else { return }
            if inPlace() { gate.settled(); return }
            guard gate.beginWrite(now: now) else { return }
            write()
            if gate.endWrite(converged: inPlace(), now: now) == .recheck { rechecks += 1 }
        } else {
            if inPlace() { return }
            write()
        }
    }
    func write() {
        writes += 1
        nav.rightBarButtonItems = owned + nav.rightBarButtonItems.filter { !owned.contains($0) }
    }
    /// What the main queue would run after each write that missed.
    func drainRechecks() {
        while rechecks > 0 { rechecks -= 1; ensure() }
    }
}

let reversed: ([String]) -> [String] = { $0.reversed() }

let old = Harness()
old.useGate = false
old.nav.readBack = reversed
old.ensure()
print("old_depth=\(old.deepest)")

let fresh = Harness()
fresh.ensure()
print("fresh_writes=\(fresh.writes) fresh_depth=\(fresh.deepest) fresh_rechecks=\(fresh.rechecks)")

let refused = Harness()
refused.nav.readBack = reversed
refused.ensure()
refused.drainRechecks()
print("refused_writes=\(refused.writes) refused_depth=\(refused.deepest)")
for _ in 0..<50 { refused.ensure(); refused.drainRechecks() }
print("paused_writes=\(refused.writes)")
refused.now.addTimeInterval(NavMenuInstallGate.pause + 1)
refused.ensure()
refused.drainRechecks()
for _ in 0..<50 { refused.ensure(); refused.drainRechecks() }
print("after_pause_writes=\(refused.writes)")

let late = Harness()
late.nav.readBack = { items in
    return late.writes < 3 ? items.reversed() : items
}
late.ensure()
late.drainRechecks()
print("late_inplace=\(late.inPlace() ? 1 : 0) late_writes=\(late.writes)")

let streaming = Harness()
streaming.ensure()
for _ in 0..<1000 { streaming.nav.wipe(); streaming.drainRechecks() }
print("streaming_inplace=\(streaming.inPlace() ? 1 : 0) streaming_writes=\(streaming.writes) streaming_depth=\(streaming.deepest)")

let cured = Harness()
cured.nav.readBack = reversed
cured.ensure()
cured.drainRechecks()
cured.nav.readBack = { $0 }
cured.now.addTimeInterval(1)
cured.gate.reset()
cured.ensure()
print("cured_inplace=\(cured.inPlace() ? 1 : 0)")
"""#

func runDriver() -> [String: Int] {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("navmenu-gate-\(ProcessInfo.processInfo.processIdentifier)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let main = dir.appendingPathComponent("main.swift")
    let bin = dir.appendingPathComponent("gate")
    try? ("struct NavMenuInstallGate {" + gateSource + "\n}\n" + driver).write(to: main, atomically: true, encoding: .utf8)
    func run(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        let out = Pipe()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = out
        p.standardError = out
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        if p.terminationStatus != 0 { print(text) }
        return p.terminationStatus == 0 ? text : nil
    }
    guard run("/usr/bin/xcrun", ["swiftc", "-o", bin.path, main.path]) != nil,
          let output = run(bin.path, []) else { return [:] }
    var values: [String: Int] = [:]
    for pair in output.split(whereSeparator: { $0 == " " || $0 == "\n" }) {
        let kv = pair.split(separator: "=")
        if kv.count == 2, let v = Int(kv[1]) { values[String(kv[0])] = v }
    }
    return values
}

let r = runDriver()
check("the harness compiles the real gate and runs", !r.isEmpty)
check("without the gate the same bar recurses to the limit (the crash)", r["old_depth"] == 200)
check("a bar that keeps the write: one write, no recursion, no recheck",
      r["fresh_writes"] == 1 && r["fresh_depth"] == 2 && r["fresh_rechecks"] == 0)
check("a bar that refuses: no recursion, stops after 5 writes",
      r["refused_writes"] == 5 && r["refused_depth"] == 2)
check("while paused nothing is written", r["paused_writes"] == 5)
check("after the pause one more try, then paused again", r["after_pause_writes"] == 6)
check("a bar that gives in late converges", r["late_inplace"] == 1 && r["late_writes"] == 3)
check("SwiftUI wiping 1000 times is repaired each time and never pauses",
      r["streaming_inplace"] == 1 && r["streaming_writes"] == 1001 && (r["streaming_depth"] ?? 99) <= 3)
check("a reset allows writes again at once", r["cured_inplace"] == 1)

print("[5] one chat page per navigation item (FIX-261106-03)")
// A chat replaced by another under the same navigation item (deep link, share
// from another app) had both pages install a "..." there: two in one capsule,
// and the old page's fallback pushed its toolbar - title included - onto the
// new page's bar, which then showed no title.
let detach = between(host, "func detach(reason: String) {", "ChatNavMenuBarItem.logger.info(\"[NavMenu] detach reason=")
let fallback = between(host, "func updateFallback() {", "func ensureInstalled(reason: String) {")
check("all three installer items are ChatNavMenuOwnedItem",
      host.contains("final class ChatNavMenuOwnedItem: UIBarButtonItem {}")
      && host.contains("item = ChatNavMenuOwnedItem(image:")
      && host.contains("searchItem = ChatNavMenuOwnedItem(")
      && host.contains("shareItem = ChatNavMenuOwnedItem("))
check("attach makes this page the bar's owner",
      host.contains("ChatNavMenuOwnership.setOwner(self, of: target)\n            refreshVerticalBar(from: view)"))
check("a page whose bar another page owns writes nothing",
      ensure.contains("if ownedByAnother { return }\n            if isInPlace(navItem) {"))
check("another page's \"...\" is dropped from the bar, not kept beside ours",
      ensure.contains(".filter { !($0 is ChatNavMenuOwnedItem) }")
      && !ensure.contains(".filter { !isOwned($0) }")
      && host.contains("!items.dropFirst(owned.count).contains { $0 is ChatNavMenuOwnedItem }"))
check("the fallback stays off for a page that lost its bar or is gone",
      fallback.contains("if installed || ownedByAnother || dismantled {")
      && fallback.contains("guard stillMissing, !self.fallbackShown, !self.dismantled, !self.ownedByAnother else { return }"))
check("detach gives up ownership only if it holds it, dismantle marks the page gone",
      detach.contains("if ChatNavMenuOwnership.owner(of: navItem) === self {\n                ChatNavMenuOwnership.setOwner(nil, of: navItem)")
      && host.contains("coordinator.dismantled = true\n        coordinator.detach(reason: \"dismantle\")"))
check("ownership is held weakly, so a page that is gone owns nothing",
      host.contains("weak var owner: AnyObject?"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
