#!/usr/bin/env swift
// [FIX-261109-11] An agent browser tab nobody is looking at must not put
// system UI over the app: file picker, print sheet, HTTP login, context menu /
// link preview, text selection UI, the Lockdown Mode notice, the clipboard
// paste prompt. Headless they are answered without UI; in a visible container
// the user opened they keep WebKit's usual flow.
//
//   [1] the shipping HeadlessUIGateRules block: the log throttle (10 s per
//       kind and origin, the next line counts what was left out), the HTTP
//       challenge matrix (credentials cancelled only while headless, server
//       trust never touched), touch UI on only when visible, host-only origin
//   [2] the shipping agent-tab script in JavaScriptCore with stub APIs:
//       headless a click on a file input is cancelled, showPicker on one does
//       nothing, clipboard read / readText reject NotAllowedError without the
//       real API, each reported; lifted, all pass through
//   [3] source guards: every callback asks the gate, the gate reads
//       WebViewPlacement's headless state (the media switch), the placement
//       applies the touch switches with the media switch, print / reporter /
//       popup preferences wired, previews and web apps untouched, JS dialogs
//       unchanged, no settings switch
//
// Run: swift AgentTabHeadlessUIGateTests.swift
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

let gate = src("Agent/BrowserUse/BrowserUseManager+HeadlessGate.swift")
let owner = src("Views/Chat/AIChatView/Support/WebViewPlacement.swift")
let manager = src("Agent/BrowserUse/BrowserUseManager.swift")

// MARK: [1]

print("[1] rules (shipping HeadlessUIGateRules block)")
guard let b = gate.range(of: "// BEGIN HeadlessUIGateRules\n"),
      let e = gate.range(of: "// END HeadlessUIGateRules", range: b.upperBound..<gate.endIndex) else {
    print("❌ HeadlessUIGateRules block not found"); exit(1)
}
let harness = #"""
var t = HeadlessUILogThrottle()
var logged: [String] = []
// A page retrying the file picker every second for 30 s, plus another origin and kind.
var s = 0.0
while s <= 30 {
    if let n = t.admit("file_picker|a.com", now: s) { logged.append("a@\(Int(s))+\(n)") }
    s += 1
}
if let n = t.admit("file_picker|b.com", now: 5) { logged.append("b@5+\(n)") }
if let n = t.admit("clipboard|a.com", now: 5) { logged.append("clip@5+\(n)") }
print("R lines=\(logged.joined(separator: ","))")
func d(_ m: String, _ h: Bool) -> String {
    switch HeadlessUIRule.authDisposition(method: m, headless: h) {
    case .cancelAuthenticationChallenge: return "cancel"
    case .performDefaultHandling: return "default"
    default: return "other"
    }
}
let creds = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM]
print("R credsHeadless=\(creds.map { d($0, true) }.joined(separator: ","))")
print("R credsVisible=\(creds.map { d($0, false) }.joined(separator: ","))")
print("R trust=\(d(NSURLAuthenticationMethodServerTrust, true)),\(d(NSURLAuthenticationMethodServerTrust, false))")
print("R clientCert=\(d(NSURLAuthenticationMethodClientCertificate, true))")
print("R negotiate=\(d(NSURLAuthenticationMethodNegotiate, true))")
print("R touch=\(HeadlessUIRule.touchUIEnabled(headless: true)),\(HeadlessUIRule.touchUIEnabled(headless: false))")
print("R origin=\(HeadlessUIRule.origin("example.com")),\(HeadlessUIRule.origin("")),\(HeadlessUIRule.origin(nil))")
print("R kinds=\(HeadlessUIKind.allCases.map(\.rawValue).joined(separator: ","))")
"""#
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("headless_ui_\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let mainFile = tmp.appendingPathComponent("main.swift")
try! ("import Foundation\n" + gate[b.upperBound..<e.lowerBound] + "\n" + harness).write(to: mainFile, atomically: true, encoding: .utf8)
let exe = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-swift-version", "5", mainFile.path, "-o", exe])
guard cs == 0 else { print("❌ compile failed\n\(cout)"); exit(1) }
var r: [String: String] = [:]
for line in run(exe, []).1.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}
check("31 retries in 30 s -> 4 lines (0, 10, 20, 30 s)", r["lines"]?.hasPrefix("a@0+0,a@10+9,a@20+9,a@30+9") == true)
check("another origin or kind logs on its own", r["lines"]?.contains("b@5+0") == true && r["lines"]?.contains("clip@5+0") == true)
check("headless Basic / Digest / NTLM: cancelled", r["credsHeadless"] == "cancel,cancel,cancel")
check("visible Basic / Digest / NTLM: default handling (as before)", r["credsVisible"] == "default,default,default")
check("server trust: default handling headless and visible (TLS unchanged)", r["trust"] == "default,default")
check("client certificate / Negotiate: not touched", r["clientCert"] == "default" && r["negotiate"] == "default")
check("link preview / text interaction: off headless, on visible", r["touch"] == "false,true")
check("origin is the host or '-'", r["origin"] == "example.com,-,-")
check("log kinds", r["kinds"] == "file_picker,print,http_auth,lockdown_notice,clipboard,keyboard")

// MARK: [2]

print("[2] agent-tab script, file picker and clipboard (shipping source, stub DOM)")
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
var calls = { picker: 0, read: 0, readText: 0 };
var reports = [];
var listeners = { click: [] };
function Element() {}
function HTMLMediaElement() {}
HTMLMediaElement.prototype = Object.create(Element.prototype);
HTMLMediaElement.prototype.play = function () { return Promise.resolve(); };
HTMLMediaElement.prototype.pause = function () {};
function HTMLInputElement(type) { this.type = type; }
HTMLInputElement.prototype = Object.create(Element.prototype);
HTMLInputElement.prototype.showPicker = function () { calls.picker++; };
function Clipboard() {}
Clipboard.prototype.read = function () { calls.read++; return Promise.resolve(['item']); };
Clipboard.prototype.readText = function () { calls.readText++; return Promise.resolve('pasted'); };
function MutationObserver() { this.observe = function () {}; }
var document = { addEventListener: function () {}, getElementsByTagName: function () { return []; },
                 querySelectorAll: function () { return []; } };
var window = this;
window.top = window; window.parent = window; window.frames = [];
window.addEventListener = function (type, f, capture) { if (listeners[type]) { listeners[type].push({ f: f, capture: capture }); } };
window.webkit = { messageHandlers: { minisHeadlessUI: { postMessage: function (k) { reports.push(k); } } } };
var navigator = { clipboard: new Clipboard() };
function click(target) {
  var ev = { target: target, defaultPrevented: false, preventDefault: function () { this.defaultPrevented = true; } };
  listeners.click.forEach(function (l) { l.f(ev); });
  return ev.defaultPrevented;
}
var out = {};
"""
let ctx = JSContext()!
var jsError: String?
ctx.exceptionHandler = { _, ex in jsError = ex?.toString() }
@discardableResult func js(_ s: String) -> JSValue { ctx.evaluateScript(s) }
js(stub)
js(script)
check("installs without an error", jsError == nil)
check("the click listener is in the capture phase (runs before the page's)",
      js("listeners.click.length === 1 && listeners.click[0].capture === true").toBool())
js("""
out.fileCancelled = click(new HTMLInputElement('file'));
out.upperCancelled = click(new HTMLInputElement('FILE'));
out.textCancelled = click(new HTMLInputElement('text'));
out.divCancelled = click({});
new HTMLInputElement('file').showPicker();
new HTMLInputElement('date').showPicker();
navigator.clipboard.readText().then(function () { out.rt = 'ok'; }, function (e) { out.rt = e.name; });
navigator.clipboard.read().then(function () { out.rd = 'ok'; }, function (e) { out.rd = e.name; });
""")
check("headless: a click on a file input is cancelled (any case), other clicks are not",
      js("out.fileCancelled && out.upperCancelled && !out.textCancelled && !out.divCancelled").toBool())
check("headless: showPicker on a file input does nothing; on a date input it passes through",
      js("calls.picker === 1").toBool())
check("headless: clipboard readText / read reject NotAllowedError, real API not called",
      js("out.rt === 'NotAllowedError' && out.rd === 'NotAllowedError' && calls.read === 0 && calls.readText === 0").toBool())
check("each answer reported by kind",
      js("reports.join(',') === 'file_picker,file_picker,file_picker,clipboard,clipboard'").toBool())
js("window.__minisMediaSet('\(token)', false);")
js("""
out.fileCancelled2 = click(new HTMLInputElement('file'));
new HTMLInputElement('file').showPicker();
navigator.clipboard.readText().then(function (t) { out.rt2 = t; });
""")
check("visible: the file input's click goes through, showPicker is the real one",
      js("!out.fileCancelled2 && calls.picker === 2").toBool())
check("visible: real clipboard read, nothing more reported",
      js("out.rt2 === 'pasted' && calls.readText === 1 && reports.length === 5").toBool())
js("window.__minisMediaSet('\(token)', true);")
js("out.fileCancelled3 = click(new HTMLInputElement('file'));")
check("headless again: cancelled again", js("out.fileCancelled3 === true").toBool())
check("no error anywhere", jsError == nil)

// MARK: [3]

print("[3] source guards")
check("the gate reads WebViewPlacement's headless state (the media switch), not its own",
      gate.contains("static func isHeadless(_ webView: WKWebView) -> Bool {\n        WebViewPlacement.shared.isHeadless(webView)\n    }")
      && owner.contains("return record.mediaSuspended"))
check("the placement applies the touch switches together with the media switch",
      between(owner, "private static func setHeadlessMedia(", "\n    }\n").contains("HeadlessUIGate.apply(webView, headless: on)"))
let cb = between(gate, "// MARK: - Delegate callbacks", "#endif")
check("context menu: no delegate method (it would replace WebKit's menu); link preview off while headless",
      !gate.contains("func webView(_ webView: WKWebView,\n                 contextMenuConfiguration")
      && !manager.contains("contextMenuConfigurationFor")
      && gate.contains("if webView.allowsLinkPreview != on { webView.allowsLinkPreview = on }"))
check("Lockdown notice: headless .askAgain, visible .showDefault",
      cb.contains("showLockdownModeFirstUseMessage message: String")
      && cb.contains("completionHandler(headless ? .askAgain : .showDefault)"))
check("HTTP challenge decided by the rule, no credential ever supplied",
      cb.contains("didReceive challenge: URLAuthenticationChallenge")
      && cb.contains("HeadlessUIRule.authDisposition(method: space.authenticationMethod, headless: headless)")
      && cb.contains("completionHandler(disposition, nil)") && !cb.contains("URLCredential("))
check("print: suppressed before the print controller when headless",
      between(manager, "private func presentPrintDialog() {", "// MARK: - Execute Action")
        .contains("if HeadlessUIGate.suppress(.print, in: webView, host: webView.url?.host) { return }\n        let printController"))
check("keyboard: an agent tab refuses first responder while headless, plain WKWebView when visible",
      gate.contains("HeadlessUIGate.isHeadless(self) ? false : super.canBecomeFirstResponder")
      && gate.contains("if HeadlessUIGate.suppress(.keyboard, in: self, host: url?.host) { return false }\n        return super.becomeFirstResponder()")
      && gate.contains("if headless { webView.endEditing(true) }"))
check("both agent-tab constructors (factory, popup) build an AgentTabWebView on iOS",
      manager.components(separatedBy: "AgentTabWebView(frame: CGRect(x: 0, y: 0, width: vp.width, height: vp.height), configuration: config").count - 1 == 2)
check("the reporter is registered on every agent tab (static factory)",
      between(manager, "private static func makeWebView(", "return webView\n").contains("config.userContentController.add(HeadlessUIReporter.shared,"))
check("a popup gets its own preferences (text interaction is switched per tab)",
      manager.contains("if let prefs = configuration.preferences.copy() as? WKPreferences {\n            configuration.preferences = prefs"))
check("the log names the host only, never a URL",
      gate.contains("[WebAnchor] ui suppressed kind=\\(kind.rawValue) origin=\\(origin) reason=headless")
      && !gate.contains("absoluteString") && !gate.contains("url?.description"))
check("JS dialogs still intercepted as before",
      manager.contains("recordInterceptedDialog(kind: .alert") && manager.contains("completionHandler(false)"))
let previews = ["Views/Chat/WebPreviewSheet.swift", "Views/Chat/AIChatView/Floating/FloatingWebContent.swift",
                "WebApp/WebAppWebViewController.swift"]
check("previews and web apps are untouched",
      previews.allSatisfy { let s = src($0); return !s.isEmpty && !s.contains("HeadlessUIGate") && !s.contains("HeadlessUIReporter") })
check("only the agent tab's delegate gets the callbacks", gate.contains("extension BrowserUseManager {"))
check("no settings switch", !gate.contains("UserDefaults") && !gate.contains("AppStorage"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
