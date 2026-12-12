#!/usr/bin/env swift
// [FEAT-261019-05] Plain-text paths treat the inline HTML whitelist the way the
// renderer does (src/shared/markdown/html-tags.md):
//   session-list preview / background-completion notification / global search
//   snippet  -> MarkdownStripper.plainText
//   read aloud -> VoiceTextSanitizer.sanitize
// <br> becomes a space (a newline for speech), whitelisted style tags lose
// their tags and keep their text, anything else stays as written. Code
// (fenced, indented, backtick spans) is never touched, and the two ways to
// write a literal tag - "\<br>" and "&lt;br&gt;" - give a literal "<br>".
//
// Compiled from the app's own files, no copies:
//   Shared/MarkdownStripper.swift
//   Providers/Voice/VoiceTextSanitizer.swift
//   Agent/Markdown/MinisMarkdownParser.swift, its node types and
//     InlineHTMLTags (the part before `MarkdownContent`, which needs cmark)
//
// Run: swift PlainTextHTMLTagsTests.swift   (needs swiftc)
import Foundation

var failures = 0
let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let stripper = source("Shared/MarkdownStripper.swift")
let voice = source("Providers/Voice/VoiceTextSanitizer.swift")
let parser = source("Agent/Markdown/MinisMarkdownParser.swift")
guard !stripper.isEmpty, !voice.isEmpty, let typesEnd = parser.range(of: "// MARK: - MarkdownContent") else {
    print("❌ sources not found"); exit(1)
}
let nodeTypes = String(parser[..<typesEnd.lowerBound])
    .components(separatedBy: "\n").filter { !$0.hasPrefix("import cmark") }.joined(separator: "\n")

let driver = #"""
import Foundation

func eq(_ label: String, _ actual: String, _ expected: String) {
    if actual == expected { print("RESULT pass \(label)") }
    else { print("RESULT FAIL \(label) — expected \(expected.debugDescription), got \(actual.debugDescription)") }
}
func ok(_ label: String, _ cond: Bool) { print(cond ? "RESULT pass \(label)" : "RESULT FAIL \(label)") }
func P(_ s: String) -> String { MarkdownStripper.plainText(s) }
func preview(_ s: String) -> String {
    MarkdownStripper.plainText(MarkdownStripper.previewSource(s), inlinePassCap: MarkdownStripper.inlinePassCap)
}

// [1] whitelist in previews
eq("a<br>b", P("a<br>b"), "a b")
eq("a<br/>b", P("a<br/>b"), "a b")
eq("a<br />b", P("a<br />b"), "a b")
eq("A<BR>b", P("A<BR>b"), "A b")
eq("style tags dropped, text kept",
   P("<b>粗</b> <i>斜</i> <u>u</u> <s>s</s> <del>d</del> <strike>k</strike> <strong>S</strong> <em>E</em> <code>c</code> H<sub>2</sub>O x<sup>2</sup>"),
   "粗 斜 u s d k S E c H2O x2")
eq("<b>**双重**</b>", P("<b>**双重**</b>"), "双重")
eq("unclosed <b> also dropped (open and close both count)", P("<b>半截"), "半截")
eq("list item", P("- 第一行<br>第二行 <b>粗</b>"), "第一行 第二行 粗")
eq("preview pipeline", preview("开头<br>第二行 <b>粗体</b>"), "开头 第二行 粗体")

// [2] outside the whitelist: as written
eq("<div>", P("<div>x</div>"), "<div>x</div>")
eq("<a href>", P("<a href=x>y</a>"), "<a href=x>y</a>")
eq("<span style>", P("<span style=\"c\">y</span>"), "<span style=\"c\">y</span>")
eq("<b class=x> kept, its </b> dropped", P("<b class=x>y</b>"), "<b class=x>y")
eq("<b/>", P("a<b/>b"), "a<b/>b")
eq("</br>", P("a</br>b"), "a</br>b")
eq("lone <", P("a < b"), "a < b")
eq("1 < 2 > 0", P("1 < 2 > 0"), "1 < 2 > 0")
eq("comment", P("a <!-- c --> b"), "a <!-- c --> b")
eq("autolink untouched", P("see <https://e.com/a>"), "see https://e.com/a")

// [3] code is never touched
eq("inline code keeps <br>", P("x `a<br>b` y"), "x a<br>b y")
eq("inline code keeps <b>", P("x `<b>y</b>` z"), "x <b>y</b> z")
eq("double-backtick span", P("x ``a`<br>`b`` y"), "x a<br>b y")
// The "~" / "`" left around these two are the older regex passes (the ~~ strike
// and `code` patterns reach across lines), unchanged here; the point is the code.
let tilde = P("~~~\na<br>b\n~~~\nafter<br>x")
ok("~~~ fence content as written (\(tilde))", tilde.contains("a<br>b") && tilde.hasSuffix("after x"))
let open = P("before<br>x\n```\na<br>b")
ok("unclosed ``` fence as written (\(open))", open.hasPrefix("before x") && open.hasSuffix("a<br>b"))
eq("indented code as written", P("para\n\n    a<br>b\n\nafter<br>c"), "para a<br>b after c")
eq("indented continuation of a list item is prose", P("- item\n    more<br>x"), "item more x")
eq("closed ``` fence dropped as before", P("a<br>b\n```\nc<br>d\n```\ne"), "a b e")
eq("<code>…</code> keeps its text as written (as rendered)", P("x <code>a<br>b</code> y"), "x a<br>b y")
eq("unclosed <code> is just a dropped tag", P("x <code>a<br>b"), "x a b")

// [4] literal tags outside code
eq("\\<br> is a literal <br>", P("a\\<br>b"), "a<br>b")
eq("&lt;br&gt; is a literal <br>", P("a&lt;br&gt;b"), "a<br>b")
eq("decoded entities are never tag-processed", P("&lt;b&gt;x&lt;/b&gt;"), "<b>x</b>")
eq("&amp;lt; stays one level", P("&amp;lt;br&amp;gt;"), "&lt;br&gt;")
eq("\\& keeps the entity text", P("a\\&lt;b"), "a&lt;b")
eq("escaped backslash: the <br> after it is a tag", P("a\\\\<br>b"), "a\\\\ b")
eq("other entities untouched", P("a &nbsp; & b &copy;"), "a &nbsp; & b &copy;")
eq("entity inside code untouched", P("`&lt;br&gt;`"), "&lt;br&gt;")

// [5] fast path
let plain = "这是一段没有尖括号也没有与号的普通文字 **粗体** 和 `code`。"
ok("no < or &: pass returns its input", MarkdownStripper.stripInlineHTMLTags(plain) == plain)

// [6] search snippets: the line of a hit in a code block
let msg = "看这里\n```\nx<br>y\n```\n结论<br>z\n\n    indented<br>q"
func offset(_ needle: String) -> Int { msg.utf8.distance(from: msg.startIndex, to: msg.range(of: needle)!.lowerBound) }
ok("hit in fenced code -> code", MarkdownStripper.isInCodeBlock(msg, byteOffset: offset("x<br>y")))
ok("hit in prose -> not code", !MarkdownStripper.isInCodeBlock(msg, byteOffset: offset("结论")))
ok("hit in indented code -> code", MarkdownStripper.isInCodeBlock(msg, byteOffset: offset("indented")))
ok("fence line itself -> code", MarkdownStripper.isInCodeBlock(msg, byteOffset: offset("```")))

// [7] read aloud
eq("speech: <br> is a pause, tags are not read", VoiceTextSanitizer.sanitize("第一行<br>第二行 <b>粗体</b>"), "第一行\n第二行 粗体")
eq("speech: code span keeps its text", VoiceTextSanitizer.sanitize("看 `a<br>b` 这里"), "看 a<br>b 这里")
eq("speech: escaped tag is literal", VoiceTextSanitizer.sanitize("写 \\<br> 就好"), "写 <br> 就好")

// [8] cost of the pass on preview-sized input
func ms(_ n: Int, _ body: () -> Void) -> Double {
    let t = CFAbsoluteTimeGetCurrent(); for _ in 0..<n { body() }; return (CFAbsoluteTimeGetCurrent() - t) * 1000 / Double(n)
}
let noTag = String(repeating: "一段普通的回复文字，含 **粗体** 和 `code`，没有任何标签。", count: 30)
let withTags = String(repeating: "一段回复<br>含 <b>粗体</b> 和 `a<br>b`，以及 &lt;br&gt;。", count: 30)
for (label, s) in [("preview, no tag", noTag), ("preview, tags", withTags)] {
    let full = ms(2000) { _ = preview(s) }
    let pass = ms(2000) { _ = MarkdownStripper.stripInlineHTMLTags(MarkdownStripper.previewSource(s)) }
    print(String(format: "BENCH %@: plainText(previewSource) %.4f ms, tag pass alone %.4f ms", label, full, pass))
}
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("minis-plaintext-html-tags-test")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let files = [("nodes.swift", nodeTypes), ("stripper.swift", stripper), ("voice.swift", voice), ("main.swift", driver)].map { name, text in
    let url = tmp.appendingPathComponent(name)
    try! text.write(to: url, atomically: true, encoding: .utf8)
    return url.path
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return (p.terminationStatus, out)
}
let bin = tmp.appendingPathComponent("driver")
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-O"] + files + ["-o", bin.path])
guard cc == 0 else { print(ccOut); print("❌ compile failed"); exit(1) }
let (_, out) = run(bin.path, [])
for line in out.split(separator: "\n") {
    if line.hasPrefix("RESULT pass ") { print("  ✅ \(line.dropFirst(12))") }
    else if line.hasPrefix("RESULT FAIL ") { print("  ❌ \(line.dropFirst(12))"); failures += 1 }
    else if line.hasPrefix("BENCH ") { print("  ⏱  \(line.dropFirst(6))") }
    else { print("  \(line)") }
}
if !out.contains("RESULT") { failures += 1 }
print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
