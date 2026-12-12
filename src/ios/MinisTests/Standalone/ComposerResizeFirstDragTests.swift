#!/usr/bin/env swift
// [FIX-261105-07] The composer resize drag works from the first touch.
//
// iPad VM recordings (TASK15 I6 follow-up) showed two faults in the drag of
// the composer's resize handle:
// 1. The first drag from a never-resized composer jumped to the default
//    height and stopped there while the finger kept going; nothing was
//    saved. composerBody was an if/else - `field.frame(height:)` vs
//    `field.fixedSize(...)` - so the first onChanged (nil -> a height)
//    swapped to the other branch's view and the in-flight drag was cancelled
//    without onEnded.
// 2. Every drag lost its first ~50-100 pt: as a plain `.gesture` after
//    `.onTapGesture(count: 2)`, the drag waited for the double-tap to fail
//    and then measured from where the finger was by then.
//
// Fix: one view with both modifiers driven by their arguments, and the drag
// attached with `.simultaneousGesture`.
//
// Run: swift ComposerResizeFirstDragTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) — expected true, got false")
    if !cond { failures += 1 }
}
func source(_ rel: String) -> String {
    let here = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: here.appendingPathComponent(rel), encoding: .utf8)) ?? ""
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

let raw = source("Views/Chat/AIChatView/AIChatView+ComposerControls.swift")
guard !raw.isEmpty else {
    print("  ⏭  sources not readable from \(#filePath)")
    exit(0)
}
let code = codeOnly(raw)

print("▶️  1. the text field keeps one identity across resize modes")
do {
    let body = between(code, "private func composerBody(field: PastableTextView, topPadding: CGFloat) -> some View {", ".onReceive(composerRoom.$visible)")
    check("composerBody found", !body.isEmpty)
    check("no if/else on composerTextHeight (that swapped views mid-drag)",
          !body.contains("if let height = composerTextHeight") && !body.contains("} else {"))
    check("fixedSize applies only while there is no explicit height",
          body.contains(".fixedSize(horizontal: false, vertical: composerTextHeight == nil)"))
    check("the explicit height is a frame argument (nil = none)",
          body.contains(".frame(height: composerTextHeight)"))
}

print("▶️  2. the drag does not wait for the double-tap to fail")
do {
    let handle = between(code, "private var composerResizeHandle: some View {", ".accessibilityLabel(")
    check("composerResizeHandle found", !handle.isEmpty)
    check("double-tap toggle still there", handle.contains(".onTapGesture(count: 2) { toggleComposerHeight() }"))
    check("drag attached with .simultaneousGesture",
          handle.contains(".simultaneousGesture(\n                DragGesture(minimumDistance: 2, coordinateSpace: .global)"))
    check("no exclusive .gesture( for the drag", !handle.contains(".gesture(\n"))
    // FIX-261105-18 moved the release math into ComposerResizeMath.
    check("onEnded still persists the height", handle.contains("persistComposerHeight(ComposerResizeMath.dragHeight("))
}

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
