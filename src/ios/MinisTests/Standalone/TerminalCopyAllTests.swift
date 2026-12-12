#!/usr/bin/env swift
// [T-terminal-copy-all] [T-file-path-capsules] Issue #451, iOS:
//   [1] TerminalPlainText (cut from TerminalBuffer.swift and compiled as-is):
//       wide-char placeholders skipped, trailing spaces dropped, empty bottom
//       rows dropped, inner empty rows kept, scrollback before the screen
//   [2] wiring: "Copy All" beside Paste, copies copyableText() with the
//       "Copied" capsule and a haptic; the emulator copies the active buffer
//   [3] path bar: one shared PathBreadcrumbBar for the browser and the folder
//       picker, 44pt capsules, "Up", current folder not a button, scrolls to end
//   [4] strings reused from the catalog (no new keys)
//
// Run: swift TerminalCopyAllTests.swift   (needs swiftc)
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

let buffer = source("iSH/Terminal/TerminalBuffer.swift")
guard let block = between(buffer, "// BEGIN terminal-plain-text", "// END terminal-plain-text") else {
    print("❌ terminal-plain-text block not found"); exit(1)
}

print("[1] plain text")
let harness = """
import Foundation
\(block)
struct Cell: TerminalPlainTextCell { let character: Character; var isWideTrailer = false }
/// A row as the buffer stores it: wide characters followed by their trailer
/// cell, padded with spaces to `cols`.
func row(_ s: String, cols: Int = 12) -> [Cell] {
    var out: [Cell] = []
    for ch in s {
        out.append(Cell(character: ch))
        let v = ch.unicodeScalars.first!.value
        let wide = (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x1F300 && v <= 0x1FAFF)
        if wide { out.append(Cell(character: " ", isWideTrailer: true)) }
    }
    while out.count < cols { out.append(Cell(character: " ")) }
    return out
}
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
let T = TerminalPlainText.self
CHECK("CJK: no space after a wide character", T.text([row("中文测试")]) == "中文测试")
CHECK("emoji keeps its cell, skips its trailer", T.text([row("ok 👍 done")]) == "ok 👍 done")
CHECK("combining marks stay with their letter", T.text([row("e\\u{301}te\\u{301}")]) == "e\\u{301}te\\u{301}")
CHECK("trailing spaces dropped per row", T.text([row("ls -la"), row("total 8")]) == "ls -la\\ntotal 8")
CHECK("inner spaces kept", T.text([row("a    b")]) == "a    b")
CHECK("empty rows at the bottom dropped", T.text([row("$ echo hi"), row("hi"), row("$"), row(""), row("")]) == "$ echo hi\\nhi\\n$")
CHECK("empty rows between content kept", T.text([row("a"), row(""), row("b")]) == "a\\n\\nb")
CHECK("an empty terminal is empty text", T.text([row(""), row("")]) == "" && T.text([[Cell]]()) == "")
CHECK("scrollback then screen, oldest first", T.text([row("old"), row("older?")] + [row("now")]) == "old\\nolder?\\nnow")
let big = (0..<2000).map { row("line \\($0)", cols: 80) }
let t0 = Date(); let bigText = T.text(big)
CHECK("2,000 x 80 rows: every line, fast", bigText.split(separator: "\\n").count == 2000 && Date().timeIntervalSince(t0) < 1.0)
exit(fails == 0 ? 0 : 1)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("copyall-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("t").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-O", src.path, "-o", bin])
check("plain-text block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("plain-text checks all pass", status == 0 && !out.contains("❌"))
}
check("TerminalCell conforms", buffer.contains("extension TerminalCell: TerminalPlainTextCell {}"))
check("the buffer exports scrollback + screen (scrollback only when enabled)",
      buffer.contains("TerminalPlainText.text(includeScrollback && scrollbackEnabled ? scrollback + grid : grid)"))

print("[2] wiring")
let emulator = source("iSH/Terminal/TerminalEmulator.swift")
check("the emulator copies the active buffer", emulator.contains("func copyableText() -> String {\n        activeBuffer.plainText()"))
let accessory = source("iSH/Terminal/TerminalKeyboardAccessory.swift")
let paste = accessory.range(of: "AppLocalized(\"Paste\")")
let copyAll = accessory.range(of: "QuickCommandButton(label: AppLocalized(\"Copy All\"), icon: \"doc.on.doc\")")
check("Copy All is in the quick-command bar, right after Paste",
      paste != nil && copyAll != nil && paste!.upperBound < copyAll!.lowerBound
        && !accessory[paste!.upperBound..<copyAll!.lowerBound].contains("QuickCommandButton(label: \"Esc\""))
check("the bar takes an onCopyAll callback", accessory.contains("var onCopyAll: () -> Void = {}"))
let terminal = source("Views/Rootfs/ISHTerminalView.swift")
let action = between(terminal, "private func copyAllOutput() {", "\n    }\n") ?? ""
check("host wires the button", terminal.contains("onCopyAll: { copyAllOutput() }"))
check("copies copyableText() to the pasteboard", action.contains("viewModel.emulator.copyableText()") && action.contains("UIPasteboard.general.string = text"))
check("an empty terminal copies nothing", action.contains("guard !text.isEmpty else { return }"))
check("success haptic", action.contains("UINotificationFeedbackGenerator().notificationOccurred(.success)"))
check("Copied capsule, gone after 1.5 s", action.contains("copiedToast = true") && action.contains(".now() + 1.5"))
check("the capsule is the file browser's style, at the top (keyboard-safe)",
      terminal.contains(".overlay(alignment: .top) {\n            if copiedToast {\n                Label(AppLocalized(\"Copied\"), systemImage: \"checkmark.circle.fill\")"))

print("[3] path bar")
let browser = source("Views/Rootfs/FileBrowserView.swift")
let bar = between(browser, "struct PathBreadcrumbBar: View {", "\n}\n") ?? ""
check("the browser uses the shared bar, Up = goBack",
      browser.contains("PathBreadcrumbBar(\n                components: viewModel.pathComponents,\n                canGoUp: viewModel.canGoBack,\n                onUp: { viewModel.goBack() },"))
check("the folder picker uses the same bar",
      browser.contains("PathBreadcrumbBar(\n                components: pathComponents,\n                canGoUp: pathComponents.count > 1,"))
check("no old caption-size breadcrumb left", !browser.contains("Text(viewModel.pathComponents[index])\n                                .font(.caption)")
      && !browser.contains("Text(pathComponents[index])\n                                .font(.caption)"))
// Up, a component and the folded "···" capsule ([T-path-ellipsis]) each set it.
check("44pt minimum hit size", bar.contains("static let minHitSize: CGFloat = 44")
      && bar.components(separatedBy: ".frame(minWidth: Self.minHitSize, minHeight: Self.minHitSize)").count == 4)
check("capsule backgrounds", bar.components(separatedBy: "in: Capsule()").count >= 3)
check("Up capsule first, disabled at the root", bar.contains("Label(AppLocalized(\"Up\"), systemImage: \"arrow.up\")") && bar.contains(".disabled(!canGoUp)"))
check("current folder: bold, tinted, not tappable", bar.contains(".disabled(current)") && bar.contains("current ? .semibold : .regular"))
check("scrolls to the end on appear and on every path change",
      bar.contains("ScrollViewReader { proxy in") && bar.contains(".onChange(of: components) { _ in scrollToEnd(proxy, animated: true) }")
        && bar.contains("proxy.scrollTo(last, anchor: .trailing)"))
// [T-path-capsule-long-name] .frame(maxWidth:) gets no width inside a horizontal
// ScrollView; CappedWidth gives the Text one, so the truncation really happens.
check("long names cut in the middle", bar.contains(".truncationMode(.middle)") && bar.contains("static let maxComponentWidth: CGFloat = 180")
      && bar.contains("CappedWidth(maxWidth: Self.maxComponentWidth - 20) {") && !bar.contains(".frame(maxWidth: Self.maxComponentWidth)"))
let capped = between(browser, "struct CappedWidth: Layout {", "\n}\n") ?? ""
check("CappedWidth: natural width, never over maxWidth, even with no proposal",
      capped.contains("let width = min(natural.width, maxWidth, proposal.width ?? .infinity)"))

print("[4] strings")
let catalog = source("Localizable.xcstrings")
for key in ["Copy All", "Copied", "Up", "Go to Parent Folder"] {
    let entry = between(catalog, "\"\(key)\" : {", "\n    },") ?? ""
    check("\(key): in the catalog with zh-Hans / zh-Hant", entry.contains("\"zh-Hans\"") && entry.contains("\"zh-Hant\""))
}

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
