#!/usr/bin/env swift
// [UI-261027-03] With the tool preview on the trailing side, a last line
// that ends short of the thumbnail tucks beside it. It used to stay out with
// visible room to spare (iPhone Duo, a reply ending in a full-width full stop (U+3002)): the room was
// measured to the line's typographic end and needed 24 pt.
//
//   [1] the rule: static 16 / 8 with hysteresis (exactly 16, 0.5 short,
//       keeping at 8), streaming still 48 / 12 with the look-ahead, and the
//       same line judged by the static rule once the reply ends
//   [2] ink, laid out by TextKit: a line ending in a full-width full stop (U+3002) ends
//       at its ink, not a blank em later; trailing blanks add nothing;
//       Latin text keeps its end
//   [3] source guards: the last line is measured by its ink, the capsule
//       margin is its own 24, the turn's end looks again at once
//
// Run: swift PreviewTuckRuleTests.swift   (needs swiftc)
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

let tuck = source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+PreviewTuck.swift")
guard let rule = between(tuck, "// BEGIN PreviewTuckRule", "// END PreviewTuckRule"),
      let ink = between(tuck, "// BEGIN TuckInkExtent", "// END TuckInkExtent") else {
    print("❌ PreviewTuckRule / TuckInkExtent block not found"); exit(1)
}

let harness = """
import AppKit
import CoreText
\(rule)
\(ink)
var fails = 0
func CHECK(_ label: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(label)"); if !ok { fails += 1 } }
func tuck(_ room: CGFloat, tucked: Bool = false, streaming: Bool = false, growth: CGFloat = 0) -> Bool {
    PreviewTuckRule.shouldTuck(room: room, tucked: tucked, heldOut: false, streaming: streaming, growth: growth)
}

print("[1] the rule")
CHECK("static thresholds 16 / 8, exit below enter",
      PreviewTuckRule.enterRoom == 16 && PreviewTuckRule.exitRoom == 8 && PreviewTuckRule.exitRoom < PreviewTuckRule.enterRoom)
CHECK("static: exactly 16 tucks", tuck(16))
CHECK("static: 15.5 does not", !tuck(15.5))
CHECK("static, tucked: keeps it at 8", tuck(8, tucked: true))
CHECK("static, tucked: leaves at 7.5", !tuck(7.5, tucked: true))
CHECK("static, tucked: keeps it at 12 (inside the hysteresis band)", tuck(12, tucked: true))
CHECK("not measured / held out: no", !PreviewTuckRule.shouldTuck(room: nil, tucked: false, heldOut: false, streaming: false)
      && !PreviewTuckRule.shouldTuck(room: 100, tucked: false, heldOut: true, streaming: false))
CHECK("streaming unchanged: 48 / 12 with 24 of look-ahead",
      PreviewTuckRule.streamingEnterRoom == 48 && PreviewTuckRule.streamingExitRoom == 12 && PreviewTuckRule.streamingMinGrowth == 24)
CHECK("streaming: 48 enters", tuck(48, streaming: true))
CHECK("streaming: 47.5 does not", !tuck(47.5, streaming: true))
CHECK("streaming: fast growth needs more", !tuck(50, streaming: true, growth: 40) && tuck(52, streaming: true, growth: 40))
CHECK("streaming, tucked: keeps while 36 (36 - 24 = 12)", tuck(36, tucked: true, streaming: true))
CHECK("streaming, tucked: leaves at 35.5", !tuck(35.5, tucked: true, streaming: true))
// The screenshot's line: about 20 pt of ink room once the reply is done.
CHECK("a line with 20 pt: out while streaming", !tuck(20, streaming: true))
CHECK("…tucks once the reply ends (same room, static rule)", tuck(20))
CHECK("…and the old 24 pt rule would have kept it out", !(20 >= 24))

print("[2] ink, laid out by TextKit")
func lineEnds(_ text: String, font: NSFont) -> (box: CGFloat, ink: CGFloat)? {
    let storage = NSTextStorage(string: text, attributes: [.font: font])
    let layout = NSLayoutManager()
    let container = NSTextContainer(size: CGSize(width: 2000, height: 200))
    container.lineFragmentPadding = 0
    layout.addTextContainer(container)
    storage.addLayoutManager(layout)
    layout.ensureLayout(for: container)
    var lineGlyphs = NSRange()
    let fragment = layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: &lineGlyphs)
    let box = layout.boundingRect(forGlyphRange: lineGlyphs, in: container)
    guard let inkRect = TuckInkExtent.horizontal(ofGlyphs: lineGlyphs, layoutManager: layout,
                                                  storage: storage, fragment: fragment) else { return nil }
    return (box.maxX, inkRect.maxX)
}
let cjk = NSFont(name: "PingFangSC-Regular", size: 17) ?? NSFont.systemFont(ofSize: 17)
if let e = lineEnds("你说一声，我就安排。", font: cjk), let bare = lineEnds("你说一声，我就安排", font: cjk) {
    print("     。 line: box end \\(e.box), ink end \\(e.ink); without 。 ink end \\(bare.ink)")
    CHECK("a closing 。: the ink ends well before the box (> 6 pt of blank)", e.box - e.ink > 6)
    CHECK("…but after the character before it (the 。 is counted)", e.ink > bare.ink)
} else { CHECK("CJK line measured", false) }
if let e = lineEnds("abc   ", font: cjk), let bare = lineEnds("abc", font: cjk) {
    CHECK("trailing blanks add nothing", abs(e.ink - bare.ink) < 0.01)
} else { CHECK("blank line measured", false) }
let latin = NSFont.systemFont(ofSize: 17)
if let e = lineEnds("Let me know and I will arrange it", font: latin) {
    CHECK("Latin text: the ink ends within 2 pt of the box", abs(e.box - e.ink) < 2)
} else { CHECK("Latin line measured", false) }
CHECK("a blank line has no ink", lineEnds("   ", font: latin) == nil)
exit(fails == 0 ? 0 : 1)
"""

print("[1–2] PreviewTuckRule + TuckInkExtent")
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("preview-tuck-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("rule and ink blocks compile standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("rule and ink checks all pass", status == 0 && !out.contains("❌"))
}

print("[3] source guards")
let lastLine = between(tuck, "private static func lastTextLine(in root: UIView) -> TextTail {", "return .line(text, rect)") ?? ""
check("the last line is measured by its ink, the old box only as a fallback",
      lastLine.contains("TuckInkExtent.horizontal(ofGlyphs: lineGlyphs")
      && lastLine.contains("?? layoutManager.boundingRect(forGlyphRange: lineGlyphs, in: text.textContainer)"))
check("the coordinator decides with PreviewTuckRule", tuck.contains("let tuck = PreviewTuckRule.shouldTuck(room: room, tucked: tucked,"))
check("the old thresholds are gone from PreviewTuckState",
      !(between(tuck, "struct PreviewTuckState {", "// BEGIN PreviewTuckRule") ?? "x").contains("static let enterRoom"))
check("the capsule margin is its own 24, still at least the tuck's entry room",
      tuck.contains("static let margin: CGFloat = 24") && !tuck.contains("static let margin = PreviewTuckState.enterRoom"))
check("the turn's end looks at the tuck again at once",
      (between(source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Bindings.swift"),
               "self?.resnapshotIfToolFoldsChanged(caller: \"toolFold-turnEnd\")", ".store(in: &subscriptions)") ?? "")
          .contains("self?.schedulePreviewTuckCheck()"))
check("the dwell only applies while streaming",
      tuck.contains("if tuck && !tucked && streaming && previewTuck.untuckedThisTurn,"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
