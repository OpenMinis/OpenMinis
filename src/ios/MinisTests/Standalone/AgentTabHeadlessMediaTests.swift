#!/usr/bin/env swift
// [FIX-261108-06] An agent browser tab nobody is looking at behaves like a
// headless browser: no sound, no video, no Picture in Picture, no full-window
// player over the app. Reported on muse.ai: the agent's click let a video
// autoplay inside the app, it filled the window, and a black PiP appeared once
// Minis went to the background.
//
//   [1] HeadlessMediaRule from the shipping WebViewPlacementPlan block, driven
//       by the real plan over a random walk: every suspend has its resume,
//       a forgotten tab ends resumed, previews are never touched
//   [2] the shipping user script in JavaScriptCore over a stub DOM: play()
//       resolves without playing and never throws, media is muted and loses
//       autoplay (also added later / already playing), full screen is a no-op,
//       the switch needs the token, lifting gives everything back
//   [3] source guards: agent-tab config only, the owner is the one caller,
//       navigation re-sends the state, the probe reports the media state, no
//       audio injected, .backgroundKeepAlive untouched, no settings switch
//
// Run: swift AgentTabHeadlessMediaTests.swift
import Foundation
import JavaScriptCore

var failures = 0
func check(_ label: String, _ ok: Bool) { print(ok ? "  ✅ \(label)" : "  ❌ \(label)"); if !ok { failures += 1 } }
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func src(_ p: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(p), encoding: .utf8)) ?? ""
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let owner = src("Views/Chat/AIChatView/Support/WebViewPlacement.swift")
let manager = src("Agent/BrowserUse/BrowserUseManager.swift")

// MARK: [1] pairing over the real plan

print("[1] suspend / resume pairing (real WebViewPlacementPlan + HeadlessMediaRule)")
guard let b = owner.range(of: "// BEGIN WebViewPlacementPlan\n"),
      let e = owner.range(of: "// END WebViewPlacementPlan", range: b.upperBound..<owner.endIndex) else {
    print("❌ WebViewPlacementPlan block not found"); exit(1)
}
let harness = #"""
struct Rng { var s: UInt64; mutating func next(_ n: Int) -> Int { s = s &* 6364136223846793005 &+ 1442695040888963407; return Int((s >> 33) % UInt64(n)) } }
func out(_ k: String, _ v: Any) { print("R \(k)=\(v)") }
// The owner's loop: one Bool per web view, a call only on a change.
var p = WebViewPlacementPlan()
var suspended: [String: Bool] = [:]
var calls: [String: [Bool]] = [:]
var agent: Set<String> = []
var pairingBroken = false, visibleSuspended = false, hiddenPlaying = false, previewTouched = false
func apply(_ k: String) {
    let forgotten = p.entries[k] == nil
    let t = p.target(k)
    let want = HeadlessMediaRule.shouldSuspend(isAgentTab: agent.contains(k), target: t, forgotten: forgotten)
    if let next = HeadlessMediaRule.transition(current: suspended[k] ?? false, desired: want) {
        if let last = calls[k]?.last, last == next { pairingBroken = true }
        if calls[k] == nil && next == false { pairingBroken = true }
        calls[k, default: []].append(next)
        suspended[k] = next
        if !agent.contains(k) { previewTouched = true }
    }
    let now = suspended[k] ?? false
    if case .slot = t, now { visibleSuspended = true }
    if agent.contains(k), !forgotten, !now { if case .slot = t {} else { hiddenPlaying = true } }
    if forgotten { suspended[k] = nil }   // the record is dropped
}
var rng = Rng(s: 42)
let tabs = ["t0", "t1", "t2"], previews = ["p0", "p1"]
for k in tabs { agent.insert(k); p.registerTab(k, chat: ["A", "B"][rng.next(2)]); apply(k) }
for _ in 0..<4000 {
    let k = (tabs + previews)[rng.next(5)]
    // A few slot ids, reused, so claims are also released and moved.
    switch rng.next(9) {
    case 0, 1: p.claim(k, slot: 100 + rng.next(4), kind: rng.next(2) == 0 ? .sheet : .floating, inWindow: rng.next(3) > 0)
    case 2: p.releaseSlot(100 + rng.next(4))
    case 3: p.slotWindowChanged(100 + rng.next(4), inWindow: rng.next(2) == 0)
    case 4: p.composerMounted(["A", "B"][rng.next(2)])
    case 5: p.composerUnmounted(["A", "B"][rng.next(2)])
    case 6: if agent.contains(k), rng.next(4) == 0 { p.tabGone(k) }
    case 7: if agent.contains(k), p.entries[k] == nil { p.registerTab(k, chat: ["A", "B"][rng.next(2)]) }
    default: if rng.next(400) == 0 { p.chatDeleted(["A", "B"][rng.next(2)]) }
    }
    for x in tabs + previews { apply(x) }
}
for k in tabs { p.tabGone(k); p.forget(k); apply(k) }
out("pairingBroken", pairingBroken)
out("visibleSuspended", visibleSuspended)
out("hiddenPlaying", hiddenPlaying)
out("previewTouched", previewTouched)
out("endsResumed", tabs.allSatisfy { calls[$0]?.last != true })
out("evenCalls", tabs.allSatisfy { (calls[$0]?.count ?? 0) % 2 == 0 })
out("exercised", tabs.reduce(0) { $0 + (calls[$1]?.count ?? 0) })
out("rule.preview", HeadlessMediaRule.shouldSuspend(isAgentTab: false, target: .globalAnchor, forgotten: false))
out("rule.anchor", HeadlessMediaRule.shouldSuspend(isAgentTab: true, target: .composerAnchor("A"), forgotten: false))
out("rule.offWindow", HeadlessMediaRule.shouldSuspend(isAgentTab: true, target: .none, forgotten: false))
out("rule.slot", HeadlessMediaRule.shouldSuspend(isAgentTab: true, target: .slot(1), forgotten: false))
out("rule.forgotten", HeadlessMediaRule.shouldSuspend(isAgentTab: true, target: .none, forgotten: true))
out("rule.same", HeadlessMediaRule.transition(current: true, desired: true) == nil)
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("headless_media_\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let mainFile = tmp.appendingPathComponent("main.swift")
try! ("import Foundation\n" + owner[b.upperBound..<e.lowerBound] + "\n" + harness).write(to: mainFile, atomically: true, encoding: .utf8)
let exe = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-swift-version", "5", mainFile.path, "-o", exe])
guard cs == 0 else { print("❌ compile failed\n\(cout)"); exit(1) }
var r: [String: String] = [:]
for line in run(exe, []).1.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}
check("rule: a preview is never suspended", r["rule.preview"] == "false")
check("rule: an agent tab on the anchor or off every window is suspended",
      r["rule.anchor"] == "true" && r["rule.offWindow"] == "true")
check("rule: an agent tab in a visible container plays", r["rule.slot"] == "false")
check("rule: a forgotten tab ends resumed; no change -> no call", r["rule.forgotten"] == "false" && r["rule.same"] == "true")
check("random walk exercised the switch (\(r["exercised"] ?? "?") calls)", Int(r["exercised"] ?? "0") ?? 0 > 20)
check("calls strictly alternate, starting with a suspend", r["pairingBroken"] == "false")
check("every suspend has its resume once the tabs are gone", r["endsResumed"] == "true" && r["evenCalls"] == "true")
check("never suspended while a visible container shows it", r["visibleSuspended"] == "false")
check("never unsuspended while hidden", r["hiddenPlaying"] == "false")
check("previews never touched", r["previewTouched"] == "false")

// MARK: [2] the user script

print("[2] user script (shipping source in JavaScriptCore, stub DOM)")
guard let s0 = manager.range(of: "static let headlessMediaScriptSource = \"\"\"\n"),
      let s1 = manager.range(of: "\n    \"\"\"", range: s0.upperBound..<manager.endIndex) else {
    print("❌ headlessMediaScriptSource not found"); exit(1)
}
let token = "TESTTOKEN"
let script = manager[s0.upperBound..<s1.lowerBound].split(separator: "\n", omittingEmptySubsequences: false)
    .map { $0.hasPrefix("    ") ? String($0.dropFirst(4)) : String($0) }.joined(separator: "\n")
    .replacingOccurrences(of: "__MINIS_MEDIA_TOKEN__", with: token)
check("the script has no backslash escapes to lose in a Swift string", !script.contains("\\"))
let stub = """
var calls = { play: 0, fs: 0, wfs: 0, enter: 0 };
function Element() {}
Element.prototype.requestFullscreen = function () { calls.fs++; throw new Error('native fs'); };
Element.prototype.webkitRequestFullscreen = function () { calls.wfs++; };
function HTMLMediaElement(tag) { this.tag = tag; this.muted = false; this.autoplay = true; this.paused = true; this.nodeType = 1; }
HTMLMediaElement.prototype = Object.create(Element.prototype);
HTMLMediaElement.prototype.play = function () { calls.play++; this.paused = false; return Promise.resolve('real'); };
HTMLMediaElement.prototype.pause = function () { this.paused = true; };
function HTMLVideoElement() { HTMLMediaElement.call(this, 'video'); }
HTMLVideoElement.prototype = Object.create(HTMLMediaElement.prototype);
HTMLVideoElement.prototype.webkitEnterFullscreen = function () { calls.enter++; throw new Error('native enter'); };
var elems = [];
var docListeners = {};
var moCallback = null;
function MutationObserver(cb) { moCallback = cb; this.observe = function () {}; }
var document = {
  addEventListener: function (t, f) { docListeners[t] = f; },
  getElementsByTagName: function (t) { return elems.filter(function (x) { return x.tag === t; }); },
  querySelectorAll: function () { return elems.slice(); }
};
var window = this;
window.top = window; window.parent = window; window.frames = [];
window.addEventListener = function () {};
window.postMessage = function () {};
var v1 = new HTMLVideoElement(); elems.push(v1);
var pageMuted = new HTMLVideoElement(); pageMuted.muted = true; elems.push(pageMuted);
var out = {};
"""
let ctx = JSContext()!
var jsError: String?
ctx.exceptionHandler = { _, ex in jsError = ex?.toString() }
ctx.evaluateScript(stub)
ctx.evaluateScript(script)
ctx.evaluateScript(script)   // a second injection (frame re-run) is a no-op
check("installs without an error, twice", jsError == nil)
@discardableResult func js(_ s: String) -> JSValue { ctx.evaluateScript(s) }
js("var p1 = v1.play(); out.isPromise = (p1 instanceof Promise); p1.then(function (x) { out.resolved = (x === undefined); });")
check("headless play() returns a Promise and does not throw", js("out.isPromise").toBool() && jsError == nil)
check("…that resolves", js("out.resolved === true").toBool())
check("…without really playing", js("calls.play === 0 && v1.paused").toBool())
check("…and the element is muted, autoplay off", js("v1.muted && !v1.autoplay").toBool())
js("var fr = v1.requestFullscreen(); out.fsPromise = fr instanceof Promise; v1.webkitRequestFullscreen(); v1.webkitEnterFullscreen();")
check("requestFullscreen / webkitRequestFullscreen / webkitEnterFullscreen: no-op, no throw",
      jsError == nil && js("out.fsPromise && calls.fs === 0 && calls.wfs === 0 && calls.enter === 0").toBool())
js("var v2 = new HTMLVideoElement(); elems.push(v2); moCallback([{ addedNodes: [v2] }]);")
check("an element added later is muted and loses autoplay", js("v2.muted && !v2.autoplay").toBool())
js("var v3 = new HTMLVideoElement(); v3.paused = false; docListeners.play({ target: v3 });")
check("an element that starts playing anyway is paused and muted", js("v3.paused && v3.muted").toBool())
js("window.__minisMediaSet('wrong', false); v1.play();")
check("the switch needs the token (page code cannot lift it)", js("calls.play === 0").toBool())
js("window.__minisMediaSet = null; delete window.__minisMediaSet;")
check("the page cannot replace or delete the switch", js("typeof window.__minisMediaSet === 'function'").toBool())
jsError = nil
js("window.__minisMediaSet('\(token)', false);")
check("lifted: elements it muted are unmuted, the page's own mute is kept",
      js("!v1.muted && !v2.muted && pageMuted.muted").toBool())
js("var p2 = v1.play(); p2.then(function (x) { out.real = x; });")
check("lifted: play() is the real one", js("calls.play === 1 && out.real === 'real'").toBool())
js("try { v1.webkitEnterFullscreen(); } catch (e) { out.enterThrew = true; }")
check("lifted: full screen is the real one", js("calls.enter === 1 && out.enterThrew === true").toBool())
js("window.__minisMediaSet('\(token)', true);")
check("headless again: what is playing is paused and muted", js("v1.paused && v1.muted").toBool())
check("no audio element or AudioContext in the script",
      !script.contains("<audio") && !script.contains("AudioContext") && !script.contains("new Audio")
      && !script.contains("createElement"))

// MARK: [3] source guards

print("[3] source guards")
func body(_ s: String, from a: String, to z: String) -> String {
    guard let r0 = s.range(of: a), let r1 = s.range(of: z, range: r0.upperBound..<s.endIndex) else { return "" }
    return String(s[r0.upperBound..<r1.lowerBound])
}
let factory = body(manager, from: "private static func makeWebView(", to: "return webView\n")
check("agent-tab config: no PiP, user action for all media, inline video, no element full screen, the script",
      factory.contains("#if os(iOS)\n")
      && factory.contains("config.allowsPictureInPictureMediaPlayback = false")
      && factory.contains("config.mediaTypesRequiringUserActionForPlayback = .all")
      && factory.contains("config.allowsInlineMediaPlayback = true")
      && factory.contains("config.preferences.isElementFullscreenEnabled = false")
      && factory.contains("config.userContentController.addUserScript(headlessMediaScript())"))
check("the script runs at document start in every frame",
      manager.contains("WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false)"))
let previewFiles = ["Views/Chat/WebPreviewSheet.swift", "Views/Chat/AIChatView/Floating/FloatingWebContent.swift",
                    "WebApp/WebAppWebViewController.swift"]
// (A floating preview pauses its OWN web view when it goes off screen; that is
// the preview's business and never an agent tab's, so it is not checked here.)
check("user-opened previews get neither the script nor the agent-tab media config",
      previewFiles.allSatisfy { let s = src($0); return !s.isEmpty && !s.contains("headlessMedia")
          && !s.contains("allowsPictureInPictureMediaPlayback") && !s.contains("isElementFullscreenEnabled = false") })
check("for agent tabs the owner is the only caller of setAllMediaPlaybackSuspended",
      owner.components(separatedBy: "setAllMediaPlaybackSuspended(").count - 1 == 1
      && !manager.contains("setAllMediaPlaybackSuspended(")
      && !src("Agent/BrowserUse/BrowserTabPool.swift").contains("setAllMediaPlaybackSuspended("))
check("its state is one Bool on the record, written only on a change",
      owner.contains("var mediaSuspended = false")
      && owner.components(separatedBy: "record.mediaSuspended = ").count - 1 == 1
      && owner.contains("guard let next = HeadlessMediaRule.transition(current: record.mediaSuspended, desired: desired) else { return }"))
check("every placement (also waiting for a container) updates it",
      owner.components(separatedBy: "updateMedia(webView, record: record, target: target, forgotten: forgotten").count - 1 == 2)
check("a log line per change", owner.contains("[WebAnchor] media suspended=\\(next) tab=\\(tab)"))
check("a new document gets the state again (commit and finish)",
      manager.components(separatedBy: "WebViewPlacement.shared.mediaNavigated(webView)").count - 1 == 2
      && manager.contains("didCommit navigation: WKNavigation!"))
check("the probe adds WebKit's media state (public API), and never waits forever",
      owner.contains("webView.requestMediaPlaybackState { media in") && owner.contains("media=timeout")
      && owner.contains("case .suspended: return \"suspended\""))
check(".backgroundKeepAlive untouched, no audio in the owner",
      !owner.contains("backgroundKeepAlive") && !owner.contains("<audio") && !owner.contains("AudioContext"))
check("no settings switch", !owner.contains("UserDefaults") && !owner.contains("AppStorage")
      && !body(manager, from: "// MARK: - Headless media", to: "// MARK: - Print Support").contains("UserDefaults"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
