#!/usr/bin/env swift
// [FIX-261029-12] "Copy Full Reply" on a long reply copied only part of it:
// a finished reply over 4000 characters is split into several text blocks
// when it is loaded, one text view each, and the text view's menu copied only
// its own piece. Compiles the REAL full-reply-copy block of
// Views/Chat/Markdown/TextKit/SelectableMarkdownTextView+EditMenu.swift with
// the REAL splitter (Agent/Markdown/MarkdownSegments.swift) and checks:
//   [1] split -> copy round trip: several pieces, a very long reply, a code
//       block across the cut, Chinese and emoji, piece boundaries (exactly
//       4000 / 4001 characters, several blank lines at a cut), the same text
//       from whichever piece is pressed
//   [2] what stays out: a tool call or thinking block between text, an
//       unknown block, a short reply (a run of one, copied as before)
//   [3] source guards: the three Copy Full Reply actions read the whole run,
//       the text view gets the message's blocks, the split thresholds and
//       the card menu's "Copy All" unchanged
//
// Run: swift CopyFullReplySplitTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let menuSrc = source("Views/Chat/Markdown/TextKit/SelectableMarkdownTextView+EditMenu.swift")
guard let a = menuSrc.range(of: "// BEGIN full-reply-copy"),
      let b = menuSrc.range(of: "// END full-reply-copy") else {
    print("❌ full-reply-copy markers not found"); exit(1)
}
let block = String(menuSrc[a.lowerBound..<b.upperBound])
let splitter = source("Agent/Markdown/MarkdownSegments.swift")
guard splitter.contains("func splitMarkdownIntoSegments") else {
    print("❌ splitMarkdownIntoSegments not found"); exit(1)
}

var guardFailures = 0
var guardPasses = 0
func guardCheck(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if cond { guardPasses += 1 } else { guardFailures += 1 }
}
print("▶️  3. source guards")
func body(_ src: String, from start: String, length: Int = 1200) -> String {
    guard let r = src.range(of: start) else { return "" }
    return String(src[r.lowerBound...].prefix(length))
}
let copyMd = body(menuSrc, from: "@objc func copyMarkdown(_ sender: Any?)", length: 700)
guardCheck("Copy as Markdown copies the whole run when the reply was split",
           copyMd.contains("let run = fullReplyRun()")
           && copyMd.contains("run.count > 1 ? FullReplyCopy.markdown(run) : rawMarkdown"))
guardCheck("Copy as Markdown still normalizes LaTeX delimiters",
           copyMd.contains("FullReplyCopy.normalizingMathDelimiters(md)"))
let rich = body(menuSrc, from: "@objc func copyFullRichText(_ sender: Any?)", length: 800)
guardCheck("Copy as Rich Text copies the whole reply (RTF and plain fallback)",
           rich.contains("let text = fullReplyAttributedText()")
           && rich.contains("text.data(from: full")
           && rich.contains("SelectionTextExpander.expand(text, in: full, includeCode: true)"))
let plain = body(menuSrc, from: "@objc func copyFullPlainText(_ sender: Any?)", length: 500)
guardCheck("Copy as Plain Text copies the whole reply",
           plain.contains("let text = fullReplyAttributedText()")
           && plain.contains("SelectionTextExpander.expand(text, in: NSRange(location: 0, length: text.length), includeCode: true)"))
let attr = body(menuSrc, from: "func fullReplyAttributedText() -> NSAttributedString", length: 1000)
guardCheck("a reply that was not split copies this view's own text, as before",
           attr.contains("guard run.count > 1 else { return own }"))
guardCheck("the other pieces render with the view's renderer settings",
           attr.contains("MarkdownNSRenderer(baseFontSize: FontSettings.shared.scaledMessage(16.5))")
           && attr.contains("MarkdownContent(prepareMarkdownForRender(block.content))")
           && source("Views/Chat/Markdown/Bridge/SelectableMarkdownView+Coordinator.swift")
               .contains("MarkdownNSRenderer(baseFontSize: FontSettings.shared.scaledMessage(16.5))"))
guardCheck("the pressed piece keeps its own rendered text",
           attr.contains("if block.id == copyBlockId {\n                out.append(own)"))
guardCheck("selection Copy is unchanged (selected range, else this view)",
           menuSrc.contains("override func copy(_ sender: Any?) {\n        let range = selectedRange.length > 0 ? selectedRange : NSRange(location: 0, length: attributedText.length)"))
let bridge = source("Views/Chat/Markdown/Bridge/SelectableMarkdownView.swift")
guardCheck("the bridge hands the block id and the block list to the text view in makeUIView and updateUIView",
           bridge.components(separatedBy: "textView.copyBlockId = blockId\n        textView.fullReplyBlocks = fullReplyBlocks").count == 3)
guardCheck("the block list is optional (nil outside a chat reply)",
           bridge.contains("var fullReplyBlocks: (() -> [FullReplyCopy.Block])? = nil"))
let blockView = source("Views/Chat/AssistantBlockView.swift")
guardCheck("a reply's text block passes its message's blocks, read at tap time",
           blockView.contains("fullReplyBlocks: { [message] in\n                message.blocks.map {")
           && blockView.contains("if case .text = $0.kind { return FullReplyCopy.Block(id: $0.id, isText: true, content: $0.content) }")
           && blockView.contains("return FullReplyCopy.Block(id: $0.id, isText: false, content: \"\")"))
let conversion = source("Agent/Chat/RawMessage+Conversion.swift")
guardCheck("the load-time split is still 4000 / 4000 (what section 1 replays)",
           conversion.contains("private static let longTextSplitThreshold = 4000")
           && conversion.contains("private static let longTextSegmentTarget = 4000")
           && conversion.contains("let segments = splitMarkdownIntoSegments(text, targetSize: longTextSegmentTarget)"))
let footer = source("Agent/MessageList/CollectionViewMessageListV3/Cells/BridgedAssistantBlockV3.swift")
guardCheck("the cell menu's Copy All still joins every text block of the message",
           footer.contains(".filter { if case .text = $0.kind { return true }; return false }\n                            .map(\\.content).joined(separator: \"\\n\\n\")"))

let main = #"""
import Foundation

var failures = 0
var passes = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if cond { passes += 1 } else { failures += 1 }
}
typealias C = FullReplyCopy

/// The load path: RawMessage.splitLongAssistantText (threshold and target 4000).
func loadSplit(_ text: String) -> [String] {
    guard text.count > 4000 else { return [text] }
    let segments = splitMarkdownIntoSegments(text, targetSize: 4000)
    guard !segments.isEmpty, segments.reduce(0, { $0 + $1.count }) >= text.count / 2 else { return [text] }
    return segments
}
func textBlocks(_ pieces: [String]) -> [C.Block] {
    pieces.map { C.Block(id: UUID(), isText: true, content: $0) }
}
/// What Copy as Markdown copies when piece `i` is pressed.
func copied(_ blocks: [C.Block], pressing i: Int) -> String? {
    let run = C.run(of: blocks[i].id, in: blocks)
    return run.count > 1 ? C.markdown(run) : nil
}
func roundTrip(_ label: String, _ text: String, minPieces: Int) {
    let pieces = loadSplit(text)
    let blocks = textBlocks(pieces)
    check("\(label): split into \(pieces.count) pieces (>= \(minPieces))", pieces.count >= minPieces)
    let all = (0..<blocks.count).map { copied(blocks, pressing: $0) }
    check("\(label): every piece copies the whole reply", all.allSatisfy { $0 == text })
}

func paragraph(_ n: Int, _ word: String = "Lorem ipsum dolor sit amet") -> String {
    "Paragraph \(n). " + Array(repeating: word, count: 12).joined(separator: " ") + "."
}

print("▶️  1. split -> copy round trip")
let three = (1...30).map { paragraph($0) }.joined(separator: "\n\n")
roundTrip("three-piece reply (\(three.count) chars)", three, minPieces: 3)
let pieces3 = loadSplit(three)
check("the old behaviour copied one piece only (the bug)", pieces3[0] != three && pieces3[0].count < three.count)

let veryLong = (1...600).map { paragraph($0) }.joined(separator: "\n\n")
roundTrip("very long reply (\(veryLong.count) chars)", veryLong, minPieces: 20)

let fence = "```swift\n" + (1...200).map { "let value\($0) = \($0) // keep\n\n// blank lines inside the fence" }.joined(separator: "\n") + "\n```"
let withCode = (1...8).map { paragraph($0) }.joined(separator: "\n\n") + "\n\n" + fence + "\n\n" + (9...20).map { paragraph($0) }.joined(separator: "\n\n")
roundTrip("code block longer than a piece", withCode, minPieces: 2)
check("no piece cuts inside the code block", loadSplit(withCode).allSatisfy { piece in
    piece.components(separatedBy: "```").count % 2 == 1
})

let cjk = (1...40).map { "第\($0)段：这是一个包含中文、表情 😀👨‍👩‍👧‍👦🇹🇼 和标点的段落，用来检查分段边界不会切坏字符。" + String(repeating: "长回复内容，", count: 12) }.joined(separator: "\n\n")
roundTrip("Chinese and emoji (\(cjk.count) chars)", cjk, minPieces: 2)

let atLimit = String(repeating: "a", count: 3000) + "\n\n" + String(repeating: "b", count: 998)
check("exactly 4000 characters stays one block", atLimit.count == 4000 && loadSplit(atLimit) == [atLimit])
let atLimitBlocks = textBlocks(loadSplit(atLimit))
check("a one-block reply is copied by the view itself (run of one)", copied(atLimitBlocks, pressing: 0) == nil
      && C.run(of: atLimitBlocks[0].id, in: atLimitBlocks).count == 1)
let overLimit = String(repeating: "a", count: 4100) + "\n\n" + String(repeating: "b", count: 50)
roundTrip("4001+ characters with one blank line after the target", overLimit, minPieces: 2)
let noBreak = String(repeating: "x", count: 9000)
check("no blank line to cut at -> one block", loadSplit(noBreak) == [noBreak])

let manyBlanks = String(repeating: "c", count: 4100) + "\n\n\n\n" + String(repeating: "d", count: 100) + "\n\n" + String(repeating: "e", count: 4100)
roundTrip("several blank lines at the cut", manyBlanks, minPieces: 2)

let headings = (1...12).map { "## Section \($0)\n\n" + paragraph($0) + "\n\n- item one\n- item two\n\n> quote \($0)" }.joined(separator: "\n\n---\n\n")
roundTrip("headings, lists, quotes and rules", String(repeating: headings + "\n\n", count: 2).trimmingCharacters(in: .newlines), minPieces: 2)

print("\n▶️  2. what stays out")
let id = { UUID() }
let t1 = C.Block(id: id(), isText: true, content: "Before the tool.")
let tool = C.Block(id: id(), isText: false, content: "")
let p1 = C.Block(id: id(), isText: true, content: "piece one")
let p2 = C.Block(id: id(), isText: true, content: "piece two")
let p3 = C.Block(id: id(), isText: true, content: "piece three")
let thinking = C.Block(id: id(), isText: false, content: "")
let tail = C.Block(id: id(), isText: true, content: "After thinking.")
let mixed = [t1, tool, p1, p2, p3, thinking, tail]
check("text before a tool call is not pulled in", C.run(of: p2.id, in: mixed) == [p1, p2, p3])
check("text after a thinking block is not pulled in", C.run(of: p3.id, in: mixed).last == p3)
check("a text block alone between a tool and a thinking block is a run of one", C.run(of: tail.id, in: mixed) == [tail])
check("pressing the first, middle or last piece gives the same run",
      C.run(of: p1.id, in: mixed) == C.run(of: p3.id, in: mixed))
check("markdown joins the run with a blank line", C.markdown([p1, p2, p3]) == "piece one\n\npiece two\n\npiece three")
check("empty pieces add no extra blank lines", C.markdown([p1, C.Block(id: id(), isText: true, content: ""), p2]) == "piece one\n\npiece two")
check("an unknown block -> empty run (the view copies itself)", C.run(of: UUID(), in: mixed).isEmpty)
check("a nil block id -> empty run", C.run(of: nil, in: mixed).isEmpty)
check("a non-text block id -> empty run", C.run(of: tool.id, in: mixed).isEmpty)
check("no blocks (no provider) -> empty run", C.run(of: p1.id, in: []).isEmpty)
let short = "A short reply with **bold** and `code`."
let shortBlocks = textBlocks(loadSplit(short))
check("a short reply is one block and copied as before", shortBlocks.count == 1 && copied(shortBlocks, pressing: 0) == nil)

check("LaTeX delimiters become $ / $$",
      C.normalizingMathDelimiters(#"inline \(x^2\) and \[E=mc^2\]"#) == "inline $x^2$ and $$E=mc^2$$")
check("text without delimiters is unchanged", C.normalizingMathDelimiters(three) == three)

print("")
print("RESULT pass=\(passes) fail=\(failures)")
exit(failures == 0 ? 0 : 1)
"""#

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("copy-full-reply-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let files: [(String, String)] = [("Copy.swift", "import Foundation\n" + block),
                                 ("Segments.swift", splitter),
                                 ("main.swift", main)]
for (n, c) in files { try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }
let bin = dir.appendingPathComponent("t").path

func run(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    try! p.run()
    p.waitUntilExit()
    return p.terminationStatus
}
let compile = run("/usr/bin/xcrun", ["swiftc", "-O", "-target", "arm64-apple-macos15"] + files.map { dir.appendingPathComponent($0.0).path } + ["-o", bin])
guard compile == 0 else { print("❌ compile failed"); exit(1) }
print("")
let status = run(bin, [])
print("GUARDS pass=\(guardPasses) fail=\(guardFailures)")
exit(status == 0 && guardFailures == 0 ? 0 : 1)
