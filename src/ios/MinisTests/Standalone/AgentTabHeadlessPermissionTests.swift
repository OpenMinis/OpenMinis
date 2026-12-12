#!/usr/bin/env swift
// [FIX-261109-08] A page in an agent browser tab nobody is looking at must not
// raise a permission prompt over the app (reported: the system location
// prompt appeared while the tab sat on the hidden anchor). Prompts are only
// allowed while the tab is in a visible container the user opened.
//
//   [1] PermissionLogThrottle from the shipping WebViewPlacementPlan block:
//       a page asking in a loop logs once per minute per (kind, origin,
//       decision), and the next line counts what was left out
//   [2] the shipping agent-tab script in JavaScriptCore with stub APIs:
//       headless geolocation / getUserMedia / getDisplayMedia /
//       requestPermission are answered "denied" without reaching the real
//       API (so WebKit caches nothing), reported once each; lifted, the real
//       API is called
//   [3] source guards: the three WKUIDelegate callbacks, deny when headless /
//       prompt when visible, from the same state as the media switch; the
//       reporter registered on every agent tab; previews untouched; host
//       only in the log; no settings switch
//
// Run: swift AgentTabHeadlessPermissionTests.swift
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
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return "" }
    return String(s[r0.upperBound..<r1.lowerBound])
}

let owner = src("Views/Chat/AIChatView/Support/WebViewPlacement.swift")
let manager = src("Agent/BrowserUse/BrowserUseManager.swift")

// MARK: [1]

print("[1] log throttle (shipping block)")
guard let b = owner.range(of: "// BEGIN WebViewPlacementPlan\n"),
      let e = owner.range(of: "// END WebViewPlacementPlan", range: b.upperBound..<owner.endIndex) else {
    print("❌ WebViewPlacementPlan block not found"); exit(1)
}
let harness = #"""
var t = PermissionLogThrottle()
var logged: [String] = []
// A watchPosition loop: every 2 s for 3 minutes, plus one other origin.
var s = 0.0
while s <= 180 {
    if let n = t.admit("geolocation|a.com|true", now: s) { logged.append("a@\(Int(s))+\(n)") }
    s += 2
}
if let n = t.admit("geolocation|b.com|true", now: 10) { logged.append("b@10+\(n)") }
if let n = t.admit("geolocation|a.com|false", now: 10) { logged.append("a-prompt@10+\(n)") }
print("R lines=\(logged.joined(separator: ","))")
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("headless_perm_\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let mainFile = tmp.appendingPathComponent("main.swift")
try! ("import Foundation\n" + owner[b.upperBound..<e.lowerBound] + "\n" + harness).write(to: mainFile, atomically: true, encoding: .utf8)
let exe = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-swift-version", "5", mainFile.path, "-o", exe])
guard cs == 0 else { print("❌ compile failed\n\(cout)"); exit(1) }
let lines = run(exe, []).1.split(separator: "\n").first { $0.hasPrefix("R lines=") }.map { String($0.dropFirst(8)) } ?? ""
check("91 requests in 3 minutes -> 4 lines (0, 60, 120, 180 s)", lines.hasPrefix("a@0+0,a@60+29,a@120+29,a@180+29"))
check("the line after a quiet minute counts what was left out (+29)", lines.contains("a@60+29"))
check("another origin or decision logs on its own", lines.contains("b@10+0") && lines.contains("a-prompt@10+0"))

// MARK: [2]

print("[2] agent-tab script, permissions (shipping source, stub APIs)")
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
var calls = { get: 0, watch: 0, clear: 0, gum: 0, gdm: 0, orient: 0, motion: 0 };
var reports = [];
var timers = [];
function setTimeout(f) { timers.push(f); return timers.length; }
function flush() { var t = timers; timers = []; t.forEach(function (f) { f(); }); }
function Element() {}
function HTMLMediaElement() {}
HTMLMediaElement.prototype = Object.create(Element.prototype);
HTMLMediaElement.prototype.play = function () { return Promise.resolve(); };
HTMLMediaElement.prototype.pause = function () {};
function Geolocation() {}
Geolocation.prototype.getCurrentPosition = function (ok) { calls.get++; ok({ coords: {} }); };
Geolocation.prototype.watchPosition = function () { calls.watch++; return 7; };
Geolocation.prototype.clearWatch = function () { calls.clear++; };
function MediaDevices() {}
MediaDevices.prototype.getUserMedia = function () { calls.gum++; return Promise.resolve('stream'); };
MediaDevices.prototype.getDisplayMedia = function () { calls.gdm++; return Promise.resolve('display'); };
var DeviceOrientationEvent = { requestPermission: function () { calls.orient++; return Promise.resolve('granted'); } };
var DeviceMotionEvent = { requestPermission: function () { calls.motion++; return Promise.resolve('granted'); } };
function MutationObserver() { this.observe = function () {}; }
var document = { addEventListener: function () {}, getElementsByTagName: function () { return []; },
                 querySelectorAll: function () { return []; } };
var window = this;
window.top = window; window.parent = window; window.frames = [];
window.addEventListener = function () {};
window.webkit = { messageHandlers: { minisHeadlessPermission: { postMessage: function (k) { reports.push(k); } } } };
var navigator = { geolocation: new Geolocation(), mediaDevices: new MediaDevices() };
var out = {};
"""
let ctx = JSContext()!
var jsError: String?
ctx.exceptionHandler = { _, ex in jsError = ex?.toString() }
@discardableResult func js(_ s: String) -> JSValue { ctx.evaluateScript(s) }
js(stub)
js(script)
check("installs without an error", jsError == nil)
js("""
navigator.geolocation.getCurrentPosition(function () { out.gotPosition = true; }, function (e) { out.geoErr = e.code; });
out.watchId = navigator.geolocation.watchPosition(function () { out.watchPos = true; }, function (e) { out.watchErr = e.code; });
navigator.geolocation.clearWatch(out.watchId);
out.geoSync = out.geoErr;
flush();
""")
check("headless getCurrentPosition: PERMISSION_DENIED (code 1), asynchronously, real API not called",
      js("out.geoSync === undefined && out.geoErr === 1 && !out.gotPosition && calls.get === 0").toBool())
check("headless watchPosition: denied once, a negative id, clearWatch of it is a no-op",
      js("out.watchErr === 1 && !out.watchPos && out.watchId < 0 && calls.watch === 0 && calls.clear === 0").toBool())
js("""
navigator.mediaDevices.getUserMedia({ video: true }).then(function () { out.gum = 'ok'; }, function (e) { out.gum = e.name; });
navigator.mediaDevices.getDisplayMedia({}).then(function () { out.gdm = 'ok'; }, function (e) { out.gdm = e.name; });
DeviceOrientationEvent.requestPermission().then(function (r) { out.orient = r; });
DeviceMotionEvent.requestPermission().then(function (r) { out.motion = r; });
""")
check("headless getUserMedia / getDisplayMedia: NotAllowedError, real API not called",
      js("out.gum === 'NotAllowedError' && out.gdm === 'NotAllowedError' && calls.gum === 0 && calls.gdm === 0").toBool())
check("headless motion / orientation requestPermission: 'denied', real API not called",
      js("out.orient === 'denied' && out.motion === 'denied' && calls.orient === 0 && calls.motion === 0").toBool())
check("each denial reported to the native reporter by kind",
      js("reports.join(',') === 'geolocation,geolocation,media,media,motion,motion'").toBool())
js("window.__minisMediaSet('\(token)', false);")
js("""
navigator.geolocation.getCurrentPosition(function () { out.gotPosition2 = true; }, function () {});
out.watchId2 = navigator.geolocation.watchPosition(function () {}, function () {});
navigator.geolocation.clearWatch(out.watchId2);
navigator.mediaDevices.getUserMedia({ audio: true }).then(function (s) { out.gum2 = s; });
DeviceMotionEvent.requestPermission().then(function (r) { out.motion2 = r; });
""")
check("visible: the real geolocation API is used (and its watch id cleared)",
      js("out.gotPosition2 && calls.get === 1 && out.watchId2 === 7 && calls.clear === 1").toBool())
check("visible: real getUserMedia / requestPermission, nothing reported",
      js("out.gum2 === 'stream' && out.motion2 === 'granted' && reports.length === 6").toBool())
check("no error anywhere", jsError == nil)

// MARK: [3]

print("[3] source guards")
let ui = between(manager, "// MARK: Permissions — prompt only where the user can see the page", "    #endif\n}")
check("three WKUIDelegate permission callbacks on the agent tab's delegate",
      ui.contains("requestGeolocationPermissionFor origin: WKSecurityOrigin")
      && ui.contains("requestMediaCapturePermissionFor origin: WKSecurityOrigin")
      && ui.contains("requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin"))
check("the geolocation callback is iOS 27+ (the public API's availability)",
      ui.contains("@available(iOS 27.0, *)\n    func webView(_ webView: WKWebView,\n                 requestGeolocationPermissionFor"))
check("all three decide through WebViewPlacement, by kind",
      ui.components(separatedBy: "decisionHandler(WebViewPlacement.shared.permissionDecision(kind: .").count - 1 == 3
      && ui.contains("kind: .geolocation") && ui.contains("kind: .media") && ui.contains("kind: .motion"))
check("headless -> .deny, visible -> .prompt", owner.contains("return headless ? .deny : .prompt"))
check("headless is the media switch's state (one source), unplaced counts as headless",
      owner.contains("guard let record = records[Self.key(webView)], record.webView === webView else { return true }\n        return record.mediaSuspended"))
check("the reporter is registered on every agent tab (static factory)",
      between(manager, "private static func makeWebView(", "return webView\n").contains("config.userContentController.add(HeadlessPermissionReporter.shared,"))
check("the log names the host only, never a URL",
      owner.contains("let host = message.frameInfo.securityOrigin.host")
      && owner.contains("[WebAnchor] permission kind=\\(kind.rawValue) origin=\\(origin) decision=")
      && !between(owner, "// MARK: Permissions (FIX-261109-08)", "/// A new document committed").contains(".url"))
let previews = ["Views/Chat/WebPreviewSheet.swift", "Views/Chat/AIChatView/Floating/FloatingWebContent.swift",
                "WebApp/WebAppWebViewController.swift"]
check("previews and web apps are untouched (no permission callbacks, no reporter)",
      previews.allSatisfy { let s = src($0); return !s.isEmpty && !s.contains("PermissionFor origin")
          && !s.contains("HeadlessPermissionReporter") && !s.contains("permissionDecision(") })
check("no settings switch", !between(owner, "// MARK: Permissions (FIX-261109-08)", "/// A new document committed").contains("UserDefaults")
      && !owner.contains("AppStorage"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
