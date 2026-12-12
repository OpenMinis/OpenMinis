#!/usr/bin/env swift
// [FEAT-261019-11 GH#467] "Show full thinking": the sheet renders the full
// thinking text in chunks. Compiles the REAL ThinkingFullPaging block of
// Views/Chat/AIChatView/Sheets/ThinkingFullSheet.swift and checks:
//   [1] chunking: empty text, exactly one chunk, many chunks, a very long
//       single line, emoji / CJK / CRLF never split, joined chunks == text
//   [2] reveal window: initial count (chunk and byte caps), next batch,
//       hasMore, rendered characters, the slow-batch watchdog, display text
//   [3] source guards: the entry only when not streaming, the existing tail
//       window and hint unchanged, Copy All copies the full text, chunks in a
//       LazyVStack, the sheet presented from the top view controller
//
// Run: swift ThinkingFullPagingTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let sheetSrc = source("Views/Chat/AIChatView/Sheets/ThinkingFullSheet.swift")
guard let a = sheetSrc.range(of: "// BEGIN thinking-full-paging"),
      let b = sheetSrc.range(of: "// END thinking-full-paging") else {
    print("❌ thinking-full-paging markers not found"); exit(1)
}
let block = String(sheetSrc[a.lowerBound..<b.upperBound])

var guardFailures = 0
var guardPasses = 0
func guardCheck(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if cond { guardPasses += 1 } else { guardFailures += 1 }
}
print("▶️  3. source guards")
let view = source("Views/Chat/AssistantBlockView.swift")
guardCheck("entry is inside `if !isStreaming` and opens the sheet with the full content",
           view.contains("if !isStreaming {\n                                        Button {\n                                            ThinkingFullSheet.present(text: block.content)"))
guardCheck("tail window 2000 / 8000 unchanged", view.contains("let windowSize = isStreaming ? 2000 : 8000"))
guardCheck("\"Showing last …\" hint unchanged",
           view.contains(#"Text("Showing last \(displayContent.count / 1000)K of \(total / 1000)K characters", comment: "Thinking window truncation hint")"#))
guardCheck("Copy All copies the full text, not the rendered part",
           sheetSrc.contains("UIPasteboard.general.string = text"))
guardCheck("chunks render in a LazyVStack, selectable",
           sheetSrc.contains("LazyVStack(alignment: .leading, spacing: 0)") && sheetSrc.contains(".textSelection(.enabled)"))
guardCheck("chunking runs off the main thread",
           sheetSrc.contains("Task.detached(priority: .userInitiated) { ThinkingFullPaging.chunks(t) }"))
guardCheck("presented from the top view controller (survives cell reuse)",
           sheetSrc.contains("top.present(host, animated: true)"))
guardCheck("auto-load is throttled and slow batches shrink the batch",
           sheetSrc.contains("since >= ThinkingFullPaging.autoLoadMinInterval")
           && sheetSrc.contains("ThinkingFullPaging.adaptedBatch(current: batch, lastBatchSeconds: seconds)"))
guardCheck("the sheet lives in a synchronized folder (no project.pbxproj entry needed)",
           source("Minis.xcodeproj/project.pbxproj").contains("isa = PBXFileSystemSynchronizedRootGroup; explicitFileTypes = {}; explicitFolders = (); path = AIChatView;"))
let catalog = source("Localizable.xcstrings")
guardCheck("new strings are in the catalog",
           ["Show full thinking", "Full Thinking", "%lld characters in total", "Showing %lld of %lld characters - load more", "Copy All", "Copied", "Close"]
               .allSatisfy { catalog.contains("\"\($0)\" : {") })

let main = #"""
import Foundation

var failures = 0
var passes = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if cond { passes += 1 } else { failures += 1 }
}
typealias P = ThinkingFullPaging

print("▶️  1. chunking")
check("empty text -> no chunks", P.chunks("").isEmpty)
check("empty text -> initial 0, nothing more", P.initialCount([]) == 0 && !P.hasMore(revealed: 0, total: 0))

let short = "one line"
check("one short line -> one chunk equal to the text", P.chunks(short) == [short])

let forty = (1...40).map { "line \($0)" }.joined(separator: "\n") + "\n"
let fortyChunks = P.chunks(forty)
check("exactly 40 lines (with final newline) -> exactly one chunk", fortyChunks.count == 1 && fortyChunks[0] == forty)
check("41st line starts a second chunk", P.chunks(forty + "line 41").count == 2)

let many = (1...1000).map { "thought \($0): something to consider" }.joined(separator: "\n")
let manyChunks = P.chunks(many)
check("1000 lines -> 25 chunks of 40 lines", manyChunks.count == 25)
check("every chunk <= 40 lines", manyChunks.allSatisfy { $0.filter(\.isNewline).count <= 40 })
check("joined chunks == original text (many lines)", manyChunks.joined() == many)

let longLine = String(repeating: "abcdefghij", count: 500) // 5000 chars, no newline
let longChunks = P.chunks(longLine)
check("5000-char single line -> 2000 / 2000 / 1000", longChunks.map(\.count) == [2000, 2000, 1000])
check("joined chunks == original text (long line)", longChunks.joined() == longLine)
check("no chunk over maxChars", P.chunks(longLine + "\n" + many).allSatisfy { $0.count <= P.maxChars })

let family = "👨‍👩‍👧‍👦"
let emoji = String(repeating: family + "思考", count: 1500) // 4500 Characters
let emojiChunks = P.chunks(emoji)
check("emoji ZWJ sequences and CJK are never split", emojiChunks.allSatisfy { chunk in
    chunk.allSatisfy { $0 == Character(family) || $0 == "思" || $0 == "考" }
})
check("joined chunks == original text (emoji / CJK)", emojiChunks.joined() == emoji)
check("emoji chunk sizes count Characters, not bytes", emojiChunks.map(\.count) == [2000, 2000, 500])

let crlf = (1...50).map { "r\($0)" }.joined(separator: "\r\n")
let crlfChunks = P.chunks(crlf)
check("CRLF counts as one line break and is kept", crlfChunks.count == 2 && crlfChunks.joined() == crlf)

check("copy content (all chunks) == original text for a mixed thought",
      P.chunks("# Plan\n" + longLine + "\n" + emoji + "\r\n" + many).joined() == "# Plan\n" + longLine + "\n" + emoji + "\r\n" + many)

print("\n▶️  2. reveal window")
check("initial count capped at 5 chunks", P.initialCount(manyChunks) == 5)
let cjk = String(repeating: "思", count: 10_000) // 3 bytes each
let cjkChunks = P.chunks(cjk)
check("initial count stops at the 10 KB byte cap (2000 CJK = 6 KB per chunk -> 2)", P.initialCount(cjkChunks) == 2)
check("initial count is at least 1 with any text", P.initialCount([String(repeating: "x", count: 20_000)]) == 1)
check("next batch adds 5", P.nextCount(revealed: 5, total: 25, batch: 5) == 10)
check("next batch never passes the end", P.nextCount(revealed: 23, total: 25, batch: 5) == 25)
check("a batch of 0 still advances by 1", P.nextCount(revealed: 3, total: 25, batch: 0) == 4)
check("hasMore until everything is revealed", P.hasMore(revealed: 24, total: 25) && !P.hasMore(revealed: 25, total: 25))
check("rendered characters of the first 2 chunks", P.renderedCharacters(longChunks, revealed: 2) == 4000)
check("rendered characters of all chunks == text length", P.renderedCharacters(manyChunks, revealed: manyChunks.count) == many.count)
check("rendered characters with 0 revealed", P.renderedCharacters(manyChunks, revealed: 0) == 0)
check("watchdog: slow batch -> 1 chunk at a time", P.adaptedBatch(current: 5, lastBatchSeconds: 0.9) == 1)
check("watchdog: fast batch keeps the size", P.adaptedBatch(current: 5, lastBatchSeconds: 0.05) == 5)
check("display text drops one trailing newline", P.displayText("a\nb\n") == "a\nb" && P.displayText("a\r\n") == "a")
check("display text keeps text without a trailing newline", P.displayText("abc") == "abc")

print("")
print("RESULT pass=\(passes) fail=\(failures)")
exit(failures == 0 ? 0 : 1)
"""#

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("thinking-full-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let files: [(String, String)] = [("Paging.swift", "import Foundation\n" + block), ("main.swift", main)]
for (n, c) in files { try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }
let bin = dir.appendingPathComponent("t").path

func run(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}
let rc = run("/usr/bin/xcrun", ["swiftc", "-O", "-target", "arm64-apple-macos15", "-o", bin] + files.map { dir.appendingPathComponent($0.0).path })
guard rc == 0 else { print("❌ compile failed"); exit(1) }
print("")
let code = run(bin, [])
print("GUARDS pass=\(guardPasses) fail=\(guardFailures)")
exit(code == 0 && guardFailures == 0 ? 0 : 1)
