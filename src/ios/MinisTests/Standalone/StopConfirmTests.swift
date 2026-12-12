#!/usr/bin/env swift
// [T-stop-confirm] The composer's stop button asks "Stop this task?" before
// stopping a running task, behind Settings > Appearance > Confirm Before
// Stopping (default ON). Users kept hitting it by accident one-handed and lost
// long runs.
//
//   [1] policy: confirm only from the busy stop button, setting OFF stops at
//       once, background work (sub agents / scheduled tasks) always asks
//       which scope to stop [T-stop-scope]
//   [2] a dialog whose turn ended (even if a queued turn now runs) never stops
//   [3] source guards: the dialog lives on the composer stop button only;
//       programmatic cancels (debug RPC, New Chat's own alert) stay direct;
//       setting defaults ON in both places with one key; strings localized
//
// Run: swift StopConfirmTests.swift   (needs swiftc)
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
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

// The button, plus the policy it consults (moved to Agent/Chat/StopConfirmPolicy.swift).
let button = source("Views/Chat/AIChatView/Composer/ChatSendButton.swift") + "\n" + source("Agent/Chat/StopConfirmPolicy.swift")
guard let block = between(button, "// BEGIN StopConfirmPolicy", "// END StopConfirmPolicy") else {
    print("❌ StopConfirmPolicy block not found"); exit(1)
}

let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ label: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(label)"); if !ok { fails += 1 } }

print("[1] tap policy")
CHECK("setting ON: confirm first", StopConfirmPolicy.onTap(hasBackgroundWork: false, confirmEnabled: true) == .confirmStop)
CHECK("setting OFF: stop at once (old behaviour)", StopConfirmPolicy.onTap(hasBackgroundWork: false, confirmEnabled: false) == .stopNow)
CHECK("background work: choose scope, setting ON", StopConfirmPolicy.onTap(hasBackgroundWork: true, confirmEnabled: true) == .chooseScope)
CHECK("background work: choose scope, setting OFF", StopConfirmPolicy.onTap(hasBackgroundWork: true, confirmEnabled: false) == .chooseScope)
CHECK("default key", StopConfirmPolicy.settingsKey == "chat.confirmBeforeStopping")
CHECK("default OFF: stop immediately", StopConfirmPolicy.onTap(hasBackgroundWork: false, confirmEnabled: StopConfirmPolicy.defaultValue) == .stopNow)

print("[2] Stop in a stale dialog")
CHECK("same turn still running: stops", StopConfirmPolicy.confirmStillApplies(openedWhileProcessing: true, endCountAtOpen: 3, endCountNow: 3, isBusy: true))
CHECK("turn ended, nothing busy: no-op", !StopConfirmPolicy.confirmStillApplies(openedWhileProcessing: true, endCountAtOpen: 3, endCountNow: 4, isBusy: false))
CHECK("turn ended, queued turn now running: no-op", !StopConfirmPolicy.confirmStillApplies(openedWhileProcessing: true, endCountAtOpen: 3, endCountNow: 4, isBusy: true))
CHECK("opened for sub agents only, still busy: stops", StopConfirmPolicy.confirmStillApplies(openedWhileProcessing: false, endCountAtOpen: 3, endCountNow: 5, isBusy: true))
CHECK("opened for sub agents only, now idle: no-op", !StopConfirmPolicy.confirmStillApplies(openedWhileProcessing: false, endCountAtOpen: 3, endCountNow: 3, isBusy: false))

print("[2b] Stop what? — a choice made in a stale dialog  [T-stop-scope]")
func applies(_ turnOnly: Bool, opened: Bool, at: Int, now: Int, proc: Bool, busy: Bool) -> Bool {
    StopConfirmPolicy.scopeChoiceStillApplies(turnOnly: turnOnly, openedWhileProcessing: opened, endCountAtOpen: at,
                                              endCountNow: now, isProcessing: proc, isBusy: busy)
}
CHECK("turn only, same turn running: stops", applies(true, opened: true, at: 2, now: 2, proc: true, busy: true))
CHECK("turn only, turn ended (sub agents still busy): no-op", !applies(true, opened: true, at: 2, now: 3, proc: false, busy: true))
CHECK("turn only, a queued turn started since: no-op", !applies(true, opened: true, at: 2, now: 3, proc: true, busy: true))
CHECK("turn only, opened with no turn running: no-op", !applies(true, opened: false, at: 2, now: 2, proc: false, busy: true))
CHECK("everything, turn ended but sub agents busy: stops", applies(false, opened: true, at: 2, now: 3, proc: false, busy: true))
CHECK("everything, nothing busy any more: no-op", !applies(false, opened: true, at: 2, now: 2, proc: false, busy: false))
exit(fails == 0 ? 0 : 1)
"""

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("stop-confirm-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("policy block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("policy checks all pass", status == 0 && !out.contains("❌"))
}

print("[3] source guards")
// The decision sits inside the busy stop-button branch only.
let stopBranch = between(button, "} else if isBusy && !canSend {", "// Typing while a sub agent runs") ?? ""
check("confirmation is decided inside the busy stop branch", stopBranch.contains("StopConfirmPolicy.onTap("))
check("the dialog is attached in that branch", stopBranch.contains(".alert(AppLocalized(\"Stop this task?\"), isPresented: $showStopConfirm)"))
check("dialog buttons: Stop (destructive) + Keep Running (cancel)",
      stopBranch.contains("Button(AppLocalized(\"Stop\"), role: .destructive)") && stopBranch.contains("Button(AppLocalized(\"Keep Running\"), role: .cancel) {}"))
check("dialog message", stopBranch.contains("Text(AppLocalized(\"The current reply and any running tools will be stopped.\"))"))
check("Stop re-checks the turn before stopping", stopBranch.contains("guard StopConfirmPolicy.confirmStillApplies("))
// [T-stop-scope] The scope dialog replaces "Scheduled Tasks Planned".
check("tap passes sub agents OR scheduled tasks as background work",
      stopBranch.contains("StopConfirmPolicy.onTap(hasBackgroundWork: !vm.isHelper && (hasRunningSubAgent || hasLiveScheduled),"))
check("scope dialog is a confirmationDialog in that branch",
      stopBranch.contains(".confirmationDialog(AppLocalized(\"Stop what?\"), isPresented: $showScopeChoice, titleVisibility: .visible)"))
check("turn-only choice shown only when a turn was running",
      stopBranch.contains("if scopeOpenedWhileProcessing {\n                        Button(AppLocalized(\"Stop Current Turn Only\")) { chooseScope(turnOnly: true) }"))
check("Stop Everything is destructive, Cancel is cancel",
      stopBranch.contains("Button(AppLocalized(\"Stop Everything\"), role: .destructive) { chooseScope(turnOnly: false) }")
      && stopBranch.contains("Button(AppLocalized(\"Cancel\"), role: .cancel) {}"))
check("old scheduled-tasks alert is gone", !button.contains(".alert(AppLocalized(\"Scheduled Tasks Planned\")") && !button.contains("showScheduledStopConfirm"))
check("a choice re-checks before stopping, then passes the scope",
      button.contains("guard StopConfirmPolicy.scopeChoiceStillApplies(turnOnly: turnOnly,")
      && button.contains("vm.stopByUser(scope: turnOnly ? .currentTurn : .everything)"))
check("scope dialog closes with its turn and when idle",
      button.contains("if showScopeChoice && scopeOpenedWhileProcessing {\n                showScopeChoice = false")
      && button.contains("showStopConfirm = false\n                showScopeChoice = false"))
check("counts are read when the dialog opens", button.contains("scopeSnapshot = vm.backgroundWorkSnapshot()"))
check("the queue / send branches never ask", !(between(button, "} else if vm.isProcessing && canEnqueue {", "} else if isBusy && !canSend {") ?? "x").contains("StopConfirmPolicy"))
check("busy branches stay inside body (other suites anchor there)", button.contains("    var body: some View {\n        Group {"))
check("dialog closes when its turn ends (publisher, not onChange)",
      button.contains(".onReceive(vm.$isProcessing)") && button.contains("processingEndCount &+= 1"))
check("dialog closes when the conversation goes idle", button.contains(".onChange(of: isBusy)") && button.contains("showStopConfirm = false"))
// [T-stop-mode-longpress] Default flipped to OFF (stop at once), one constant for every reader.
check("default is OFF (stop immediately)", button.contains("static let defaultValue = false"))
check("button reads the setting with the shared default",
      button.contains("@AppStorage(StopConfirmPolicy.settingsKey) private var confirmBeforeStopping: Bool = StopConfirmPolicy.defaultValue"))
check("stop button: tap through its own box, long-press = stop-mode menu",
      stopBranch.contains("stopModeMenu(primaryAction: {")
      && button.contains("stopActionBox.action = primaryAction\n        return Menu {")
      && button.contains("primaryAction: { [stopActionBox] in\n            stopActionBox.action()")
      && button.contains(".contextMenu { stopModePicker }"))
check("menu choices: Stop Immediately (false) / Confirm Before Stopping (true)",
      button.contains("AppLocalized(\"Stop Immediately\"), systemImage: \"stop.circle\").tag(false)")
      && button.contains("AppLocalized(\"Confirm Before Stopping\"), systemImage: \"questionmark.circle\").tag(true)"))
let builtins = source("Shared/Config/ConfigRegistry+Builtins.swift")
check("minis-config chat.confirmBeforeStopping, same key + default",
      builtins.contains("path: \"chat.confirmBeforeStopping\"")
      && builtins.contains("userDefaultsKey: StopConfirmPolicy.settingsKey,\n            defaultValue: StopConfirmPolicy.defaultValue"))

let settings = source("Views/Settings/AppearanceSettingsView.swift")
check("settings toggle, same key, shared default",
      settings.contains("@AppStorage(StopConfirmPolicy.settingsKey) private var confirmBeforeStopping: Bool = StopConfirmPolicy.defaultValue")
      && settings.contains("Toggle(AppLocalized(\"Confirm Before Stopping\"), isOn: $confirmBeforeStopping)"))

// Programmatic stops bypass the dialog: they call the VM directly.
let rpc = source("Debug/DebugRPCProviderChat.swift")
check("debug RPC cancel still calls stopByUser directly", rpc.contains("cachedVM?.stopByUser()") && !rpc.contains("StopConfirmPolicy"))
let chatView = source("Views/Chat/AIChatView/AIChatView.swift")
check("New Chat's Task Running alert keeps its own direct stop",
      chatView.contains("AppLocalized(\"Stop & New Chat\"), role: .destructive) {\n                vm.stopByUser()\n")
      && !chatView.contains("StopConfirmPolicy"))
// [T-stop-scope] …and offers the turn-only stop only with background work.
check("New Chat offers Stop Current Turn only with background work",
      chatView.contains("if newChatStopHasBackground {\n                Button(AppLocalized(\"Stop Current Turn & New Chat\")) {\n                    vm.stopByUser(scope: .currentTurn)")
      && source("Views/Chat/AIChatView/AIChatView+TrailingMenu.swift").contains("newChatStopHasBackground = !vm.backgroundWorkSnapshot().isEmpty"))
let runner = source("Agent/Jobs/HelperRunner.swift")
check("stopByUser itself has no confirmation", !runner.contains("StopConfirmPolicy") && !runner.contains("confirmBeforeStopping"))

let catalog = source("Localizable.xcstrings")
for key in ["Stop this task?", "The current reply and any running tools will be stopped.", "Keep Running", "Confirm Before Stopping",
            "Ask for confirmation when you tap the stop button while a task is running, so an accidental tap does not end a long run. Off by default. You can also long-press the stop button to switch.",
            "Stop Immediately", "Stop Button", "Stop button options",
            // [T-stop-scope]
            "Stop what?", "Stop Current Turn Only", "Stop Everything", "Current step: %@",
            "Sub agents: %lld running, %lld queued", "Sub agents: %lld running", "Scheduled tasks: %lld",
            "Sub agents and scheduled tasks will keep running and may continue this conversation.",
            "Stop Current Turn & New Chat", "Stop Everything & New Chat",
            "A task is running in this chat, and so are sub agents or scheduled tasks. Choose what to stop. Anything left running reports back to this chat."] {
    guard let entry = between(catalog, "\"\(key)\" : {", "\n    },") else { check("localized: \(key)", false); continue }
    check("localized zh-Hans + zh-Hant: \(key.prefix(40))", entry.contains("\"zh-Hans\"") && entry.contains("\"zh-Hant\""))
}

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
