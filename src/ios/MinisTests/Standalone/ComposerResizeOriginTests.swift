#!/usr/bin/env swift
// [FIX-261105-18] The resize handle tracks the finger from the composer's
// ACTUAL height.
//
// After FIX-261105-07 the first drag of a never-resized composer still
// started from the default height (~120 pt), not from the one-line text
// view's real height (~20 pt): the composer jumped ~100 pt on the first
// event and the handle then ran that far ahead of the finger. Owner decision:
// measure the real height at drag start and use it as the origin.
//
// Release rule (chosen here, same as the double-tap collapse): released at or
// below the default height, the preference is cleared and the composer goes
// back to auto-grow.
//
// Run: swift ComposerResizeOriginTests.swift
//
// Part 1 compiles the SHIPPING ComposerResizeMath (cut out of
// AIChatView+ComposerControls.swift) with the shipping persist rule and runs
// drags through it. Part 2 checks the wiring.
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) — expected true, got false")
    if !cond { failures += 1 }
}
let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func codeOnly(_ src: String) -> String {
    src.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}
func between(_ s: String, _ start: String, _ end: String) -> String {
    guard let a = s.range(of: start),
          let b = s.range(of: end, range: a.upperBound..<s.endIndex) else { return "" }
    return String(s[a.upperBound..<b.lowerBound])
}
/// `signature` through its matching closing brace.
func block(_ src: String, _ signature: String) -> String {
    guard let start = src.range(of: signature) else { return "" }
    var depth = 0, seen = false
    var i = start.lowerBound
    while i < src.endIndex {
        if src[i] == "{" { depth += 1; seen = true }
        if src[i] == "}" { depth -= 1; if seen && depth == 0 { return String(src[start.lowerBound...i]) } }
        i = src.index(after: i)
    }
    return ""
}

let controls = source("Views/Chat/AIChatView/AIChatView+ComposerControls.swift")
let view = source("Views/Chat/AIChatView/AIChatView.swift")
guard !controls.isEmpty, !view.isEmpty else {
    print("  ⏭  sources not readable from \(#filePath)")
    exit(0)
}

print("▶️  1. drag arithmetic (shipping code, compiled and run)")
let math = block(controls, "enum ComposerResizeMath {")
let persist = between(codeOnly(controls), "private func persistComposerHeight(_ height: CGFloat) {", "}")
check("ComposerResizeMath found", !math.isEmpty)
check("persistComposerHeight found", !persist.isEmpty)
if !math.isEmpty && !persist.isEmpty {
    let program = """
    import Foundation
    import CoreGraphics
    \(math)
    let defaultHeight: CGFloat = 120, maxHeight: CGFloat = 560, screen: CGFloat = 1133
    func persisted(_ height: CGFloat) -> Double {
        var composerHeightFraction: Double = 0
        struct SceneMetrics { static let bounds = CGRect(x: 0, y: 0, width: 744, height: 1133) }
        \(persist.replacingOccurrences(of: "Self.composerDefaultHeight", with: "defaultHeight"))
        return composerHeightFraction
    }
    func h(_ origin: CGFloat, _ up: CGFloat) -> CGFloat {
        ComposerResizeMath.dragHeight(origin: origin, dragUp: up, defaultHeight: defaultHeight, maxHeight: maxHeight)
    }
    var bad = 0
    func expect(_ name: String, _ got: CGFloat, _ want: CGFloat) {
        print(abs(got - want) < 0.01 ? "OK \\(name) = \\(got)" : "BAD \\(name): got \\(got), want \\(want)")
        if abs(got - want) >= 0.01 { bad += 1 }
    }
    // One-line composer (20 pt): the handle follows the finger from 20.
    expect("one-line, 1 pt up: no jump to the default", h(20, 1), 21)
    expect("one-line, 50 pt up -> 70 (finger and handle move together)", h(20, 50), 70)
    expect("one-line, 300 pt up -> 320", h(20, 300), 320)
    expect("one-line, dragged down stays at its own height", h(20, -40), 20)
    // Pinned 300 pt composer.
    expect("pinned 300, 100 up -> 400", h(300, 100), 400)
    expect("pinned 300, dragged far down stops at the default", h(300, -500), 120)
    expect("never above the cap", h(300, 900), 560)
    // A multi-line self-sizing composer (90 pt) dragged up.
    expect("auto-grown 90, 10 up -> 100", h(90, 10), 100)
    // Release: at/below the default -> auto-grow (fraction 0), as double-tap collapse.
    expect("released at 70 -> auto-grow", CGFloat(persisted(h(20, 50))), 0)
    expect("released at the default -> auto-grow", CGFloat(persisted(h(300, -500))), 0)
    expect("released at 320 -> kept as a fraction", CGFloat(persisted(h(20, 300))), 320 / screen)
    exit(bad == 0 ? 0 : 1)
    """
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("composer-origin-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("main.swift")
    try? program.write(to: file, atomically: true, encoding: .utf8)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = ["swift", file.path]
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try? p.run(); p.waitUntilExit()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    for line in out.split(separator: "\n") {
        if line.hasPrefix("OK ") { check(String(line.dropFirst(3)), true) }
        else if line.hasPrefix("BAD ") { check(String(line.dropFirst(4)), false) }
    }
    check("the extracted code compiled and every case ran", p.terminationStatus == 0 && out.contains("OK one-line, 1 pt up"))
    if p.terminationStatus != 0 && !out.contains("OK ") { print(out.prefix(800)) }
    try? FileManager.default.removeItem(at: dir)
}

print("▶️  2. wiring")
do {
    let c = codeOnly(controls), v = codeOnly(view)
    check("the drag lives in @GestureState (a cancelled drag resets itself)",
          v.contains("@GestureState var composerDrag: ComposerDrag? = nil") && !v.contains("composerDragOffset"))
    check("composerTextHeight follows the drag from its origin",
          v.contains("if let drag = composerDrag {") && v.contains("origin: drag.origin, dragUp: drag.up"))
    check("no fixed default-height start remains",
          !v.contains("let start = base > 0 ? base : Self.composerDefaultHeight"))
    check("the text view's real height is measured into the probe",
          c.contains(".onChange(of: geo.size.height) { composerFieldProbe.height = $0 }"))
    let origin = between(c, "private var dragOriginHeight: CGFloat {", "private var currentComposerHeight")
    check("drag origin = pinned height, else the measured height",
          origin.contains("if let pinned = composerTextHeight { return pinned }") && origin.contains("composerFieldProbe.height"))
    check("the drag records its origin once, at the start",
          c.contains(".updating($composerDrag) { value, drag, _ in") && c.contains("if drag == nil {") && c.contains("drag = ComposerDrag(origin: origin, up: 0)"))
    check("release uses the same origin and the same arithmetic",
          c.contains("let origin = composerFieldProbe.dragOrigin ?? dragOriginHeight")
              && c.contains("persistComposerHeight(ComposerResizeMath.dragHeight("))
    check("double-tap still collapses to auto-grow via persistComposerHeight(default)",
          c.contains("persistComposerHeight(isExpanded ? Self.composerDefaultHeight : composerMaxHeight)"))
}

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
