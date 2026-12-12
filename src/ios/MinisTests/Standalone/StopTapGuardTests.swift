#!/usr/bin/env swift
// [FEAT-261027-13] The composer's stop button ignores taps for one second
// after a send or queue, so the second tap of a user who thought the first
// did not register (the send hitches in a long chat) cannot stop the task
// they just sent.
//
//   [1] the lock: 0.0 / 0.99 s locked, 1.0 / 1.01 s free; busy changes in
//       between do not move it; a second send starts it over; never longer
//       than the window, even when the wall clock is set back
//   [2] the redraw date for the lock's end
//   [3] source guards: every send / queue stamps it, the stop tap checks the
//       clock, the button is dimmed and disabled at its usual size
//
// Run: swift StopTapGuardTests.swift   (needs swiftc)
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

let policy = source("Agent/Chat/StopConfirmPolicy.swift")
guard let block = between(policy, "// BEGIN StopTapGuard", "// END StopTapGuard") else {
    print("❌ StopTapGuard block not found"); exit(1)
}

let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ label: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(label)"); if !ok { fails += 1 } }
let t0 = Date(timeIntervalSinceReferenceDate: 800_000_000)
func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }

print("[1] the lock")
let until = StopTapGuard.lockedUntil(sentAt: t0)
CHECK("window is one second", StopTapGuard.window == 1.0)
CHECK("never sent: free", !StopTapGuard.isLocked(now: t0, until: nil))
CHECK("0.0 s after the send: locked", StopTapGuard.isLocked(now: at(0.0), until: until))
CHECK("0.99 s: locked", StopTapGuard.isLocked(now: at(0.99), until: until))
CHECK("1.0 s: free", !StopTapGuard.isLocked(now: at(1.0), until: until))
CHECK("1.01 s: free", !StopTapGuard.isLocked(now: at(1.01), until: until))
CHECK("an hour later: free", !StopTapGuard.isLocked(now: at(3600), until: until))
// The state is only the deadline: the turn ending, a queued turn starting or
// a sub agent finishing in between cannot extend it or end it early.
var busy = true
var seen: [Bool] = []
for (s, b) in [(0.2, false), (0.4, true), (0.7, false), (0.9, true)] {
    busy = b
    seen.append(StopTapGuard.isLocked(now: at(s), until: until))
}
CHECK("busy flips inside the window: still locked each time", seen == [true, true, true, true] && busy)
CHECK("…and free at the deadline whatever happened", !StopTapGuard.isLocked(now: at(1.0), until: until))
let again = StopTapGuard.lockedUntil(sentAt: at(0.8))
CHECK("second send at 0.8 s: locked at 1.5 s", StopTapGuard.isLocked(now: at(1.5), until: again))
CHECK("…free at 1.8 s", !StopTapGuard.isLocked(now: at(1.8), until: again))
CHECK("clock set back 10 s after the send: free, not locked for 11 s",
      !StopTapGuard.isLocked(now: at(-10), until: until))
CHECK("clock set back 0.5 s: free (more than a window left)", !StopTapGuard.isLocked(now: at(-0.5), until: until))

print("[2] redraw at the deadline")
CHECK("inside the lock: one redraw, at the deadline", StopTapGuard.refreshDates(now: at(0.3), until: until) == [until])
CHECK("after it: none", StopTapGuard.refreshDates(now: at(1.0), until: until).isEmpty)
CHECK("never sent: none", StopTapGuard.refreshDates(now: t0, until: nil).isEmpty)
CHECK("clock set back: none", StopTapGuard.refreshDates(now: at(-10), until: until).isEmpty)
exit(fails == 0 ? 0 : 1)
"""

print("[1–2] StopTapGuard")
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("stop-tap-guard-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("guard block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("guard checks all pass", status == 0 && !out.contains("❌"))
}

print("[3] source guards")
let send = source("Views/Chat/AIChatView/AIChatView+Send.swift")
let stamp = "vm.stopTapLockedUntil = StopTapGuard.lockedUntil(sentAt: Date())"
let sendFn = between(send, "func performSend(afterVoice: Bool = false) {", "vm.send()") ?? ""
let queueFn = between(send, "func performEnqueue(afterVoice: Bool = false) {", "vm.enqueuePrompt()") ?? ""
check("send stamps the lock before vm.send(), after the voice deferral and slash commands",
      sendFn.contains(stamp)
      && sendFn.range(of: "deferSendUntilVoiceFinished()")!.lowerBound < sendFn.range(of: stamp)!.lowerBound
      && sendFn.range(of: "tryExecuteInputAsSlashCommand()")!.lowerBound < sendFn.range(of: stamp)!.lowerBound)
check("queue stamps it too, after the voice deferral",
      queueFn.contains(stamp)
      && queueFn.range(of: "deferSendUntilVoiceFinished()")!.lowerBound < queueFn.range(of: stamp)!.lowerBound)
check("the deadline lives on the view model, unpublished",
      source("Agent/Chat/AIChatViewModel.swift").contains("\n    var stopTapLockedUntil: Date?\n"))

let button = source("Views/Chat/AIChatView/Composer/ChatSendButton.swift")
let stopBranch = between(button, "} else if isBusy && !canSend {", "// Hosted here rather than on the chat root") ?? ""
let tapAction = between(stopBranch, "stopModeMenu(primaryAction: {", "switch StopConfirmPolicy.onTap(") ?? ""
check("the stop tap checks the clock before anything else",
      tapAction.contains("guard !StopTapGuard.isLocked(now: Date(), until: vm.stopTapLockedUntil) else {")
      && tapAction.contains("return"))
check("redrawn by a timeline at the deadline",
      stopBranch.contains("TimelineView(.explicit(StopTapGuard.refreshDates(now: Date(), until: vm.stopTapLockedUntil)))"))
check("locked: disabled (tap and long-press) and dimmed, same 34 pt glyph",
      stopBranch.contains(".disabled(stopLocked)")
      && stopBranch.contains(".font(.system(size: 34))")
      && stopBranch.contains(".opacity(stopLocked ? 0.4 : 1)")
      && !stopBranch.contains(".frame("))
check("the dialogs stay outside the disabled control",
      (between(button, ".disabled(stopLocked)", ".confirmationDialog(AppLocalized(\"Stop what?\")") ?? "x").contains("}")
      && button.range(of: ".disabled(stopLocked)")!.lowerBound < button.range(of: ".alert(AppLocalized(\"Stop this task?\")")!.lowerBound)
check("the send and queue branches are untouched by the lock",
      !(between(button, "} else if vm.isProcessing && canEnqueue {", "} else if isBusy && !canSend {") ?? "x").contains("StopTapGuard")
      && !(between(button, "// Typing while a sub agent runs", ".accessibilityLabel(Text(\"Send\"") ?? "x").contains("StopTapGuard"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
