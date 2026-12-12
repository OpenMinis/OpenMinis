#!/usr/bin/env swift
// [FIX-261104-33] "Saved" feedback that the user can actually see.
//
// Tester report 2026-11-03: the "Saved" toast in the GLOBAL.md editor was
// hidden behind the keyboard, and saving a skill's SKILL.md showed no feedback
// at all.
//
// Root causes:
// - MinisToast pinned the capsule to the window's safe-area bottom only. With
//   the keyboard up, that position is under the keyboard.
// - SkillFileDetailView.save() never called any feedback; the only change was
//   the Save button disappearing.
//
// Run: swift SaveFeedbackToastTests.swift
//
// Convention: a bare `swift` script (the app cannot link for the simulator).
// These are wiring facts, so the shipping sources are re-read; a rewrite fails
// here instead of silently passing a stale copy.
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
/// Strip `//` comment lines, so a comment that quotes code never counts as code.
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

let toastRaw = source("Shared/Platform/MinisToast.swift")
let skillsRaw = source("Views/Skills/SkillsManagementView.swift")
let memoryRaw = source("Views/Settings/MemoryManagementView.swift")
guard !toastRaw.isEmpty, !skillsRaw.isEmpty, !memoryRaw.isEmpty else {
    print("  ⏭  sources not readable from \(#filePath)")
    exit(0)
}

print("▶️  1. the iOS toast stays above the keyboard")
do {
    let ios = codeOnly(between(toastRaw, "#if os(iOS)", "#else"))
    check("iOS presenter found", !ios.isEmpty)
    // [FIX-261105-06] The keyboard ceiling is now measured from the keyboard's
    // announced frame (window.keyboardLayoutGuide never moved on iPad sheets);
    // ToastKeyboardOverlapTests covers it in detail.
    check("a ceiling above the keyboard",
          ios.contains("aboveKeyboard") && ios.contains("KeyboardTracker.shared.overlap(with: window)"))
    check("a ceiling at the safe-area bottom (resting position unchanged)",
          ios.contains("capsule.bottomAnchor.constraint(lessThanOrEqualTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -48)"))
    check("the resting equality is low priority, so the ceilings win",
          ios.contains("restingBottom.priority = .defaultLow") && ios.contains("restingBottom,"))
    check("no REQUIRED equality to the safe-area bottom remains",
          !ios.contains("capsule.bottomAnchor.constraint(equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -48),"))
}

print("▶️  2. saving a skill file confirms the write")
do {
    let save = codeOnly(between(skillsRaw, "private struct SkillFileDetailView: View {", "// MARK: - Minis Skills Browser"))
    let body = between(save, "private func save() {", "} catch {")
    check("SkillFileDetailView.save() found", !body.isEmpty)
    check("…shows the same \"Saved\" toast as the GLOBAL.md editor",
          body.contains("MinisToast.show(AppLocalized(\"Saved\"))"))
    check("…only after the write succeeded (inside the do block, after writeSkillFile)",
          (body.range(of: "writeSkillFile").map { w in
              body.range(of: "MinisToast.show").map { w.upperBound <= $0.lowerBound } ?? false
          }) ?? false)
    check("the GLOBAL.md editor still uses that toast",
          codeOnly(memoryRaw).contains("MinisToast.show(AppLocalized(\"Saved\"))"))
}

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)") }
exit(failures == 0 ? 0 : 1)
