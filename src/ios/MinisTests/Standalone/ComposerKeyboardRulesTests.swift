// [T-send-keyboard-stale-hardware] After iPhone Mirroring or a Bluetooth
// keyboard had been used once, sending a message no longer put the software
// keyboard away: the composer asked `GCKeyboard.coalesced != nil` to decide
// "a hardware keyboard is connected, keep the focus", and that object stays
// non-nil after the keyboard is gone. The decision now rests on whether the
// software keyboard is on screen (ComposerKeyboardRules, in
// AIChatView+Send.swift), with GCKeyboard only as a hint.
// [FIX-261103-06] GCKeyboard is gone: GameController's keyboard event path
// crashed on iPadOS 26.0.1. A hardware key reaching the composer is the sign.
//
// The rules block is cut out of the shipping file and compiled here.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift ComposerKeyboardRulesTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}

let send = source("Views/Chat/AIChatView/AIChatView+Send.swift")
let chat = source("Views/Chat/AIChatView/AIChatView.swift")
let app = source("MinisApp.swift")
guard let rules = between(send, "// BEGIN ComposerKeyboardRules", "// END ComposerKeyboardRules") else {
    print("❌ ComposerKeyboardRules block not found"); exit(1)
}

let harness = """
import Foundation
import CoreGraphics
\(rules)
func out(_ k: String, _ v: Any) { print("R \\(k)=\\(v)") }
let phone = CGRect(x: 0, y: 0, width: 393, height: 852)
let pad = CGRect(x: 0, y: 0, width: 1024, height: 1366)
func h(_ f: CGRect, _ s: CGRect) -> CGFloat { ComposerKeyboardRules.visibleHeight(keyboardFrame: f, screenBounds: s) }
func soft(_ f: CGRect, _ s: CGRect) -> Bool { ComposerKeyboardRules.isSoftwareKeyboard(visibleHeight: h(f, s)) }
// Frames as the system reports them.
out("phoneFull", soft(CGRect(x: 0, y: 516, width: 393, height: 336), phone))
out("phoneLandscape", soft(CGRect(x: 0, y: 233, width: 852, height: 160), CGRect(x: 0, y: 0, width: 852, height: 393)))
out("phoneHidden", soft(CGRect(x: 0, y: 852, width: 393, height: 336), phone))
out("phoneZero", soft(.zero, phone))
out("padShortcutBar", soft(CGRect(x: 0, y: 1297, width: 1024, height: 69), pad))
out("padShortcutBarOffscreenRest", soft(CGRect(x: 0, y: 1311, width: 1024, height: 400), pad))
out("padFloating", soft(CGRect(x: 300, y: 700, width: 320, height: 260), pad))
out("padFull", soft(CGRect(x: 0, y: 946, width: 1024, height: 420), pad))
// Hardware "in use": a hardware key reached the composer AND the software keyboard is not up.
func use(_ k: Bool, _ s: Bool) -> Bool { ComposerKeyboardRules.hardwareKeyboardInUse(hardwareKeySeen: k, softwareKeyboardVisible: s) }
out("inUse", "\\(use(true, false))/\\(use(true, true))/\\(use(false, false))/\\(use(false, true))")
// After a send: (softVisible, hardwareInUse) -> dismiss
func d(_ s: Bool, _ hw: Bool) -> Bool { ComposerKeyboardRules.dismissAfterSend(softwareKeyboardVisible: s, hardwareInUse: hw) }
out("dismiss", "\\(d(true, false))/\\(d(true, true))/\\(d(false, true))/\\(d(false, false))")
// [FIX-261027-32] Release the keyboard's room at send: (verticalBar, dismisses) -> release
func rel(_ v: Bool, _ d: Bool) -> Bool { ComposerKeyboardRules.releaseKeyboardRoomOnSend(usesVerticalBar: v, dismissesKeyboard: d) }
out("release", "\\(rel(true, true))/\\(rel(true, false))/\\(rel(false, true))/\\(rel(false, false))")
// End it? (focused, elapsed) at 0, just under, at and past the timeout
func end(_ f: Bool, _ e: Double) -> Bool { ComposerKeyboardRules.endKeyboardRoomRelease(inputFocused: f, elapsed: e) }
let t = ComposerKeyboardRules.sendReleaseTimeout
out("endUnfocused", "\\(end(false, 0))/\\(end(false, t - 0.01))/\\(end(false, t))/\\(end(false, t + 5))")
out("endFocused", "\\(end(true, 0))/\\(end(true, t))")
out("settle", ComposerKeyboardRules.sendSettleDuration)
out("timeoutOutlastsSettle", ComposerKeyboardRules.sendReleaseTimeout > ComposerKeyboardRules.sendSettleDuration)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("composerkbd_\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let mainFile = tmp.appendingPathComponent("main.swift")
try? harness.write(to: mainFile, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}
let (status, output) = run("/usr/bin/env", ["swift", mainFile.path])
guard status == 0 else { print("❌ the rules did not compile or run\n\(output)"); exit(1) }
var r: [String: String] = [:]
for line in output.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}

print("1. What counts as the software keyboard being on screen")
check("a full iPhone keyboard, portrait and landscape", r["phoneFull"] == "true" && r["phoneLandscape"] == "true")
check("a keyboard frame below the screen, or no frame, is not", r["phoneHidden"] == "false" && r["phoneZero"] == "false")
check("the iPad shortcut bar a hardware keyboard leaves is not (bar only, or a frame mostly off screen)",
      r["padShortcutBar"] == "false" && r["padShortcutBarOffscreenRest"] == "false")
check("a floating and a docked iPad keyboard are", r["padFloating"] == "true" && r["padFull"] == "true")

print("\n2. Hardware keyboard: reported is not the same as in use")
check("in use only after a hardware key and while the software keyboard is not up", r["inUse"] == "true/false/false/false")

print("\n3. After a send or an enqueue")
check("software keyboard on screen: dismissed, whatever the system reports about hardware (the bug)",
      r["dismiss"]?.hasPrefix("true/true/") == true)
check("no software keyboard, hardware in use: focus is kept", r["dismiss"]?.split(separator: "/")[2] == "false")
check("no software keyboard, no hardware: focus is cleared, as before", r["dismiss"]?.hasSuffix("/true") == true)

print("\n4. Wiring")
let sendBody = between(send, "func performSend(afterVoice: Bool = false) {", "vm.send()") ?? ""
let enqueueBody = between(send, "func performEnqueue(afterVoice: Bool = false) {", "vm.enqueuePrompt()") ?? ""
check("performSend asks the tracker, and still clears focus + resigns first responder when told to",
      sendBody.contains("SoftKeyboardTracker.shared.shouldDismissAfterSend(caller: \"send\")")
      && sendBody.contains("inputFocused = false") && sendBody.contains("resignFirstResponder"))
check("performEnqueue does the same",
      enqueueBody.contains("SoftKeyboardTracker.shared.shouldDismissAfterSend(caller: \"enqueue\")")
      && enqueueBody.contains("inputFocused = false") && enqueueBody.contains("resignFirstResponder"))
check("neither decides on GCKeyboard.coalesced alone any more",
      !sendBody.contains("let hasHardwareKeyboard") && !enqueueBody.contains("if GCKeyboard.coalesced == nil"))
check("the after-reply auto-focus takes its immediate branch only for a hardware keyboard in use",
      chat.contains("if SoftKeyboardTracker.shared.hardwareKeyboardInUse {") && !chat.contains("if GCKeyboard.coalesced != nil {"))
check("the tracker listens from launch", app.contains("SoftKeyboardTracker.shared.start()"))
check("it follows show / change-frame / hide",
      send.contains("UIResponder.keyboardWillShowNotification") && send.contains("UIResponder.keyboardWillChangeFrameNotification")
      && send.contains("UIResponder.keyboardWillHideNotification"))
let tracker = between(send, "final class SoftKeyboardTracker {", "func shouldDismissAfterSend(caller: String)") ?? ""
check("the software keyboard coming up forgets the hardware key", tracker.contains("if software { hardwareKeySeen = false }"))
let input = source("Views/Chat/ChatInputBar.swift")
let presses = between(input, "override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {", "@objc private func handleShiftReturnKey()") ?? ""
check("[FIX-261103-06] the composer reports keyed presses and hardware Return, and still passes presses on",
      presses.contains("presses.contains(where: { $0.key != nil })") && presses.contains("super.pressesBegan(presses, with: event)")
      && presses.components(separatedBy: "SoftKeyboardTracker.shared.noteHardwareKey()").count == 3)

print("\n4b. [FIX-261103-06] GameController is gone from the app")
let fm = FileManager.default
var gcFiles: [String] = []
if let e = fm.enumerator(at: root, includingPropertiesForKeys: nil) {
    for case let u as URL in e where u.pathExtension == "swift" && !u.path.contains("/MinisTests/") {
        let t = ((try? String(contentsOf: u, encoding: .utf8)) ?? "").split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
        if t.contains("import GameController") || t.contains("GCKeyboard.coalesced") || t.contains(".GCKeyboardDidConnect)") {
            gcFiles.append(u.lastPathComponent)
        }
    }
}
check("no app source imports GameController or asks GCKeyboard (\(gcFiles.joined(separator: ", ")))", gcFiles.isEmpty)

print("\n5. [FIX-261027-32] A send in the vertical bar gives the keyboard's room back at once")
check("released only in the vertical bar and only when the send puts the keyboard away",
      r["release"] == "true/false/false/false")
check("not ended by time alone before the timeout, ended at and after it",
      r["endUnfocused"] == "false/false/true/true")
check("the composer focused again ends it at once, whatever the time", r["endFocused"] == "true/true")
check("it settles with the composer's 22 pt drop (0.2 s) and the timeout outlasts that",
      r["settle"] == "0.2" && r["timeoutOutlastsSettle"] == "true")
let sendBodyAll = between(send, "func performSend(afterVoice: Bool = false) {", "vm.send()") ?? ""
let enqueueBodyAll = between(send, "func performEnqueue(afterVoice: Bool = false) {", "vm.enqueuePrompt()") ?? ""
func before(_ hay: String, _ a: String, _ b: String) -> Bool {
    guard let ra = hay.range(of: a), let rb = hay.range(of: b) else { return false }
    return ra.lowerBound < rb.lowerBound
}
check("performSend and performEnqueue release it before clearing focus, inside their dismiss branch",
      before(sendBodyAll, "releaseKeyboardRoomForSend()", "inputFocused = false")
      && before(enqueueBodyAll, "releaseKeyboardRoomForSend()", "inputFocused = false")
      && before(sendBodyAll, "if dismissKeyboard {", "releaseKeyboardRoomForSend()"))
let releaseFn = between(send, "func releaseKeyboardRoomForSend() {", "/// Dismiss keyboard (commit dictation/marked text) before sending.") ?? ""
check("the release asks the rule with the page's vertical-bar state and animates with the composer's curve",
      releaseFn.contains("usesVerticalBar: chatUsesVerticalBar")
      && releaseFn.contains("withAnimation(.easeInOut(duration: ComposerKeyboardRules.sendSettleDuration))")
      && releaseFn.contains("sendReleasedKeyboardRoom = true"))
check("a timeout ends only its own release (token), and not while the composer is focused",
      releaseFn.contains("guard sendKeyboardReleaseToken == token")
      && releaseFn.contains("ComposerKeyboardRules.endKeyboardRoomRelease(")
      && releaseFn.contains("sendReleasedKeyboardRoom = false"))
check("the page's one keyboard opt-out takes the flag with the voice / floating-keyboard conditions",
      chat.contains("|| sendReleasedKeyboardRoom) ? .bottom : []"))
check("focusing the composer again ends the release",
      chat.contains(".onChange(of: inputFocused) { focused in\n            if sendReleasedKeyboardRoom,"))
check("the composer's own 22 pt drop animation is unchanged",
      chat.contains(".animation(.easeInOut(duration: 0.2), value: verticalBarComposerOffset)"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
