// Tests for [FIX-261102-06]: a local page keeps its file access in fullscreen,
// page errors reach the app log, and a page that takes over touches gets them.
// Standalone: `swift WebPreviewGestureTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ l: String, _ ok: Bool) {
    if ok { print("  ✅ \(l)") } else { print("  ❌ \(l)"); failures += 1 }
}
let root = FileManager.default.currentDirectoryPath + "/../../"
func src(_ p: String) -> String { (try? String(contentsOfFile: root + p, encoding: .utf8)) ?? "" }
let chat = src("Views/Chat/AIChatView/AIChatView.swift")
let sheet = src("Views/Chat/WebPreviewSheet.swift")
let media = src("Views/Chat/MinisMediaViews.swift")
check("sources readable", !chat.isEmpty && !sheet.isEmpty && !media.isEmpty)

print("▶️  fullscreen")
check("localness comes from the URL, not a @State only the cover reads",
      chat.contains("let wasLocal = url.isFileURL") && !chat.contains("fullBrowserIsLocal"))

print("▶️  the page script")
check("runs before the page, in frames too",
      sheet.contains("WKUserScript(source: WebPreviewPageScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: false)"))
check("errors: console.error, load failures (capturing), rejections, capped",
      sheet.contains("console.error = function") && sheet.contains("}, true);\n    addEventListener('unhandledrejection'")
      && sheet.contains("logged >= 50"))
check("a claim needs something the browser honours: not a pointer listener alone",
      sheet.contains("type === 'touchmove' || type === 'touchstart'") && sheet.contains("=== 'none'")
      && !sheet.contains("type === 'pointerdown'") && !sheet.contains("type === 'pointermove'"))

print("▶️  the native side")
check("the claim is read synchronously and is per page",
      sheet.contains("private(set) var pageOwnsGestures = false")
      && sheet.contains("if pageOwnsGestures { setPageOwnsGestures(false) }"))
check("back / forward swipes step aside", sheet.contains("webView.allowsBackForwardNavigationGestures = !owns"))
check("both previews arbitrate their dismiss pan with the same rules",
      media.contains("WebViewDismissArbiterGate(holder: holder)") && sheet.contains("WebViewDismissArbiterGate(holder: holder)\n")
      && sheet.contains("SheetPullRules.allowsDismiss("))
check("a pull that starts off the page (the nav bar) keeps the system's own answer",
      sheet.contains("if webView.bounds.contains(loc), !allowsDismiss(webView: webView) {"))
check("each touch starts unknown, before it can reach the page",
      sheet.contains("if gestureRecognizer === dismissPan { holder?.noteTouchBegan() }"))

print("▶️  the page's answer for a touch")
check("reported from the capture phase of the touch itself, passive",
      sheet.contains("add.call(window, 'touchstart', reportTouch, { capture: true, passive: true })")
      && sheet.contains("add.call(window, 'pointerdown', reportTouch, { capture: true, passive: true })"))
check("the top document's scroller is left to the scroll view", sheet.contains("window === window.top ? document.scrollingElement : null"))

print("▶️  SheetPullRules (the real code)")
guard let s = sheet.range(of: "// BEGIN SheetPullRules"), let e = sheet.range(of: "// END SheetPullRules") else {
    print("❌ SheetPullRules not found"); exit(1)
}
let harness = "import CoreGraphics\n" + sheet[s.lowerBound..<e.lowerBound] + #"""

typealias R = SheetPullRules
func p(_ k: String, _ v: Bool) { print("\(k)=\(v)") }
let down = R.Pull(velocityX: 10, velocityY: 300, movedX: 0, movedY: 4)
let up = R.Pull(velocityX: 0, velocityY: -300, movedX: 0, movedY: -4)
let side = R.Pull(velocityX: 400, velocityY: 100, movedX: 8, movedY: 1)
func allow(owns: Bool = false, _ d: R.Pull = down, y: CGFloat = 0, inset: CGFloat = 0, inner: Bool? = false) -> Bool {
    R.allowsDismiss(pageOwnsGestures: owns, direction: d, contentOffsetY: y, adjustedTopInset: inset, touchInScrolledContainer: inner)
}
p("ownsVetoes", !allow(owns: true) && !allow(owns: true, y: -5))
p("topPullDismisses", allow())
p("insetTop", allow(y: -44, inset: 44))
p("overscrolled", allow(y: -80, inset: 44))
p("tolerance", allow(y: 1) && !allow(y: 1.5))
p("toleranceInset", allow(y: -43, inset: 44) && !allow(y: -42, inset: 44))
p("midPageVetoes", !allow(y: 300))
p("upVetoes", !allow(up))
p("sideVetoes", !allow(side))
p("innerVetoes", !allow(inner: true))
p("unknownVetoes", !allow(inner: nil))
p("zeroVelocityUsesDistance", R.Pull(velocityX: 0, velocityY: 0, movedX: 1, movedY: 6).isDownward
    && !R.Pull(velocityX: 0, velocityY: 0, movedX: 0, movedY: -6).isDownward
    && !R.Pull(velocityX: 0, velocityY: 0, movedX: 0, movedY: 0).isDownward)
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("wpg-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift"); try! harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let pr = Process(); pr.executableURL = URL(fileURLWithPath: exe); pr.arguments = args
    let pipe = Pipe(); pr.standardOutput = pipe; pr.standardError = pipe
    try! pr.run()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    pr.waitUntilExit()
    return (pr.terminationStatus, out)
}
let bin = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-o", bin, main.path])
check("compiles on its own", cs == 0)
if cs != 0 { print(cout.split(separator: "\n").filter { $0.contains("error") }.prefix(5).joined(separator: "\n")); exit(1) }
let (_, o) = run(bin, [])
func ok(_ k: String) -> Bool { o.contains("\(k)=true") }
check("1. a page that owns its gestures keeps them, at the top too", ok("ownsVetoes"))
check("2. down at the top with nothing scrolled under the finger closes the sheet",
      ok("topPullDismisses") && ok("insetTop") && ok("overscrolled"))
check("   the top allows 1 pt of slack, inset or not", ok("tolerance") && ok("toleranceInset"))
check("3. mid-page is the page's", ok("midPageVetoes"))
check("3. up and sideways are the page's", ok("upVetoes") && ok("sideVetoes"))
check("3. an inner scroller away from its top is the page's", ok("innerVetoes"))
check("no answer from the page yet: the page's", ok("unknownVetoes"))
check("direction falls back to the distance at a zero velocity", ok("zeroVelocityUsesDistance"))

print(failures == 0 ? "\n🎉 all checks passed" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
