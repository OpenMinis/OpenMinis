#!/usr/bin/env swift
// [FIX-261107-17] A model that ends every reply with "⚡[]()" sometimes sends a
// text block that is only "[]()" before a tool call. It drew nothing but kept a
// full text row, so the chat showed a blank gap between two tool capsules
// (a test iPhone Duo, 2026-11-07, "Extended a sub agent" then "Checked 6 sub
// agent(s)"). This compiles the real AssistantTextVisibility and checks the
// height, layout and view sites all use it.
//
// Run: swift InvisibleTextBlockTests.swift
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
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return "" }
    return String(s[r0.lowerBound..<r1.lowerBound])
}

let layout = source("Agent/MessageList/MessageListLayout.swift")
let blockView = source("Views/Chat/AssistantBlockView.swift")
let enumSource = between(blockView, "enum AssistantTextVisibility {", "\n}\n") + "\n}\n"

print("[1] the predicate")
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("invisible-text-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let main = dir.appendingPathComponent("main.swift"), bin = dir.appendingPathComponent("t")
let cases: [(String, Bool)] = [
    ("", true), ("   \n", true), ("[]()", true), ("\n[]()\n", true), ("[ ]( )", true), ("[]()[]()", true),
    ("Pika~ ⚡[]()", false), ("[link](https://a.b)", false), ("[]", false), ("()", false), ("x", false),
    (String(repeating: "[]()", count: 100), false),
]
let driver = "import Foundation\n" + enumSource + "\n" + cases.map {
    "print(AssistantTextVisibility.rendersNothing(\(String(reflecting: $0.0))))"
}.joined(separator: "\n") + "\n"
try? driver.write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
p.arguments = ["swiftc", "-o", bin.path, main.path]
try? p.run(); p.waitUntilExit()
check("the real enum compiles on its own", p.terminationStatus == 0)
if p.terminationStatus == 0 {
    let r = Process(), pipe = Pipe()
    r.executableURL = bin; r.standardOutput = pipe
    try? r.run(); r.waitUntilExit()
    let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .split(separator: "\n").map(String.init)
    for (i, c) in cases.enumerated() {
        check("\(String(reflecting: c.0).prefix(30)) -> \(c.1)", i < out.count && out[i] == String(c.1))
    }
}

print("[2] every site uses it")
check("the view does not draw such a block",
      source("Views/Chat/AssistantBlockView.swift").contains("if !AssistantTextVisibility.rendersNothing(block.content) {\n                textBlockView"))
check("snapshot gives it 0 pt before the measured path",
      source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+Snapshot.swift")
        .contains("if AssistantTextVisibility.rendersNothing(block.content) {"))
check("the estimate returns 0",
      source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+HeightEstimation.swift")
        .contains("guard !AssistantTextVisibility.rendersNothing(content) else { return 0 }"))
check("MarkdownHeightEstimate returns 0",
      layout.contains("func height(of content: String) -> CGFloat {\n        guard !AssistantTextVisibility.rendersNothing(content) else { return 0 }"))
check("the cell's non-empty flag agrees",
      source("Agent/MessageList/CollectionViewMessageListV3/Coordinator/MessageListV3Coordinator+CellConfiguration.swift")
        .contains("return !AssistantTextVisibility.rendersNothing(block.content)"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
