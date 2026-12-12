// Tests for [FIX-261107-18] - "after switching between several apps, the copy
// button on a code block sometimes does nothing until the chat is re-entered"
// (iOS 26.6 beta, TestFlight).
//
// No root cause could be proven from code alone, so the change is two parts:
//   1. Hardening: the double-fire debounce used a wall-clock `Date` stamp. A
//      wall clock stepped backwards (network time sync, often right as the app
//      returns to the foreground) leaves the stamp in the "future" and every
//      tap until the clock catches up is dropped as a "second half". The
//      debounce now uses the monotonic `systemUptime`. A nil text view no
//      longer writes nil to the pasteboard (which would empty the clipboard).
//   2. Instrumentation: a "CodeCopy" log line on every copy-button touch,
//      cancel, copy and covered hit-test, so the next field log says which
//      layer swallows the tap.
//
// Part 1 is reproduced below as a pure simulation; part 2 is pinned by source.
//
// Standalone: `swift CodeBlockCopyTapTests.swift`.

import Foundation

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) - expected \(expected), got \(actual)"); failures += 1 }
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

// MARK: - 1. Debounce simulation

/// One debounce decision, parameterised by the clock it reads.
final class Debounce {
    var last: Double = -.infinity
    func allow(_ now: Double) -> Bool {
        guard now - last > 0.3 else { return false }
        last = now
        return true
    }
}

print("Debounce")
do {
    // Wall clock: tap at t=1000, clock then stepped back 20 s, user taps again
    // 5 s later (wall reads 985).
    let wall = Debounce()
    check("wall clock: first tap copies", wall.allow(1000))
    check("wall clock: tap after a backwards step is dropped (the old bug)", wall.allow(985), false)

    // Monotonic clock: the same sequence reads 50, then 55.
    let mono = Debounce()
    check("monotonic: first tap copies", mono.allow(50))
    check("monotonic: tap 5 s later copies", mono.allow(55))
    check("monotonic: the control+gesture double fire of one tap is still collapsed", mono.allow(55.05), false)
}

// MARK: - 2. Source pins

let file = source("Views/Chat/Markdown/Attachments/CodeBlockAttachment.swift")
let code = codeOnly(file)
check("source file found", !file.isEmpty)

print("Hardening")
check("debounce stamp is monotonic", code.contains("final class CopyDebounce { var last: TimeInterval = -.infinity }"))
check("performCopy reads systemUptime", code.contains("let now = ProcessInfo.processInfo.systemUptime"))
check("performCopy no longer reads Date()", !code.contains("Date().timeIntervalSince(debounce.last)"))
check("nil text is never written to the pasteboard", !code.contains("UIPasteboard.general.string = codeTextView?.text"))
check("text view guard before the write", code.contains("guard let text = codeTextView?.text else {"))

print("Wiring kept")
check("control path still bound", code.contains("copyButton.addAction(UIAction { _ in performCopy(\"control\") }, for: .touchUpInside)"))
check("gesture fallback still bound", code.contains("let tapHandler = CodeCopyTapHandler(perform: performCopy)")
      && code.contains("copyButton.addGestureRecognizer(tap)")
      && code.contains("tap.cancelsTouchesInView = false"))
check("gesture handler reports its path", code.contains("@objc func handleTap() { perform(\"gesture\") }"))

print("Instrumentation")
check("makeView returns the logging wrapper", code.contains("let wrapper = CodeBlockWrapperView()"))
check("wrapper knows its button", code.contains("wrapper.copyButton = copyButton"))
check("button is the logging subclass", code.contains("let copyButton = CodeCopyButton(type: .system)"))
check("copy result is logged", code.contains("copied \\(text.count) chars changeCount"))
check("covered hit-test is logged", code.contains("touch on the copy button resolved to"))
check("cancelled touch is logged", code.contains("override func touchesCancelled") && code.contains("cancelled by another gesture"))
check("wrapper hitTest returns super's answer unchanged", code.contains("let hit = super.hitTest(point, with: event)")
      && !code.contains("return button\n"))
check("logs go through AppLogger only", code.contains("AppLogger(category: \"CodeCopy\")") && !code.contains("import os"))

// updateExistingView finds its pieces by type, which the subclasses keep.
check("updateExistingView still finds the scroll view by type", code.contains("container.subviews.first(where: { $0 is UIScrollView })"))

print(failures == 0 ? "\nAll passed" : "\n\(failures) failure(s)")
exit(failures == 0 ? 0 : 1)
