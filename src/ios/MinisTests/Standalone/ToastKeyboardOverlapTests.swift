#!/usr/bin/env swift
// [FIX-261105-06] The "Saved" toast sits above the keyboard on iPad sheets too.
//
// FIX-261104-33 lifted MinisToast with window.keyboardLayoutGuide. On the
// iPad VM, saving the Soul page with the soft keyboard up wrote the file but
// no toast was visible in any of 57 frames: inside a form sheet the window's
// guide never moved, so the toast stayed behind the keyboard.
//
// Fix: record the keyboard's announced frame (keyboardWillChangeFrame /
// WillHide) and lift the toast by the part of the keyboard inside the
// toast's window, live while the toast is on screen.
//
// Run: swift ToastKeyboardOverlapTests.swift
//
// Part 1 compiles the SHIPPING `keyboardOverlap` function (cut out of
// MinisToast.swift) into a scratch program and runs cases through it.
// Part 2 checks the wiring.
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
/// The text of `static func <name>(` through its matching closing brace.
func function(_ src: String, _ signature: String) -> String {
    guard let start = src.range(of: signature) else { return "" }
    var depth = 0, seenBrace = false
    var idx = start.lowerBound
    while idx < src.endIndex {
        let c = src[idx]
        if c == "{" { depth += 1; seenBrace = true }
        if c == "}" { depth -= 1; if seenBrace && depth == 0 { return String(src[start.lowerBound...idx]) } }
        idx = src.index(after: idx)
    }
    return ""
}

let toast = source("Shared/Platform/MinisToast.swift")
let appDelegate = source("AppDelegate.swift")
guard !toast.isEmpty, !appDelegate.isEmpty else {
    print("  ⏭  sources not readable from \(#filePath)")
    exit(0)
}

print("▶️  1. keyboardOverlap (shipping code, compiled and run)")
let fn = function(toast, "static func keyboardOverlap(")
check("MinisToast.keyboardOverlap found", !fn.isEmpty)
if !fn.isEmpty {
    let program = """
    import Foundation
    import CoreGraphics
    enum MinisToast {
    \(fn)
    }
    let ipadWindow = CGRect(x: 0, y: 0, width: 744, height: 1133)
    func r(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
    let cases: [(String, CGRect, CGRect?, CGFloat)] = [
        ("no keyboard", ipadWindow, nil, 0),
        ("hidden keyboard (zero frame)", ipadWindow, .zero, 0),
        ("keyboard below the screen", ipadWindow, r(0, 1133, 744, 340), 0),
        ("docked iPad keyboard (VM: top at 793 pt)", ipadWindow, r(0, 793, 744, 340), 340),
        ("iPhone keyboard", r(0, 0, 430, 932), r(0, 596, 430, 336), 336),
        ("split view: keyboard wider than the window", r(0, 0, 372, 1133), r(-372, 793, 744, 340), 340),
        ("Slide Over: keyboard in the other half", r(0, 0, 320, 1133), r(400, 793, 344, 340), 0),
        ("floating keyboard over the window", ipadWindow, r(200, 500, 320, 250), 633),
        ("floating keyboard off the window", ipadWindow, r(800, 500, 320, 250), 0),
    ]
    var bad = 0
    for (name, w, k, want) in cases {
        let got = MinisToast.keyboardOverlap(windowBounds: w, keyboardFrame: k)
        print(got == want ? "OK \\(name) = \\(got)" : "BAD \\(name): got \\(got), want \\(want)")
        if got != want { bad += 1 }
    }
    exit(bad == 0 ? 0 : 1)
    """
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("toast-overlap-\(getpid())")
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
    check("the extracted function compiled and every case ran", p.terminationStatus == 0 && out.contains("OK no keyboard"))
    try? FileManager.default.removeItem(at: dir)
}

print("▶️  2. wiring")
do {
    let ios = codeOnly(toast)
    check("the toast no longer relies on window.keyboardLayoutGuide", !ios.contains("keyboardLayoutGuide"))
    check("the ceiling is the window bottom minus the measured overlap + 16",
          ios.contains("constant: -(KeyboardTracker.shared.overlap(with: window) + 16))"))
    check("…and that ceiling is activated", ios.contains("            aboveKeyboard,"))
    check("the tracker records keyboardWillChangeFrame end frames",
          ios.contains("UIResponder.keyboardWillChangeFrameNotification") && ios.contains("UIResponder.keyboardFrameEndUserInfoKey"))
    check("…and clears on keyboardWillHide", ios.contains("UIResponder.keyboardWillHideNotification"))
    check("the frame is converted from screen space into the toast's window",
          ios.contains("window.screen.coordinateSpace.convert(frame, to: window)"))
    check("a live toast re-applies the overlap when the keyboard changes",
          ios.contains("forName: KeyboardTracker.didChange") && ios.contains("aboveKeyboard.constant = -(KeyboardTracker.shared.overlap(with: window) + 16)"))
    check("the observer is removed with the toast", ios.contains("NotificationCenter.default.removeObserver(follow)"))
    check("tracking starts at launch", codeOnly(appDelegate).contains("MinisToast.startKeyboardTracking()"))
}

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
