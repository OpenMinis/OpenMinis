// [UI-261029-01] On iPhone Duo's inner screen, upright, with the session list
// pulled out as a drawer over the chat, bringing the app back from the
// background raised the keyboard, which covered half the drawer. Nothing the
// chat page starts by itself may focus the composer while the list is a
// drawer open over it; with the list side by side, in one column (iPhone
// stack) or hidden nothing changes, and a focus the user asks for is never
// held back.
//
// The rules block (ComposerKeyboardRules, AIChatView+Send.swift) is cut out
// of the shipping file and compiled here; the wiring is checked in the source.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift ListDrawerAutoFocusTests.swift`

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
let share = source("Views/Chat/AIChatView/AIChatView+ShareInjection.swift")
let inputBar = source("Views/Chat/AIChatView/AIChatView+InputBar.swift")
let controls = source("Views/Chat/AIChatView/AIChatView+ComposerControls.swift")
let assistant = source("Views/Chat/AssistantBlockView.swift")
let composer = source("Views/Chat/ChatInputBar.swift")
let probe = source("Views/ContentView/Sidebar/SidebarResizeHandle.swift")
let layout = source("Views/ContentView/ContentView+Layout.swift")
let list = source("Views/ContentView/ContentView+SessionList.swift")
let content = source("Views/ContentView/ContentView.swift")
guard let rules = between(send, "// BEGIN ComposerKeyboardRules", "// END ComposerKeyboardRules") else {
    print("❌ ComposerKeyboardRules block not found"); exit(1)
}

let harness = """
import Foundation
import CoreGraphics
\(rules)
func out(_ k: String, _ v: Any) { print("R \\(k)=\\(v)") }
func focus(_ drawer: Bool, _ user: Bool) -> Bool { ComposerKeyboardRules.shouldAutoFocus(listDrawerOpen: drawer, userInitiated: user) }
func release(_ drawer: Bool, _ focused: Bool) -> Bool { ComposerKeyboardRules.releasesFocusLeavingForeground(listDrawerOpen: drawer, composerFocused: focused) }
// The page focusing by itself: drawer open / no drawer (side by side, one column, hidden).
out("autoOverDrawer", focus(true, false))
out("autoNoDrawer", focus(false, false))
// The user asking: drawer open / no drawer.
out("userOverDrawer", focus(true, true))
out("userNoDrawer", focus(false, true))
// Leaving the foreground: (drawer, composer focused)
out("leave", "\\(release(true, true))/\\(release(true, false))/\\(release(false, true))/\\(release(false, false))")
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("drawerfocus_\(UUID().uuidString)")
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

print("1. The rule")
check("drawer open: the page does not focus by itself (back from the background, a reply ending)", r["autoOverDrawer"] == "false")
check("no drawer - side by side, one column, drawer closed: it does, as before", r["autoNoDrawer"] == "true")
check("the user asking focuses with the drawer open or not", r["userOverDrawer"] == "true" && r["userNoDrawer"] == "true")
check("leaving the foreground lets the focus go only over an open drawer, and only when focused",
      r["leave"] == "true/false/false/false")

print("\n2. The drawer signal: the split view's display mode, read-only, in the detail column only")
let presence = between(probe, "final class ListDrawerPresence {", "private struct ListDrawerPresenceKey") ?? ""
check("isDrawer is still oneOverSecondary / twoOverSecondary",
      probe.contains("mode == .oneOverSecondary || mode == .twoOverSecondary"))
check("the presence reads the live mode through the probe with the same isDrawer, and writes nothing",
      presence.contains("SplitColumnsProbe.ProbeView.displayMode(from: probe)")
      && presence.contains("SplitColumnsProbe.ProbeView.isDrawer(mode)")
      && presence.contains("weak var probe: UIView?")
      && !presence.contains("columnVisibility") && !presence.contains("stored"))
check("a collapsed split view (one column) or no probe answers false",
      probe.contains("return split.isCollapsed ? nil : split.displayMode")
      && presence.contains("else { return false }"))
check("the probe hands itself to the presence when made and updated",
      probe.contains("presence?.probe = view") && probe.contains("presence?.probe = uiView"))
check("the split list's probe gets ContentView's presence",
      list.contains("SplitColumnsProbe(sideBySide: $splitColumnsSideBySide, drawer: $splitListIsDrawer,\n                                      presence: listDrawerPresence)")
      && content.contains("@State var listDrawerPresence = ListDrawerPresence()"))
let split = between(layout, "var splitLayout: some View {", "static func columnVisibilityBinding") ?? ""
let stack = between(layout, "var stackLayout: some View {", "navigationDestination(for: String.self)") ?? ""
check("it is put in the split view's detail column", split.contains(".environment(\\.listDrawerPresence, listDrawerPresence)"))
check("the iPhone stack gets none, so its chats behave exactly as before", !stack.contains("listDrawerPresence"))
check("the chat page reads it from the environment", chat.contains("@Environment(\\.listDrawerPresence) var listDrawerPresence"))
check("closing the drawer for a chosen chat or a new chat is unchanged",
      list.contains("closeListDrawer(drawer: drawer, stored: stored, reason: \"chat chosen\")")
      && list.contains("Self.closeListDrawer(drawer: $splitListIsDrawer, stored: $storedColumnVisibility, reason: \"new chat\")"))

print("\n3. Every focus the page starts by itself asks the rule")
let gate = between(share, "func canRunDelayedComposerFocus(_ source: String) -> Bool {", "func listDrawerAllowsAutoFocus") ?? ""
let drawerGate = between(share, "func listDrawerAllowsAutoFocus(_ source: String) -> Bool {", "\n    }\n}") ?? ""
check("the delayed-focus gate ends with the drawer check", gate.contains("return listDrawerAllowsAutoFocus(source)"))
check("the drawer check asks the rule as not user-initiated, with the live state",
      drawerGate.contains("listDrawerPresence?.isOpen ?? false")
      && drawerGate.contains("ComposerKeyboardRules.shouldAutoFocus(listDrawerOpen: open, userInitiated: false)"))
check("a new chat appearing (draft, +0.6 s) goes through the gate",
      chat.contains("guard !hasOverlayPresented, canRunDelayedComposerFocus(\"draft\") else { return }"))
check("a reply ending (Auto-Focus Input After Reply, +1.5 s) goes through the gate",
      chat.contains("guard !hasOverlayPresented, canRunDelayedComposerFocus(\"after-reply\") else { return }"))
check("a reply ending with a hardware keyboard (immediate) asks the drawer check first",
      chat.contains("if SoftKeyboardTracker.shared.hardwareKeyboardInUse {\n                    guard listDrawerAllowsAutoFocus(\"after-reply hardware\") else { return }"))
check("a share or a moved draft arriving goes through the gate",
      share.contains("guard self.canRunDelayedComposerFocus(\"share\") else { return }")
      && share.contains("guard self.canRunDelayedComposerFocus(\"transfer\") else { return }"))
let scene = between(chat, ".onChange(of: scenePhase) { phase in", "if phase != .active, speechManager.state == .recording {") ?? ""
check("leaving the foreground over an open drawer releases the composer (binding and responder)",
      scene.contains("ComposerKeyboardRules.releasesFocusLeavingForeground(\n                   listDrawerOpen: listDrawerPresence?.isOpen ?? false, composerFocused: inputFocused)")
      && scene.contains("inputFocused = false")
      && scene.contains("UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)"))
check("the foreground return itself starts no focus", !scene.contains("inputFocused = true"))

print("\n4. A focus the user asks for is not held back")
check("a tap on the composer's bar", inputBar.contains(".onTapGesture { inputFocused = true }"))
check("swipe up on an empty composer", inputBar.contains("} else if swipedUp && !hasText && !inputFocused {"))
check("Edit message", inputBar.contains("vm.editMessage(id)\n                inputFocused = true"))
check("the slash button", controls.contains("vm.showSlashMenuOverInput()\n                inputFocused = true"))
check("Add to Chat Input", assistant.contains("DispatchQueue.main.async {\n                inputFocused = true\n            }"))
check("a filled-in slash command", chat.contains(".onReceive(vm.requestComposerFocusSignal) {"))
check("the composer's focus sync (shared by taps) knows nothing of the drawer", !composer.contains("listDrawer"))
let userPaths = [inputBar, controls, assistant, composer].joined()
check("none of those paths asks the rule", !userPaths.contains("listDrawerAllowsAutoFocus") && !userPaths.contains("shouldAutoFocus"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
