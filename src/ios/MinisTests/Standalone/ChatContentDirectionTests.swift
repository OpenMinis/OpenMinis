#!/usr/bin/env swift
// [FEAT-261105-13] Chat content follows its own text direction.
//
// Run: swift ChatContentDirectionTests.swift
//
// Part 1 compiles the shipping first-strong-character rule
// (Shared/BundleLanguageOverride.swift, ContentDirection) and checks it
// against openings of every kind. Part 2 compiles the shipping Markdown pass
// (Views/Chat/Markdown/Support/MarkdownContentDirection.swift) against AppKit
// - the same NSAttributedString / NSParagraphStyle API as UIKit - and checks
// the per-element decisions on attributed strings shaped like the renderer's
// output. Part 3 checks the wiring in the sources.
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) — expected true, got false")
    if !cond { failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func codeOnly(_ src: String) -> String {
    src.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}

// MARK: - Build a driver from the shipping sources

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("content-dir-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let helper = tmp.appendingPathComponent("BundleLanguageOverride.swift")
try! source("Shared/BundleLanguageOverride.swift")
    .replacingOccurrences(of: "#if os(macOS)", with: "#if IOS_BRANCH_UNDER_TEST_IS_NOT_MAC")
    .write(to: helper, atomically: true, encoding: .utf8)
let pass = tmp.appendingPathComponent("MarkdownContentDirection.swift")
try! source("Views/Chat/Markdown/Support/MarkdownContentDirection.swift")
    .replacingOccurrences(of: "import UIKit", with: "import AppKit")
    .write(to: pass, atomically: true, encoding: .utf8)
let driver = tmp.appendingPathComponent("main.swift")
try! #"""
import AppKit
// The renderer's custom keys (Support/MarkdownTheme.swift).
extension NSAttributedString.Key {
    static let inlineCodeBackground = NSAttributedString.Key("minisInlineCodeBackground")
    static let inlineCodeText = NSAttributedString.Key("minisInlineCodeText")
}
func name(_ d: ContentDirection?) -> String { d == nil ? "nil" : (d == .rightToLeft ? "rtl" : "ltr") }
let mode = CommandLine.arguments[1]
if mode == "tokens" {
    for arg in CommandLine.arguments.dropFirst(2) {
        let ns = arg as NSString
        print(ContentDirection.leftToRightTokenRanges(in: arg).map { ns.substring(with: $0) }.joined(separator: "|"))
    }
} else if mode == "first" {
    for arg in CommandLine.arguments.dropFirst(2) {
        print(name(ContentDirection.firstStrong(in: arg)))
    }
} else {
    // Paragraphs: "|" separates paragraphs; `x` marks inline code, [u] a URL link,
    // and "@" an attachment character.
    for arg in CommandLine.arguments.dropFirst(2) {
        let out = NSMutableAttributedString()
        let paras = arg.components(separatedBy: "|")
        for (i, p) in paras.enumerated() {
            var rest = Substring(p)
            while !rest.isEmpty {
                if rest.hasPrefix("`"), let end = rest.dropFirst().firstIndex(of: "`") {
                    let code = String(rest[rest.index(after: rest.startIndex)..<end])
                    out.append(NSAttributedString(string: code, attributes: [.inlineCodeText: true]))
                    rest = rest[rest.index(after: end)...]
                } else if rest.hasPrefix("[u]") {
                    let url = "https://a.b/v1"
                    out.append(NSAttributedString(string: url, attributes: [.link: URL(string: url)!]))
                    rest = rest.dropFirst(3)
                } else if rest.hasPrefix("@") {
                    out.append(NSAttributedString(string: "\u{FFFC}"))
                    rest = rest.dropFirst()
                } else {
                    out.append(NSAttributedString(string: String(rest.first!)))
                    rest = rest.dropFirst()
                }
            }
            if i < paras.count - 1 { out.append(NSAttributedString(string: "\n")) }
        }
        let original = NSAttributedString(attributedString: out)
        let changed = MarkdownContentDirection.apply(to: out)
        var parts: [String] = []
        for (range, d) in MarkdownContentDirection.paragraphDirections(of: original) {
            let style = out.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let styled = style.map { $0.baseWritingDirection == .rightToLeft && $0.alignment == .right } ?? false
            var embedded = false
            out.enumerateAttribute(.writingDirection, in: range) { v, _, _ in if v != nil { embedded = true } }
            parts.append("\(name(d))\(styled ? "+R" : "")\(embedded ? "+E" : "")")
        }
        let untouched = !changed && out.isEqual(to: original)
        print(parts.joined(separator: ",") + (untouched ? " untouched" : ""))
    }
}
"""#.write(to: driver, atomically: true, encoding: .utf8)
let exe = tmp.appendingPathComponent("cd").path

func run(_ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try! p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

let (status, log) = run(["swiftc", "-o", exe, helper.path, pass.path, driver.path])
check("shipping sources compile", status == 0)
if status != 0 { print(log); exit(1) }

// MARK: - Part 1: first strong character

print("Part 1: first strong character")
let firstCases: [(String, String)] = [
    ("مرحبا بك", "rtl"),
    ("سلام دنیا", "rtl"),                       // Persian
    ("שלום", "rtl"),                             // Hebrew
    ("Hello مرحبا", "ltr"),                     // English first wins (P2)
    ("你好 مرحبا", "ltr"),                       // Han is strong LTR
    ("   مرحبا", "rtl"),                         // leading spaces
    ("**مرحبا**", "rtl"),                        // markup punctuation
    ("«مرحبا»", "rtl"),                          // guillemets
    ("(1) مرحبا", "rtl"),                        // parenthesis + digit
    ("2024 مرحبا", "rtl"),                       // Latin digits are weak
    ("١٢٣ مرحبا", "rtl"),                        // Arabic-Indic digits are weak
    ("٣٤٥", "nil"),                              // digits only: undecided
    ("123 456", "nil"),
    ("— ...", "nil"),
    ("😀 مرحبا", "rtl"),                         // emoji skipped
    ("😀 hello", "ltr"),
    ("", "nil"),
    ("\u{200F}abc", "rtl"),                      // RLM is strong
    ("\u{200E}مرحبا", "ltr"),                    // LRM is strong
    ("\u{FEFF}مرحبا", "rtl"),                    // BOM is not a letter
    ("\u{064E}مرحبا", "rtl"),                    // a leading combining mark never decides
    ("/v1 مرحبا", "ltr"),                        // the "v" is a strong Latin letter (P2)
    ("• مرحبا", "rtl"),                          // bullet glyph
    ("1. مرحبا", "rtl"),                         // numbered item
    ("☐ مرحبا", "rtl"),                          // task box
    ("Ελληνικά", "ltr"),                         // Greek
    ("Привет", "ltr"),                           // Cyrillic
]
let (_, firstOut) = run([exe, "first"] + firstCases.map(\.0))
let firstLines = firstOut.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
for (i, c) in firstCases.enumerated() {
    let got = i < firstLines.count ? firstLines[i] : "?"
    check("\(c.0.debugDescription) → \(c.1) (got \(got))", got == c.1)
}

// MARK: - Part 1b: path / URL tokens kept left-to-right

print("Part 1b: path and URL tokens")
let tokenCases: [(String, String)] = [
    ("ثبّت في /usr/local/bin الآن", "/usr/local/bin"),
    ("أضف \"/v1\" تلقائيًا", "/v1"),
    ("افتح https://example.com/v1/chat. ثم", "https://example.com/v1/chat"),
    ("الملف ./scripts/run.sh جاهز", "./scripts/run.sh"),
    ("المسار هو /usr/local/bin.", "/usr/local/bin"),
    ("و/أو", ""),                                 // an Arabic "and/or" is not a path
    ("مرحبا / عالم", ""),                          // a lone slash is not a token
    ("نسبة 1/2", "1/2"),
    ("Python 3.12 فقط", ""),                       // no slash: nothing to embed
]
let (_, tokOut) = run([exe, "tokens"] + tokenCases.map(\.0))
let tokLines = tokOut.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
for (i, c) in tokenCases.enumerated() {
    let got = i < tokLines.count ? tokLines[i] : "?"
    check("\(c.0.debugDescription) → [\(c.1)] (got [\(got)])", got == c.1)
}

// MARK: - Part 2: Markdown elements

print("Part 2: Markdown paragraphs and elements")
let mdCases: [(String, String, String)] = [
    ("English paragraph", "Hello world", "ltr untouched"),
    ("Chinese paragraph", "你好，世界", "ltr untouched"),
    ("English + Chinese, two paragraphs", "Hello|你好", "ltr,ltr untouched"),
    ("Arabic paragraph", "مرحبا بالعالم", "rtl+R"),
    ("heading-like Arabic line", "## العنوان", "rtl+R"),
    ("bullet item", "•  عنصر أول", "rtl+R"),
    ("numbered item", "1. الخطوة الأولى", "rtl+R"),
    ("task item", "☐ مهمة", "rtl+R"),
    ("mixed doc keeps LTR paragraphs untouched", "Intro in English|نص عربي|Back to English", "ltr,rtl+R,ltr"),
    ("Arabic sentence opening with inline code", "`npm install` ثم شغّل", "rtl+R+E"),
    ("inline code alone stays LTR", "`npm install`", "ltr untouched"),
    ("URL inside Arabic is embedded LTR", "افتح [u] الآن", "rtl+R+E"),
    ("URL-only paragraph stays LTR", "[u]", "ltr untouched"),
    ("code block attachment never flips", "مقدمة|@|خاتمة", "rtl+R,nil,rtl+R"),
    ("attachment after English untouched", "Intro|@", "ltr,nil untouched"),
    ("streaming: number-only line after Arabic inherits RTL", "مرحبا|2.", "rtl+R,rtl+R"),
    ("streaming: undecided line after English stays", "Hello|2.", "ltr,ltr untouched"),
    ("undecided first paragraph stays untouched", "123|مرحبا", "nil,rtl+R"),
    ("Persian paragraph", "این یک آزمایش است", "rtl+R"),
    ("plain-text path in Arabic prose is embedded LTR", "ثبّت في /usr/local/bin الآن", "rtl+R+E"),
    ("plain-text path in English prose untouched", "Install to /usr/local/bin now", "ltr untouched"),
]
let (_, mdOut) = run([exe, "md"] + mdCases.map(\.1))
let mdLines = mdOut.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
for (i, c) in mdCases.enumerated() {
    let got = i < mdLines.count ? mdLines[i] : "?"
    check("\(c.0): \(c.2) (got \(got))", got == c.2)
}
try? FileManager.default.removeItem(at: tmp)

// MARK: - Part 3: wiring

print("Part 3: wiring")
let renderer = codeOnly(source("Views/Chat/Markdown/Rendering/MarkdownNSRenderer.swift"))
check("renderer runs the pass only when right-to-left text is present",
      renderer.contains("if MarkdownContentDirection.containsRightToLeft(result.string)"))
let bars = codeOnly(source("Views/Chat/Markdown/TextKit/SelectableMarkdownTextView+BlockquoteBars.swift"))
check("quote bars mirror for a right-to-left quote", bars.contains("let x = span.rightToLeft"))
check("left-to-right quote bars keep their old x", bars.contains(": fromLeading"))
let bubble = codeOnly(source("Views/Chat/ChatMessageViews.swift"))
check("user bubble text follows its own direction", bubble.contains(".contentTextDirection(userDisplayText)"))
check("user bubble still sits on the trailing side", bubble.contains("VStack(alignment: .trailing, spacing: 6)"))
let thinking = codeOnly(source("Views/Chat/AssistantBlockView.swift"))
check("thinking text follows its own direction", thinking.contains(".contentTextDirection(displayContent)"))
let composer = codeOnly(source("Views/Chat/ChatInputBar.swift"))
check("composer updates direction on every edit", composer.contains("(textView as? PastableUITextView)?.updateContentDirection()"))
check("composer never restyles during IME composition", composer.contains("guard markedTextRange == nil else { return }"))
check("composer placeholder right-aligned only in an RTL app language",
      composer.contains("if AppLayoutDirection.appTextIsRightToLeft {\n            placeholderLabel.textAlignment = .right"))
let codeBlock = codeOnly(source("Views/Chat/Markdown/Attachments/CodeBlockAttachment.swift"))
check("code block attachment has no direction logic (stays LTR)",
      !codeBlock.contains("rightToLeft") && !codeBlock.contains("ContentDirection"))
let table = codeOnly(source("Views/Chat/Markdown/Attachments/Table/TableAttachment.swift"))
check("table attachment has no direction logic (stays LTR)",
      !table.contains("rightToLeft") && !table.contains("ContentDirection"))
let app = codeOnly(source("MinisApp.swift"))
check("chat shell still forced left-to-right", app.contains("if Bundle.forcesLeftToRightLayout { dir = .leftToRight }"))

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
