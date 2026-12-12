// Tests for [FEAT-261108-03] phase 1, second delivery: the two missing
// entry points and two leftovers.
//   1. Pull down to float: the real FloatingPullRules block compiled on its
//      own (three outcomes, hint, the sheet's armed window), plus source
//      guards on the link / HTML preview sheets, the image preview and its
//      gallery pages, and the full-screen video player.
//   2. Long press "Floating Window" on a message link or image.
//   3. The floating window store exists from app launch (background
//      `minis-open --float` before any chat page).
//   4. Closing apple-player's modal video player ends its session.
// Standalone: `swift FloatingEntryPointsTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ l: String, _ ok: Bool) {
    if ok { print("  ✅ \(l)") } else { print("  ❌ \(l)"); failures += 1 }
}
let root = FileManager.default.currentDirectoryPath + "/../../"
func src(_ p: String) -> String { (try? String(contentsOfFile: root + p, encoding: .utf8)) ?? "" }
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let r1 = s.range(of: a), let r2 = s.range(of: b, range: r1.upperBound..<s.endIndex) else { return "" }
    return String(s[r1.lowerBound..<r2.lowerBound])
}
let layout = src("Views/Chat/AIChatView/Floating/FloatingWindowLayout.swift")
let floatingExt = src("Views/Chat/AIChatView/AIChatView+Floating.swift")
let factory = src("Views/Chat/AIChatView/Floating/FloatingContentFactory.swift")
let store = src("Views/Chat/AIChatView/Floating/FloatingWindowStore.swift")
let webSheet = src("Views/Chat/WebPreviewSheet.swift")
let media = src("Views/Chat/MinisMediaViews.swift")
let image = src("Views/Chat/Media/ImagePreview.swift")
let gallery = src("Views/Chat/Media/MessageImageGallery.swift")
let video = src("Views/Chat/Media/VideoPlayer.swift")
let coordinator = src("Views/Chat/Markdown/Bridge/SelectableMarkdownView+Coordinator.swift")
let app = src("MinisApp.swift")
let bridge = src("NativeOffloads/PlayerOffloadBridge.swift")
let catalog = src("Localizable.xcstrings")
check("sources readable", [layout, floatingExt, factory, store, webSheet, media, image, gallery, video,
                           coordinator, app, bridge, catalog].allSatisfy { !$0.isEmpty })

// MARK: 1. FloatingPullRules, compiled and run

print("▶️  FloatingPullRules (real code)")
guard let b = layout.range(of: "// BEGIN FloatingPullRules"), let e = layout.range(of: "// END FloatingPullRules") else {
    print("❌ FloatingPullRules block not found"); exit(1)
}
let probe = """
import CoreGraphics
import Foundation
\(layout[b.lowerBound..<e.lowerBound])
typealias R = FloatingPullRules
var out: [String] = []
func put(_ k: String, _ v: Any) { out.append("\\(k)=\\(v)") }
// iPhone height 932: threshold = max(200, 0.28*932 = 260.96)
put("th932", Int(R.floatThreshold(containerHeight: 932)))
put("th500", Int(R.floatThreshold(containerHeight: 500)))
put("short", R.outcome(pulled: 40, dismissThreshold: 80, containerHeight: 932, floatAllowed: true))
put("close", R.outcome(pulled: 150, dismissThreshold: 80, containerHeight: 932, floatAllowed: true))
put("float", R.outcome(pulled: 300, dismissThreshold: 80, containerHeight: 932, floatAllowed: true))
put("offLong", R.outcome(pulled: 600, dismissThreshold: 80, containerHeight: 932, floatAllowed: false))
put("offShort", R.outcome(pulled: 40, dismissThreshold: 80, containerHeight: 932, floatAllowed: false))
put("hNone", R.hint(pulled: 60, dismissThreshold: 80, containerHeight: 932, floatAllowed: true))
put("hKeep", R.hint(pulled: 150, dismissThreshold: 80, containerHeight: 932, floatAllowed: true))
put("hRel", R.hint(pulled: 300, dismissThreshold: 80, containerHeight: 932, floatAllowed: true))
put("hOff", R.hint(pulled: 300, dismissThreshold: 80, containerHeight: 932, floatAllowed: false))
let t0 = Date(timeIntervalSince1970: 1000)
put("armedNil", R.sheetDismissFloats(armedAt: nil, now: t0))
put("armedNow", R.sheetDismissFloats(armedAt: t0, now: t0.addingTimeInterval(0.4)))
put("armedOld", R.sheetDismissFloats(armedAt: t0, now: t0.addingTimeInterval(3)))
put("armedFuture", R.sheetDismissFloats(armedAt: t0, now: t0.addingTimeInterval(-1)))
print(out.joined(separator: "\\n"))
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("floating_pull_probe_\(getpid()).swift")
try! probe.write(to: tmp, atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swift", tmp.path]
let pipe = Pipe()
proc.standardOutput = pipe
proc.standardError = pipe
try! proc.run()
proc.waitUntilExit()
let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
try? FileManager.default.removeItem(at: tmp)
var r: [String: String] = [:]
for line in text.split(separator: "\n") {
    let parts = line.split(separator: "=", maxSplits: 1)
    if parts.count == 2 { r[String(parts[0])] = String(parts[1]) }
}
check("probe ran (exit \(proc.terminationStatus))", proc.terminationStatus == 0 && !r.isEmpty)
if proc.terminationStatus != 0 { print(text) }
check("float distance: 28% of a tall preview (932 pt -> 260)", r["th932"] == "260")
check("float distance never below 200 pt (500 pt preview)", r["th500"] == "200")
check("a short pull springs back", r["short"] == "stay")
check("a pull past the dismiss distance still closes", r["close"] == "dismiss")
check("a long pull floats", r["float"] == "float")
check("floating not allowed: the old two-way rule (long pull closes, short stays)",
      r["offLong"] == "dismiss" && r["offShort"] == "stay")
check("hint: nothing before the pull would close, keep pulling, then release",
      r["hNone"] == "none" && r["hKeep"] == "keepPulling" && r["hRel"] == "release")
check("hint: nothing when floating is not allowed", r["hOff"] == "none")
check("sheet: floats only on a dismissal within 1.5 s of an armed pull",
      r["armedNil"] == "false" && r["armedNow"] == "true" && r["armedOld"] == "false" && r["armedFuture"] == "false")

// MARK: 1b. where the rule is used (source guards)

print("▶️  pull down to float (source guards)")
let link = between(webSheet, "struct MinisLinkPreviewView: View", "\n}\n")
let html = between(media, "struct MinisHTMLPreviewView", "// BEGIN QuickLookSnapshot")
for (name, view, local) in [("link preview", link, "false"), ("HTML preview", html, "true")] {
    check("\(name): pull gate, hint, float when the sheet leaves after an armed pull",
          view.contains("@StateObject private var pull = FloatingSheetPullState()")
          && view.contains(".background(FloatingSheetPullGate(state: pull).frame(width: 0, height: 0))")
          && view.contains("FloatingPullHint(hint: pull.hint)")
          && view.contains(".onDisappear { if pull.consumeFloatOnDismiss() { floatAfterPull() } }")
          && view.contains("isLocalFile: \(local))\n        FloatingWindowStore.shared.openInActiveChat(content, after: 0.1)"))
    check("\(name): the close button disarms", view.contains("Button { pull.disarm(); dismiss() }"))
    // [FEAT-261108-03] vphone: a slow release past the float distance but
    // short of the system's own dismiss point sprang the sheet back and
    // nothing floated, under a "release" hint.
    check("\(name): a release that springs the sheet back floats through the button path",
          view.contains(".onAppear { pull.onArmedButStayed = { floatPage() } }"))
    check("\(name): the page-scroll arbitration is still installed", view.contains("WebViewDismissArbiterGate(holder: holder)"))
}
let gate = between(floatingExt, "final class FloatingSheetPullObserver", "\n}\n")
check("sheet pull gate only adds a target: never takes the pan's delegate",
      gate.contains("pan.addTarget(self, action: #selector(panned(_:)))")
      && !gate.contains(".delegate = ") && gate.contains("removeTarget(self"))
check("sheet pull gate: a scroll view is never taken for the sheet itself", gate.contains("if !(v is UIScrollView)"))
// [FEAT-261108-03] vphone: a pull started on page content drags the sheet
// by the page's scroll view pan, so the sheet pans alone saw nothing there.
check("sheet pull gate: listens to the sheet's pans and its scroll views' pans",
      gate.contains("sheet.forEach(listen)")
      && gate.contains("Self.scrollPans(inSheetOf: sheetContainer).forEach(listen)")
      && gate.contains("for delay in [0.0, 0.3, 1.0, 2.5, 5.0] {"))
check("sheet pull gate: the pull is how far the sheet moved, not a gesture's translation",
      gate.contains("lastPull = sheetY - restY")
      && gate.contains("releasePull = max(releasePull, lastPull)")
      && gate.contains("anchor.convert(CGPoint.zero, to: nil).y")
      && !gate.contains("gr.translation("))
check("sheet pull state: an armed release that did not dismiss floats once, after a short grace",
      floatingExt.contains("guard let self, self.armedAt == armed else { return }")
      && floatingExt.contains("self.onArmedButStayed?()")
      && floatingExt.contains("static let springBackGrace: TimeInterval = 0.4"))
check("sheet pull state: floats only when allowed at release",
      floatingExt.contains("let allowed = FloatingWindowStore.shared.canFloatInActiveChat"))
check("image preview: release decides stay / close / float; a cancelled pull never floats",
      image.contains("FloatingPullRules.outcome(pulled: pulled, dismissThreshold: dismissThreshold,")
      && image.contains("let outcome: FloatingPullRules.Outcome = gr.state == .ended")
      && image.contains("case .float:\n                onFloat?()"))
check("image preview: floating offered only when allowed",
      image.contains("onFloat: FloatingWindowStore.shared.canFloatInActiveChat ? { floatImage() } : nil"))
check("image preview: the hint is drawn in UIKit (no SwiftUI state mid-drag)",
      image.contains("private let floatHint = FloatingPullHintPill()")
      && image.contains("floatHint.show(FloatingPullRules.hint("))
check("gallery pages: same pull, the set at the current page",
      gallery.contains("onFloat: FloatingWindowStore.shared.canFloatInActiveChat ? { floatGallery() } : nil")
      && gallery.contains("onFloat: onFloat\n                )")
      && gallery.contains("FloatingImageContent(items: items, startIndex: currentIndex, aspect: aspect)"))
check("video player: release decides stay / close / float, springs back when it could not float",
      video.contains("switch FloatingPullRules.outcome(pulled: dragOffset,")
      && video.contains("case .float:\n                                floatVideo()")
      && video.contains("if !handedOff { withAnimation(.spring(response: 0.3)) { dragOffset = 0 } }")
      && video.contains("player != nil && FloatingWindowStore.shared.canFloatInActiveChat"))

// MARK: 2. long press

print("▶️  long press \"Floating Window\" (source guards)")
check("link menu (iOS 17+) adds the floating item",
      coordinator.contains("UIMenu(children: [copyAction, openAction] + MessageFloatingMenu.linkActions(for: url))"))
check("link menu (iOS 16 action sheet) adds it too",
      coordinator.contains("if MessageFloatingMenu.canFloat(URL) {"))
check("inline image menu adds it",
      coordinator.contains("+ MessageFloatingMenu.imageActions(image: image, source: source))"))
let menu = between(floatingExt, "enum MessageFloatingMenu", "\n}\n")
check("offered only when floating is allowed and the target can float, decided without making a window",
      menu.contains("store.canFloatInActiveChat\n            && FloatingContentFactory.canFloat(url, sessionId: store.activeSessionKey)")
      && menu.contains("guard FloatingWindowStore.shared.canFloatInActiveChat else { return [] }"))
let canFloat = between(factory, "static func canFloat(", "\n    }\n")
check("canFloat makes no web view and no player",
      !canFloat.isEmpty && !canFloat.contains("FloatingWebContent(") && !canFloat.contains("makePlayer"))
check("canFloat accepts what content(for:) accepts (web, image, HTML, audio, video)",
      ["minisImageExtensions", "minisHTMLExtensions", "minisAudioExtensions", "minisVideoExtensions",
       "resolveMinisFileURL(url: url, sessionId: sessionId)"].allSatisfy { canFloat.contains($0) })

// MARK: 3. store at launch

print("▶️  background --float before any chat page")
check("MinisApp creates the floating window store at launch",
      app.contains("FloatingWindowStore.installAtLaunch()") && store.contains("static func installAtLaunch() { _ = shared }"))
check("the store's init installs the broker's background float handler",
      between(store, "private init() {", "observers.append").contains("MinisOpenURLBroker.shared.deferredFloatHandler = "))

// MARK: 4. apple-player modal closed by the user

print("▶️  apple-player modal closed by the user")
let present = between(bridge, "private static func presentVideoUI(", "private static func topViewController")
check("video modal is a controller that reports its dismissal",
      present.contains("ModalPlayerHostingController(rootView: view)")
      && bridge.contains("guard isBeingDismissed || presentingViewController == nil else { return }"))
check("closing it ends the session like stop (UI already gone)",
      present.contains("endSession(current, label: \"modal-closed\", dismissUI: false)"))
check("not after a move into a floating window, nor after stop / chat gone",
      present.contains("!current.floatingHandoff") && present.contains("current.presenter === presenter")
      && between(bridge, "static func moveToFloatingWindow(", "// MARK: - UI Presentation").contains("session.floatingHandoff = true"))
check("the audio modal is unchanged (audio goes on in the global player by design)",
      between(bridge, "private static func presentAudioUI(", "private static func presentVideoUI(")
        .contains("let hostingVC = UIHostingController(rootView: view)"))

// MARK: localization

print("▶️  localization")
for key in ["Keep pulling for a floating window", "Release for a floating window"] {
    let entry = between(catalog, "\"\(key)\" : {", "\n    },\n")
    check("“\(key)” has zh-Hans, zh-Hant and ja", entry.contains("\"zh-Hans\"") && entry.contains("\"zh-Hant\"") && entry.contains("\"ja\""))
}

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
