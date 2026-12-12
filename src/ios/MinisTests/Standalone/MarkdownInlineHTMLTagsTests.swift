#!/usr/bin/env swift
// [FEAT-261019-02] Markdown renders a small whitelist of inline HTML:
// <br> as a line break, <b>/<strong> <i>/<em> <u> <s>/<del>/<strike> <code>
// <sub> <sup> as styles. Everything else - unclosed tags, attributes, other
// tags, anything in code - stays as written. Shared spec and cases:
// src/shared/markdown/html-tags.md.
//
// This runs the SHIPPING parser, cmark included: MinisMarkdownParser.swift is
// linked into a scratch SwiftPM package together with the swift-cmark checkout
// Xcode already resolved (build/DerivedData/SourcePackages/checkouts), plus a
// driver. The app itself cannot be linked here (libish is device-only).
//   [1] required cases from the task, end to end through cmark
//   [2] boundaries: nesting, crossing tags, attributes, html blocks, code
//   [3] streaming: every prefix of a reply parses, and no text is swallowed
//   [4] cost: text without "<" skips the pass; timings for long text / tables
//
// Run: swift MarkdownInlineHTMLTagsTests.swift   (needs swift + a resolved
// Xcode build of Minis for the swift-cmark checkout)
import Foundation

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repo = ios.deletingLastPathComponent().deletingLastPathComponent()
let cmark = repo.appendingPathComponent("build/DerivedData/SourcePackages/checkouts/swift-cmark")
guard FileManager.default.fileExists(atPath: cmark.appendingPathComponent("Package.swift").path) else {
    print("❌ swift-cmark checkout not found at \(cmark.path) - build Minis in Xcode once first"); exit(1)
}

let pkg = FileManager.default.temporaryDirectory.appendingPathComponent("minis-md-html-tags-test")
let srcDir = pkg.appendingPathComponent("Sources/driver")
try? FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
try! """
// swift-tools-version:5.9
import PackageDescription
let package = Package(name: "driver", platforms: [.macOS(.v13)],
  dependencies: [.package(path: "\(cmark.path)")],
  targets: [.executableTarget(name: "driver", dependencies: [
    .product(name: "cmark-gfm", package: "swift-cmark"),
    .product(name: "cmark-gfm-extensions", package: "swift-cmark")])])
""".write(to: pkg.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
let parserCopy = srcDir.appendingPathComponent("MinisMarkdownParser.swift")
try? FileManager.default.removeItem(at: parserCopy)
try! FileManager.default.copyItem(at: ios.appendingPathComponent("Agent/Markdown/MinisMarkdownParser.swift"), to: parserCopy)

let driver = #"""
import Foundation

func result(_ label: String, _ cond: Bool) { print(cond ? "RESULT pass \(label)" : "RESULT FAIL \(label)") }
func blocks(_ md: String) -> [BlockNode] { MarkdownContent(md).blocks }
func inlines(_ md: String) -> [InlineNode] {
    guard case .paragraph(let c)? = blocks(md).first else { return [] }
    return c
}
/// The text a reader sees, tags kept only where they are shown as written.
func visible(_ nodes: [InlineNode]) -> String {
    nodes.map { n -> String in
        switch n {
        case .text(let t), .code(let t), .html(let t), .inlineMath(let t): return t
        case .softBreak: return " "
        case .lineBreak: return "\n"
        case .emphasis(let c), .strong(let c), .strikethrough(let c), .link(_, let c), .image(_, let c), .htmlStyle(_, let c):
            return visible(c)
        }
    }.joined()
}
func visible(_ bs: [BlockNode]) -> String {
    bs.map { b -> String in
        switch b {
        case .paragraph(let c), .heading(_, let c): return visible(c)
        case .codeBlock(_, let s), .htmlBlock(let s), .mathBlock(let s): return s
        case .table(_, let rows): return rows.map { $0.cells.map { visible($0.content) }.joined(separator: "\t") }.joined(separator: "\n")
        case .blockquote(let c): return visible(c)
        case .bulletedList(_, let items), .numberedList(_, _, let items): return items.map { visible($0.children) }.joined(separator: "\n")
        case .taskList(_, let items): return items.map { visible($0.children) }.joined(separator: "\n")
        case .thematicBreak: return ""
        }
    }.joined(separator: "\n")
}

// [1] required cases
for md in ["a<br>b", "a<br/>b", "a<br />b", "A<BR>b"] {
    let n = inlines(md)
    result("\(md) -> line break", n.count == 3 && n[1] == .lineBreak && visible(n) == "\(md.first!)\nb")
}
let table = blocks("| 列1 | 列2 |\n|---|---|\n| x<br>y | <b>粗</b> |")
if case .table(_, let rows)? = table.first, rows.count == 2 {
    result("table cell <br> -> two lines", rows[1].cells[0].content == [.text("x"), .lineBreak, .text("y")])
    result("table cell <b> -> bold", rows[1].cells[1].content == [.strong(children: [.text("粗")])])
} else { result("table parsed", false) }
result("<b>**双重**</b> nests", inlines("<b>**双重**</b>") == [.strong(children: [.strong(children: [.text("双重")])])])
result("<i>斜</i><u>下</u>", inlines("<i>斜</i><u>下</u>") == [.emphasis(children: [.text("斜")]), .htmlStyle(.underline, children: [.text("下")])])
result("<s>删</s>", inlines("<s>删</s>") == [.strikethrough(children: [.text("删")])])
result("<del> and <strike> strike too", inlines("<del>a</del><strike>b</strike>") == [.strikethrough(children: [.text("a")]), .strikethrough(children: [.text("b")])])
result("<strong> and <em>", inlines("<strong>a</strong><em>b</em>") == [.strong(children: [.text("a")]), .emphasis(children: [.text("b")])])
result("<sub> <sup>", inlines("H<sub>2</sub>O x<sup>2</sup>") == [.text("H"), .htmlStyle(.subscript, children: [.text("2")]), .text("O x"), .htmlStyle(.superscript, children: [.text("2")])])
result("<code> -> inline code", inlines("<code>let x</code>") == [.code("let x")])
result("inline code keeps <br>", inlines("x `a<br>b` y") == [.text("x "), .code("a<br>b"), .text(" y")])
if case .codeBlock(_, let s)? = blocks("```\na<br><b>b</b>\n```").first {
    result("fenced code keeps tags", s == "a<br><b>b</b>\n")
} else { result("fenced code parsed", false) }
result("unclosed <b>半截 stays as written", visible(inlines("<b>半截")) == "<b>半截")
result("lone <", visible(inlines("a < b")) == "a < b")
result("1 < 2 > 0", visible(inlines("1 < 2 > 0")) == "1 < 2 > 0")
result("<div>x</div> as written", visible(blocks("<div>x</div>")) == "<div>x</div>\n")
result("inline <div> as written", visible(inlines("a <div>x</div> b")) == "a <div>x</div> b")
result("<span style> as written", visible(inlines("a <span style=\"color:red\">x</span>")) == "a <span style=\"color:red\">x</span>")
result("<script> as written", visible(inlines("a <script>x</script>")) == "a <script>x</script>")

// [2] boundaries
result("newline after <br> adds no space", inlines("a<br>\nb") == [.text("a"), .lineBreak, .text("b")])
result("tag case-insensitive pair", inlines("<B>x</b>") == [.strong(children: [.text("x")])])
result("attributes are not whitelisted", visible(inlines("<b class=\"x\">y</b>")) == "<b class=\"x\">y</b>")
result("stray closing tag as written", visible(inlines("x</b>")) == "x</b>")
result("</br> as written", visible(inlines("a</br>b")) == "a</br>b")
result("<b/> as written", visible(inlines("a<b/>b")) == "a<b/>b")
result("crossing tags: inner one literal",
       inlines("<b>a<i>b</b>c</i>") == [.strong(children: [.text("a"), .html("<i>"), .text("b")]), .text("c"), .html("</i>")])
result("same tag nested", inlines("<b>a<b>b</b>c</b>") == [.strong(children: [.text("a"), .strong(children: [.text("b")]), .text("c")])])
result("<b> inside ** works", inlines("**a<b>b</b>**") == [.strong(children: [.text("a"), .strong(children: [.text("b")])])])
result("<br> inside <b>", inlines("<b>a<br>b</b>") == [.strong(children: [.text("a"), .lineBreak, .text("b")])])
result("<code> keeps <br> literal", inlines("<code>a<br>b</code>") == [.code("a<br>b")])
result("tag in a link label", inlines("[<b>x</b>](https://e.com)") == [.link(destination: "https://e.com", children: [.strong(children: [.text("x")])])])
result("list item", visible(blocks("- a<br>b")) == "a\nb")
result("heading", blocks("# a<b>b</b>") == [.heading(level: 1, content: [.text("a"), .strong(children: [.text("b")])])])
result("math restored inside <sup>", inlines("x<sup>$n$</sup>") == [.text("x"), .htmlStyle(.superscript, children: [.inlineMath("n")])])
result("html comment as written", visible(inlines("a <!-- c --> b")) == "a <!-- c --> b")
// [FEAT-261019-05] Writing a literal tag: escape it or use entities. Both reach
// the pass as plain text, never as a tag.
result("\\<br> renders a literal <br>", inlines("a\\<br>b") == [.text("a<br>b")])
result("&lt;br&gt; renders a literal <br>", inlines("a&lt;br&gt;b") == [.text("a<br>b")])
result("decoded entities are never styled", inlines("&lt;b&gt;x&lt;/b&gt;") == [.text("<b>x</b>")])
result("&amp;lt;br&amp;gt; stays one level", inlines("&amp;lt;br&amp;gt;") == [.text("&lt;br&gt;")])
result("escaped backslash: the <br> after it still breaks", inlines("a\\\\<br>b") == [.text("a\\"), .lineBreak, .text("b")])
if case .table(_, let rows)? = blocks("| c |\n|---|\n| x\\<br>y &lt;br&gt; |").first, rows.count == 2 {
    result("literal tags in a table cell", rows[1].cells[0].content == [.text("x<br>y <br>")])
} else { result("table parsed", false) }
let unclosed = String(repeating: "x<b>y ", count: 2000)
let t0 = CFAbsoluteTimeGetCurrent()
let unclosedShown = visible(inlines(unclosed))
let unclosedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
print(String(format: "BENCH 2000 unclosed <b> in one paragraph: %.1f ms", unclosedMs))
result("2000 unclosed <b>: as written, under 250 ms", unclosedShown == unclosed.trimmingCharacters(in: .whitespaces) && unclosedMs < 250)

// [3] streaming: every prefix, no character of text swallowed
let reply = "开头<b>粗体</b>中间<br>换行<i>斜<u>下划</u>体</i>尾巴<b>未闭合\n\n| 列 | 值 |\n|---|---|\n| 甲<br>乙 | <s>删</s> |\n"
let chars = Array(reply)
var crashedOrLost = 0
for end in 1...chars.count {
    let prefix = String(chars[..<end])
    let shown = visible(blocks(prefix))
    // Every CJK character received so far is on screen, in order.
    let expected = prefix.filter { $0.unicodeScalars.first!.value >= 0x4E00 }
    var it = shown.makeIterator()
    let ok = expected.allSatisfy { c in while let s = it.next() { if s == c { return true } }; return false }
    if !ok { crashedOrLost += 1; print("   lost text at prefix \(end): \(prefix.debugDescription)") }
}
result("streaming: \(chars.count) prefixes parse, none loses text", crashedOrLost == 0)

// [4] cost
func ms(_ n: Int, _ body: () -> Void) -> Double {
    let t = CFAbsoluteTimeGetCurrent(); for _ in 0..<n { body() }; return (CFAbsoluteTimeGetCurrent() - t) * 1000 / Double(n)
}
let para = String(repeating: "这是一段普通的中文段落，含有 **粗体**、`code` 和 [链接](https://e.com)。Some English text too. ", count: 20)
let longText = (0..<40).map { "## 标题 \($0)\n\n\(para)\n" }.joined(separator: "\n")
let row = "| 项目 | 说明 | 数值 |\n"
let longTable = "| a | b | c |\n|---|---|---|\n" + String(repeating: "| 名称 | 一段较长的说明文字 **加粗** | 123 |\n", count: 400)
let longTableTags = "| a | b | c |\n|---|---|---|\n" + String(repeating: "| 名称<br>别名 | 一段较长的<b>说明</b>文字 | <sup>123</sup> |\n", count: 400)
let longTextTags = longText.replacingOccurrences(of: "Some English", with: "Some<br><b>English</b>")
_ = row
for (label, md) in [("long text, no <", longText), ("long table, no <", longTable),
                    ("long text with tags", longTextTags), ("long table with tags", longTableTags)] {
    let total = ms(20) { _ = MarkdownContent(md) }
    let parsed = [BlockNode](markdown: md)
    let pass = ms(20) { _ = InlineHTMLTags.apply(parsed) }
    let skipped = !md.utf8.contains(UInt8(ascii: "<"))
    print(String(format: "BENCH %@: %d chars, MarkdownContent %.3f ms, tag pass %@", label, md.count, total,
                 skipped ? "skipped (no <)" : String(format: "%.3f ms (%.1f%%)", pass, pass / total * 100)))
}
"""#
try! driver.write(to: srcDir.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)

func run(_ args: [String], in dir: URL) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = args
    p.currentDirectoryURL = dir
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try! p.run()
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return (p.terminationStatus, out)
}

print("▶️  building the shipping parser with swift-cmark (release)…")
let (bc, bout) = run(["swift", "build", "-c", "release"], in: pkg)
guard bc == 0 else { print(bout); print("❌ build failed"); exit(1) }
let (_, out) = run([pkg.appendingPathComponent(".build/release/driver").path], in: pkg)
var failures = 0
for line in out.split(separator: "\n") {
    if line.hasPrefix("RESULT pass ") { print("  ✅ \(line.dropFirst(12))") }
    else if line.hasPrefix("RESULT FAIL ") { print("  ❌ \(line.dropFirst(12))"); failures += 1 }
    else if line.hasPrefix("BENCH ") { print("  ⏱  \(line.dropFirst(6))") }
    else { print("  \(line)") }
}
if !out.contains("RESULT") { print(out); failures += 1 }
print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
