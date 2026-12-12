#!/usr/bin/env swift
// [FIX-261104-17] A chat opened while the push runs shows its newest messages
// during the push instead of a blank page; the whole list follows when the
// push ends (FIX-261102-19 still keeps the full fill out of the transition).
//
//   [1] the shipping PushPreviewTail rule, compiled from the source block
//   [2] source guards on the hold and the preview apply
//
// Run: swift PushPreviewTailTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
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
func run(_ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let snap = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift")
let coord = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator.swift")
let rule = between(snap, "// BEGIN PushPreviewTail", "// END PushPreviewTail") ?? ""
check("the shipping rule is found", !rule.isEmpty)

// [1] Viewport of the device log (402 x 840 pt, iPhone 16 class).
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pushpreview-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
let program = """
import Foundation
import CoreGraphics
\(rule)
func p(_ k: String, _ v: Any) { print("\\(k)=\\(v)") }
let h: CGFloat = 840, w: CGFloat = 402
// A long chat of short turns: user 30 chars, assistant one 300-char text + 2 tools.
let turns: (Int) -> PushPreviewTail.Shape = { $0 % 2 == 0 ? .user(chars: 30) : .assistant(textChars: [300], otherBlocks: 2) }
let n = PushPreviewTail.count(messageCount: 438, viewportHeight: h, width: w, shape: turns)
p("turnsCount", n)
var covered: CGFloat = 0
for i in stride(from: 437, through: 438 - n, by: -1) { covered += PushPreviewTail.estimatedHeight(turns(i), width: w) }
p("turnsCovered", Int(covered))
// Shorter than the budget: every message, so the caller applies it whole.
p("short", PushPreviewTail.count(messageCount: 4, viewportHeight: h, width: w, shape: turns))
p("empty", PushPreviewTail.count(messageCount: 0, viewportHeight: h, width: w, shape: turns))
// Tool-only turns are estimated tiny: the block cap ends the preview.
let tools: (Int) -> PushPreviewTail.Shape = { _ in .assistant(textChars: [], otherBlocks: 20) }
p("toolsCount", PushPreviewTail.count(messageCount: 2048, viewportHeight: h, width: w, shape: tools))
// Rows of 30 pt: 70 of them fill 2.5 screens of 840 pt.
let tiny: (Int) -> PushPreviewTail.Shape = { _ in .other }
p("tinyCount", PushPreviewTail.count(messageCount: 2048, viewportHeight: h, width: w, shape: tiny))
// One huge final reply covers the screen alone.
let huge: (Int) -> PushPreviewTail.Shape = { $0 == 99 ? .assistant(textChars: [20000], otherBlocks: 0) : .user(chars: 10) }
p("hugeCount", PushPreviewTail.count(messageCount: 100, viewportHeight: h, width: w, shape: huge))
// Only the counted messages are read.
var reads = 0
_ = PushPreviewTail.count(messageCount: 2048, viewportHeight: h, width: w) { i in reads += 1; return turns(i) }
p("reads", reads)
p("readsMatch", reads == n)
"""
try? program.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cs, cout) = run(["swiftc", "-O", file.path, "-o", exe])
check("the rule compiles on its own", cs == 0, cout)
var out: [String: String] = [:]
if cs == 0 {
    let (_, o) = run([exe])
    for line in o.split(separator: "\n") {
        let kv = line.split(separator: "=", maxSplits: 1)
        if kv.count == 2 { out[String(kv[0])] = String(kv[1]) }
    }
}
func int(_ k: String) -> Int { Int(out[k] ?? "") ?? -1 }
check("a long chat previews a few dozen messages, not the chat", int("turnsCount") > 4 && int("turnsCount") < 80, "n=\(int("turnsCount"))")
check("the preview covers 2.5 screens", int("turnsCovered") >= 2100, "covered=\(int("turnsCovered"))")
check("a short chat is taken whole", int("short") == 4)
check("no messages, no preview", int("empty") == 0)
check("tool-only turns stop at the block cap", int("toolsCount") == 10, "n=\(int("toolsCount"))")
check("small rows stop at the height budget", int("tinyCount") == 70, "n=\(int("tinyCount"))")
check("one long reply is enough", int("hugeCount") == 1, "n=\(int("hugeCount"))")
check("reads only the messages it counts", out["readsMatch"] == "true", "reads=\(int("reads"))")

// [2] The hold and the preview apply.
let hold = between(snap, "private func holdFirstFillForPush(", "private func pushPreviewTailCount(") ?? ""
check("the hold is found", !hold.isEmpty)
check("the preview's own apply passes the hold first",
      hold.contains("if pushPreviewApplying { return false }\n            if firstFillHeld { return true }"))
check("still a first fill during an animated push only",
      hold.contains("dataSource?.snapshot().itemIdentifiers.isEmpty == true")
      && hold.contains("let transition = viewController?.transitionCoordinator, transition.isAnimated else { return false }"))
check("a chat inside the budget is not held", hold.contains("guard tailCount < messages.count else { return false }"))
check("the full list still follows the push",
      hold.contains("self.applySnapshot(messages: latest, caller: \"after-push\")"))
check("the newest messages are applied now",
      hold.contains("pushPreviewApplying = true\n            applySnapshot(messages: Array(messages.suffix(tailCount)), caller: \"push-preview\")\n            pushPreviewApplying = false\n            return true"))
check("the hold registers before the preview apply",
      (hold.range(of: "transition.animate(alongsideTransition: nil)")?.lowerBound ?? hold.endIndex)
      < (hold.range(of: "caller: \"push-preview\"")?.lowerBound ?? hold.startIndex))
check("the flag is stored on the coordinator", coord.contains("var pushPreviewApplying = false"))
check("every apply still goes through the hold",
      snap.contains("guard let vm, !vm.isLoadingSession else { return }\n            if holdFirstFillForPush(rawMessages) { return }\n            noteFirstFillDue(rawMessages)"))

try? FileManager.default.removeItem(at: dir)
print(failures == 0 ? "\nAll PushPreviewTail checks passed" : "\n\(failures) check(s) failed")
exit(failures == 0 ? 0 : 1)
