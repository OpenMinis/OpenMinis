#!/usr/bin/env swift
// [T-ios-mention-select-range] TestFlight 1.16(3) SIGABRT
//
// selectMention(_:) raised an NSRangeException from
// -[NSString replacingCharactersInRange:withString:]
// (AIChatViewModel+MentionMenu.swift:233, tapped from the mention menu).
//
// Root cause: `mentionAnchor` could outlive the `@` it pointed at. When the
// picker opened in deferred mode (index still scanning) and the user deleted
// the `@` (or the composer was cleared) inside the 250 ms grace window, the
// no-anchor branch of updateMentionMenuState only reset state when the menu
// was already SHOWN - so the anchor stayed, and the deferred task then showed
// the menu anyway. Tapping a row with the text now shorter than the anchor
// clamped `anchor` to `length`, started the scan at `length + 1` and built
// NSRange(location: length, length: 1): out of bounds. With a stale anchor
// still inside the text it silently replaced the wrong characters.
//
// Now the span is computed by MentionInsertion.replace, which refuses an
// anchor that is out of range or does not sit on `@`; the no-anchor branch
// always forgets the anchor; the deferred presentation does not open the menu
// once the anchor is gone.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'MentionSelectRange*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let src = (try? String(contentsOf: iosRoot.appendingPathComponent("Agent/Chat/AIChatViewModel+MentionMenu.swift"), encoding: .utf8)) ?? ""

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

guard let b = src.range(of: "// BEGIN MentionInsertion\n"),
      let e = src.range(of: "// END MentionInsertion", range: b.upperBound..<src.endIndex) else {
    print("❌ BEGIN/END MentionInsertion block not found in AIChatViewModel+MentionMenu.swift")
    exit(1)
}
let block = String(src[b.upperBound..<e.lowerBound])

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
print("▶️  normal insertion")
let r1 = MentionInsertion.replace(text: "see @rea", anchor: 4, path: "/root/README.md")
check("replaces the @token, keeps a trailing space", r1?.text == "see @/root/README.md ")
check("caret after the space", r1?.caret == ("see @/root/README.md " as NSString).length)
let r2 = MentionInsertion.replace(text: "@a tail", anchor: 0, path: "/x")
check("stops at whitespace, keeps the tail", r2?.text == "@/x  tail")
let r3 = MentionInsertion.replace(text: "hi @", anchor: 3, path: "/p")
check("bare @ at the end", r3?.text == "hi @/p ")
let r4 = MentionInsertion.replace(text: "😀 @f", anchor: 3, path: "/p")
check("UTF-16 offsets after an emoji", r4?.text == "😀 @/p ")

print("\n▶️  stale anchors (the crash)")
check("anchor == length (the `@` was deleted): nil, no exception",
      MentionInsertion.replace(text: "see ", anchor: 4, path: "/p") == nil)
check("anchor past the end: nil", MentionInsertion.replace(text: "", anchor: 5, path: "/p") == nil)
check("anchor not on `@`: nil (would replace the wrong text)",
      MentionInsertion.replace(text: "see more", anchor: 4, path: "/p") == nil)
check("negative anchor: nil", MentionInsertion.replace(text: "@x", anchor: -1, path: "/p") == nil)
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mention-range-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (block + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1 }

print("\n▶️  wiring (source guards)")
let select: String = {
    guard let s = src.range(of: "func selectMention(_ entry: FileMentionEntry) {"),
          let e = src.range(of: "// BEGIN MentionInsertion", range: s.upperBound..<src.endIndex) else { return "" }
    return String(src[s.lowerBound..<e.lowerBound])
}()
check("selectMention goes through MentionInsertion.replace", select.contains("MentionInsertion.replace("))
check("…and no longer calls replacingCharacters itself", !select.contains("replacingCharacters"))
check("the no-anchor branch forgets the anchor even when the menu is not shown",
      src.contains("guard anchor >= 0 else {\n            mentionAnchor = -1"))
check("the deferred presentation does not open once the anchor is gone",
      src.contains("guard self.mentionAnchor >= 0 else {"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
