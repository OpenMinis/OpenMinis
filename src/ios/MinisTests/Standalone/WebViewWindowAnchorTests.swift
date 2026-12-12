#!/usr/bin/env swift
// [FEAT-261108-05] WebViewPlacement, the one owner of every WKWebView's
// container (hidden 1x1 anchor, visible sheet / preview, floating window).
// Compiles the shipping WebViewPlacementPlan block on its own and drives it
// through the transitions, then checks the UIKit side by source guards.
//
//   [1] a live agent tab goes to its chat's composer anchor, or the global
//       anchor when that composer is not mounted (background chat)
//   [2] sheet <-> anchor: a sheet in a window takes it, leaving puts it back
//   [3] full screen over the sheet: newest in-window slot wins, then back
//   [4] floating <-> anchor <-> sheet
//   [5] previews (not agent tabs) are never anchored
//   [6] tab closed / chat deleted / composer unmounted (the anchor has no off switch)
//   [7] "never out of a window while alive" over a random walk
//   [8] source guards: hiding rules, single move path, hooks, keep-alive untouched
//
// Run: swift WebViewWindowAnchorTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func src(_ p: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(p), encoding: .utf8)) ?? ""
}
let owner = src("Views/Chat/AIChatView/Support/WebViewPlacement.swift")
guard let b = owner.range(of: "// BEGIN WebViewPlacementPlan\n"),
      let e = owner.range(of: "// END WebViewPlacementPlan", range: b.upperBound..<owner.endIndex) else {
    print("❌ WebViewPlacementPlan block not found"); exit(1)
}

let program = "import Foundation\n" + owner[b.upperBound..<e.lowerBound] + #"""
var failures = 0
func check(_ label: String, _ ok: Bool) { print(ok ? "  ✅ \(label)" : "  ❌ \(label)"); if !ok { failures += 1 } }

print("[1] anchor placement")
var p = WebViewPlacementPlan()
p.registerTab("w0", chat: "A")
check("live tab, composer not mounted -> global anchor", p.target("w0") == .globalAnchor)
p.composerMounted("A")
check("composer of its chat mounted -> composer anchor", p.target("w0") == .composerAnchor("A"))
p.registerTab("w1", chat: "B")
check("another chat's tab (background chat) -> global anchor", p.target("w1") == .globalAnchor)
p.composerUnmounted("A")
check("chat A leaves the screen -> its tab moves to the global anchor", p.target("w0") == .globalAnchor)
p.composerMounted("A")

print("[2] sheet <-> anchor")
p.claim("w0", slot: 1, kind: .sheet, inWindow: false)
check("a sheet slot not yet in a window: stays on the anchor", p.target("w0") == .composerAnchor("A"))
p.slotWindowChanged(1, inWindow: true)
check("sheet in a window takes it", p.target("w0") == .slot(1))
p.claim("w0", slot: 1, kind: .sheet, inWindow: true)
check("re-claim from the same slot is a no-op", p.target("w0") == .slot(1) && p.entries["w0"]?.claims.count == 1)
p.slotWindowChanged(1, inWindow: false)
check("sheet leaves the window -> back on the anchor at once", p.target("w0") == .composerAnchor("A"))
p.releaseSlot(1)
check("sheet dismantled -> anchor, entry kept (tab alive)", p.target("w0") == .composerAnchor("A") && p.entries["w0"] != nil)

print("[3] full screen over the sheet")
p.claim("w0", slot: 2, kind: .sheet, inWindow: true)
p.claim("w0", slot: 3, kind: .sheet, inWindow: true)
check("newest in-window slot (full screen) wins", p.target("w0") == .slot(3))
p.slotWindowChanged(2, inWindow: false)
check("sheet hidden under the cover: still full screen", p.target("w0") == .slot(3))
p.releaseSlot(3)
check("cover closed, sheet still off window -> anchor (never nil)", p.target("w0") == .composerAnchor("A"))
p.slotWindowChanged(2, inWindow: true)
check("sheet back in the window -> sheet again", p.target("w0") == .slot(2))
p.releaseSlot(2)
check("sheet closed -> anchor", p.target("w0") == .composerAnchor("A"))

print("[4] floating <-> anchor <-> sheet")
p.claim("w0", slot: 4, kind: .floating, inWindow: true)
check("a floating window in a window takes it", p.target("w0") == .slot(4))
p.claim("w0", slot: 5, kind: .sheet, inWindow: true)
check("a sheet opened over it takes it (newer)", p.target("w0") == .slot(5))
p.claim("w0", slot: 4, kind: .floating, inWindow: true)
check("a SwiftUI update of the floating window does not steal it back", p.target("w0") == .slot(5))
p.releaseSlot(5)
check("sheet closed -> back in the floating window", p.target("w0") == .slot(4))
p.slotWindowChanged(4, inWindow: false)
check("floating window hidden (other chat) -> anchor", p.target("w0") == .composerAnchor("A"))
p.slotWindowChanged(4, inWindow: true)
check("floating window shown again -> floating", p.target("w0") == .slot(4))
p.releaseSlot(4)
check("floating window closed -> anchor", p.target("w0") == .composerAnchor("A"))

print("[5] previews are never anchored")
p.claim("pv", slot: 6, kind: .sheet, inWindow: true)
check("preview in its sheet", p.target("pv") == .slot(6))
p.slotWindowChanged(6, inWindow: false)
check("preview off window stays with its UI (old behaviour), not the anchor", p.target("pv") == .slot(6))
p.claim("pv", slot: 7, kind: .floating, inWindow: true)
check("preview -> floating window", p.target("pv") == .slot(7))
p.releaseSlot(6); p.releaseSlot(7)
check("preview released everywhere -> none, forgotten", p.target("pv") == .none && p.entries["pv"] == nil)
check("preview never wants the anchor", !p.wantsAnchor("pv"))

print("[6] closed / deleted / switch off")
p.claim("w1", slot: 8, kind: .sheet, inWindow: true)
p.tabGone("w1")
check("closed tab still shown by a sheet stays there", p.target("w1") == .slot(8))
p.releaseSlot(8)
check("closed tab released -> none, forgotten", p.target("w1") == .none && p.entries["w1"] == nil)
p.registerTab("w2", chat: "B")
p.tabGone("w2")
check("closed tab on the anchor -> none, forgotten", p.target("w2") == .none && p.entries["w2"] == nil)
p.claim("w0", slot: 9, kind: .sheet, inWindow: true)
check("a sheet still takes a live tab", p.target("w0") == .slot(9))
p.releaseSlot(9)
check("released by the sheet -> back on the anchor", p.target("w0") == .composerAnchor("A"))
p.chatDeleted("A")
check("chat deleted -> none", p.target("w0") == .none)
p.registerTab("w3", chat: "A")
check("a deleted chat's pool never anchors again", p.target("w3") == .none)
p.registerTab("w4", chat: "C")
p.forget("w4")
check("forget drops the entry", p.entries["w4"] == nil)

print("[7] never out of a window while alive (random walk)")
var rng = SystemRandomNumberGenerator()
var q = WebViewPlacementPlan()
q.registerTab("t", chat: "X")
var openSlots: [Int: Bool] = [:]
var nextSlot = 100
var violations = 0
for _ in 0..<5000 {
    switch Int.random(in: 0..<6, using: &rng) {
    case 0:
        nextSlot += 1
        let inWin = Bool.random(using: &rng)
        q.claim("t", slot: nextSlot, kind: Bool.random(using: &rng) ? .sheet : .floating, inWindow: inWin)
        openSlots[nextSlot] = inWin
    case 1:
        if let s = openSlots.keys.randomElement(using: &rng) { q.releaseSlot(s); openSlots[s] = nil }
    case 2:
        if let s = openSlots.keys.randomElement(using: &rng) {
            let w = Bool.random(using: &rng); q.slotWindowChanged(s, inWindow: w); openSlots[s] = w
        }
    case 3: q.composerMounted("X")
    case 4: q.composerUnmounted("X")
    default:
        if let s = openSlots.keys.randomElement(using: &rng) { q.claim("t", slot: s, kind: .sheet, inWindow: openSlots[s]!) }
    }
    if !q.isInWindowTarget("t") { violations += 1 }
    if case .slot(let s) = q.target("t"), openSlots[s] != true { violations += 1 }
}
check("5000 steps: the live tab always targets an in-window container (\(violations) violations)", violations == 0)

print("[8] source guards")
let pool = src("Agent/BrowserUse/BrowserTabPool.swift")
let floating = src("Views/Chat/AIChatView/Floating/FloatingWebContent.swift")
let browserWebView = src("Agent/BrowserUse/BrowserWebView.swift")
let preview = src("Views/Chat/WebPreviewSheet.swift")
let composer = src("Views/Chat/AIChatView/AIChatView+ComposerControls.swift")
let sheet = src("Agent/BrowserUse/BrowserSheetView.swift")
let settings = src("Agent/BrowserUse/BrowserManagementView.swift")
let deletion = src("Agent/Chat/ChatStore+SessionDeletion.swift")
let audio = src("Shared/Platform/AudioSessionPlatform.swift")
let bka = src("Agent/Background/BackgroundKeepAliveManager.swift")
let ownerSrc = src("Views/Chat/AIChatView/Support/WebViewPlacement.swift")
check("anchor host: 1x1, clipsToBounds, alpha 0.01",
      ownerSrc.contains("static let side: CGFloat = 1") && ownerSrc.contains("clipsToBounds = true")
      && ownerSrc.contains("static let hiddenAlpha: CGFloat = 0.01") && ownerSrc.contains("alpha = Self.hiddenAlpha"))
check("anchor host: no isHidden, no alpha 0", !ownerSrc.contains("isHidden = true") && !ownerSrc.contains("alpha = 0\n"))
check("anchor host: no touches, not accessible",
      ownerSrc.contains("isUserInteractionEnabled = false") && ownerSrc.contains("isAccessibilityElement = false")
      && ownerSrc.contains("accessibilityElementsHidden = true"))
check("anchored web view keeps its size: only the origin is set, autoresizing off",
      ownerSrc.contains("webView.frame.origin = .zero") && ownerSrc.contains("webView.autoresizingMask = []")
      && !ownerSrc.contains("webView.frame = host.bounds") && !ownerSrc.contains("width: 1, height: 1)\n        webView"))
check("parked web view ignores the window's safe area (viewport height unchanged), restored on leave",
      ownerSrc.contains("webView.scrollView.contentInsetAdjustmentBehavior = .never")
      && ownerSrc.contains("record.savedInsetBehavior = webView.scrollView.contentInsetAdjustmentBehavior")
      && ownerSrc.components(separatedBy: "restoreInsets(webView, record: record)").count == 3)
check("one move path: addSubview of a web view appears once in the owner",
      ownerSrc.components(separatedBy: "container.addSubview(webView)").count == 2
      && ownerSrc.components(separatedBy: "addSubview(").count == 2)
// [FEAT-261108-03 G10] The floating window has no web container any more:
// its page is shown by the reopened sheet's slot.
check("floating window has no own move path any more",
      !floating.contains("addSubview(") && !floating.contains("removeFromSuperview()")
      && !floating.contains("class FloatingWebContainer")
      && floating.contains("WebViewPlacement.shared.releaseAllSlots(of: holder.webView)"))
check("browser sheet / previews are slots of the owner",
      browserWebView.contains("WebViewSlotView(kind: .sheet, webView: manager.webView)")
      && browserWebView.contains("WebViewPlacement.shared.release(uiView)")
      && preview.contains("WebViewSlotView(kind: .sheet, webView: webView)")
      && !preview.contains("func makeUIView(context: Context) -> WKWebView { webView }"))
check("composer hosts the anchor under + and / (background, no hit testing, hidden from a11y)",
      composer.contains("BrowserTabAnchorSlot(pool: vm.browserTabPool)") && composer.contains(".allowsHitTesting(false)")
      && composer.contains(".accessibilityHidden(true)") && composer.contains(".background(alignment: .bottomLeading)"))
check("global host lives in the main window, not the floating overlay window",
      ownerSrc.contains("!($0 is FloatingHostWindow)") && ownerSrc.contains("window.insertSubview(host, at: 0)"))
check("pool registers, syncs before each action and probes before/after/dead",
      pool.contains("WebViewPlacement.shared.registerPool(self)") && pool.contains("WebViewPlacement.shared.poolDidDeinit()")
      && pool.contains("anchorProbe(manager: manager, tabId: targetId, phase: \"before\"")
      && pool.contains("anchorProbe(manager: manager, tabId: targetId, phase: \"after\"")
      && pool.contains("anchorProbe(manager: manager, tabId: targetId, phase: \"dead\""))
check("pool hooks are iOS-only (the pool also builds for MinisMac)",
      pool.components(separatedBy: "#if os(iOS)").count >= 5)
check("probe reads SPI flags only via responds(to:) + KVC, Debug only",
      ownerSrc.contains("webView.responds(to: NSSelectorFromString(name))") && ownerSrc.contains("\"_isBackground\"")
      && ownerSrc.contains("\"_isSuspended\"") && ownerSrc.contains("\"_webProcessIsResponsive\"")
      && ownerSrc.contains("UIApplication.shared.applicationState"))
check("sheet restore uses 'shown in a slot', not window == nil",
      sheet.contains("WebViewPlacement.shared.isShownInSlot(tab.manager.webView)")
      && !sheet.contains("tab.manager.webView.window == nil"))
// [FEAT-261108-07] The anchor is always on: no settings switch, no key, no off path.
check("no switch: no setting, no key, no off path in the plan or the owner",
      !settings.contains("Keep Agent Tabs in Window") && !settings.contains("WebViewPlacement")
      && !ownerSrc.contains("keepAgentTabsInWindow") && !ownerSrc.contains("anchorEnabled")
      && !ownerSrc.contains("setAnchorEnabled") && !ownerSrc.contains("[WebAnchor] switch")
      && !ownerSrc.contains("switchOff"))
check("chat deletion detaches its tabs", deletion.contains("WebViewPlacement.shared.chatDeleted(sessionId: id)"))
check(".backgroundKeepAlive untouched", audio.contains("case backgroundKeepAlive = 0")
      && bka.contains("AudioSessionCoordinator.shared.begin(.backgroundKeepAlive)")
      && bka.contains("AudioSessionCoordinator.shared.end(.backgroundKeepAlive)"))
check("no audio injected into pages", !ownerSrc.contains("<audio") && !ownerSrc.contains("AudioContext"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
"""#
// The guards read the sources from the generated program too.
let header = """
let iosRoot = URL(fileURLWithPath: "\(iosRoot.path)/")
func src(_ p: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(p), encoding: .utf8)) ?? ""
}

"""
let finalProgram = "import Foundation\n" + header + program.dropFirst("import Foundation\n".count)
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("webanchor-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! finalProgram.write(to: file, atomically: true, encoding: .utf8)
let run = Process()
run.executableURL = URL(fileURLWithPath: "/usr/bin/env")
run.arguments = ["swift", file.path]
try! run.run()
run.waitUntilExit()
exit(run.terminationStatus)
