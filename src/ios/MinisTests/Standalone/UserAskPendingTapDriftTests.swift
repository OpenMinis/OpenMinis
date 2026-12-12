#!/usr/bin/env swift
// [T-user-ask-pending-tap-drift] A pending user_ask card that newer messages
// had pushed up: every option tap / "Next" moved the chat list down toward
// the bottom, the card left the screen and had to be pulled back for each
// question.
//
// Root cause: the card asks the list to re-measure its cell
// (.thinkingBlockToggled). The plain re-measure goes through the estimate -
// the drop to it lands in prepare() with no offset change, the growth back
// takes MessageListLayout's visible-cell contentOffsetAdjustment (+delta) -
// so each request moved the viewport down by (real height - estimate). The
// layout skips that compensation for streaming cells, which is why the card
// had to sit above newer messages for it to show.
//
//   [1] the layout rule (shipping ToggleAnchorMath, compiled standalone)
//   [2] a simulated list: N taps, old rules vs held top
//   [3] source guards: card opt-in, Coordinator hold, layout skip
//
// Run: swift UserAskPendingTapDriftTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.lowerBound..<r1.lowerBound])
}

let layout = source("Agent/MessageList/MessageListLayout.swift")
let snapshot = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift")
let card = source("Views/Chat/UserAskCardView.swift")
guard let math = between(layout, "enum ToggleAnchorMath {", "\n/// [T-user-ask-expand-anim] One expand / collapse") else {
    print("❌ ToggleAnchorMath not found"); exit(1)
}

// The simulated list applies the layout's two steps for one re-measure of a
// visible, non-streaming cell: drop to the estimate (offset untouched), grow
// back to the real height (offset += delta unless the cell's top is held).
let harness = """
import Foundation
import CoreGraphics
\(math)
func out(_ k: String, _ v: Any) { print("R \\(k)=\\(v)") }
func taps(_ n: Int, real: CGFloat, estimate: CGFloat, index: Int, held: Int?, maxOffset: CGFloat, start: CGFloat) -> CGFloat {
    var offset = start
    for _ in 0..<n {
        // step 1: prepare() with the estimate - no offset change
        // step 2: self-sizing back to the real height
        if !ToggleAnchorMath.skipsVisibleCompensation(index: index, anchored: held) {
            offset += real - estimate
        }
        offset = min(offset, maxOffset)
    }
    return offset
}
// A 400pt card whose block already has content (estimate 64), 900pt above the bottom.
out("old1", taps(1, real: 400, estimate: 64, index: 7, held: nil, maxOffset: 2000, start: 1100))
out("old3", taps(3, real: 400, estimate: 64, index: 7, held: nil, maxOffset: 2000, start: 1100))
out("new1", taps(1, real: 400, estimate: 64, index: 7, held: 7, maxOffset: 2000, start: 1100))
out("new5", taps(5, real: 400, estimate: 64, index: 7, held: 7, maxOffset: 2000, start: 1100))
// A hold on another cell does not protect this one.
out("other", taps(1, real: 400, estimate: 64, index: 7, held: 3, maxOffset: 2000, start: 1100))
out("key", ToggleAnchorMath.keepTopKey)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("askdrift_\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let mainFile = tmp.appendingPathComponent("main.swift")
try? harness.write(to: mainFile, atomically: true, encoding: .utf8)
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = ["swift", mainFile.path]
let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
try? p.run()
let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); p.waitUntilExit()
guard p.terminationStatus == 0 else { print("❌ harness did not compile or run\n\(output)"); exit(1) }
var r: [String: String] = [:]
for line in output.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}

print("[1][2] Re-measuring a visible pending card above newer messages")
check("old rules: one tap moves the list down by real - estimate (1100 -> 1436)", r["old1"] == "1436.0")
check("old rules: three taps reach the bottom (2000)", r["old3"] == "2000.0")
check("held top: one tap does not move the list", r["new1"] == "1100.0")
check("held top: five taps do not move the list", r["new5"] == "1100.0")
check("a hold on another cell does not cover this one", r["other"] == "1436.0")

print("\n[3] Wiring")
let pending = between(card, "struct UserAskPendingCard", "// MARK: Header") ?? ""
let posts = pending.components(separatedBy: "NotificationCenter.default.post(name: .thinkingBlockToggled").count - 1
let kept = pending.components(separatedBy: "userInfo: [ToggleAnchorMath.keepTopKey: true]").count - 1
check("card: both re-measure requests of the pending card (body height, question change) ask to keep the top",
      posts == 2 && kept == 2)
let handler = between(snapshot, "thinkingToggleSub = NotificationCenter.default.publisher(for: .thinkingBlockToggled)",
                      "if toolGroupToggleSub == nil {") ?? ""
if let hold = handler.range(of: "layout.topAnchoredIndex = i"),
   let invalidate = handler.range(of: "layout.invalidateHeight(at: i)") {
    check("list: the top is held BEFORE the height is dropped to the estimate", hold.lowerBound < invalidate.lowerBound)
} else {
    check("list: hold and invalidate both present in the plain re-measure", false)
}
check("list: only for posts that ask for it",
      handler.contains("if notification.userInfo?[ToggleAnchorMath.keepTopKey] as? Bool == true {"))
check("list: the hold is released, and a later tap extends it",
      handler.contains("self.keepTopGeneration == generation") && handler.contains("layout?.topAnchoredIndex = nil"))
check("list: the plain path still changes neither the scroll mode nor the offset",
      !(between(handler, "if notification.userInfo?[ToggleAnchorMath.keepTopKey]", "layout.invalidateHeight(at: i)") ?? "x")
        .contains("scrollMode") )
check("layout: the visible-cell compensation is skipped for the held cell",
      layout.contains("&& !ToggleAnchorMath.skipsVisibleCompensation(index: index, anchored: topAnchoredIndex)"))
check("key", r["key"] == "keepTop")

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
