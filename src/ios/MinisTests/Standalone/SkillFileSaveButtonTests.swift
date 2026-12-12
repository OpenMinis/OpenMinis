#!/usr/bin/env swift
// [FIX-261105-03] The SKILL.md editor shows Save only after a real edit.
//
// Bug: opening a skill file showed Save at once, so it could be "saved" with
// no edit. `hasChanges` was a flag set in `onChange(of: content)`, and the
// onAppear load (`content = readSkillFile(...)`) is itself a change of
// `content`, so the flag flipped before the user typed anything.
//
// Fix: Save is derived from the text, `content != savedContent`, where
// `savedContent` is what is on disk (set by the load and by each save). A
// load leaves the two equal; an edit makes them differ; undoing the edit
// hides Save again.
//
// Run: swift SkillFileSaveButtonTests.swift
//
// Part 1 re-reads the shipping source (wiring); part 2 runs the same rule on
// the event sequence that caused the bug.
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
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("///") }
        .joined(separator: "\n")
}
func between(_ s: String, _ start: String, _ end: String) -> String {
    guard let a = s.range(of: start),
          let b = s.range(of: end, range: a.upperBound..<s.endIndex) else { return "" }
    return String(s[a.upperBound..<b.lowerBound])
}

let raw = source("Views/Skills/SkillsManagementView.swift")
guard !raw.isEmpty else {
    print("  ⏭  sources not readable from \(#filePath)")
    exit(0)
}
let view = codeOnly(between(raw, "private struct SkillFileDetailView: View {", "// MARK: - Minis Skills Browser"))

print("▶️  1. SkillFileDetailView wiring")
check("SkillFileDetailView found", !view.isEmpty)
check("Save visibility is derived from the text: hasChanges == content != savedContent",
      view.contains("private var hasChanges: Bool { content != savedContent }"))
check("no stored hasChanges flag", !view.contains("@State private var hasChanges"))
check("no onChange(of: content) that marks the editor dirty", !view.contains("onChange(of: content)"))
let appear = between(view, ".onAppear {", "}")
check("onAppear records the loaded text as the saved baseline",
      appear.contains("savedContent = loaded") && appear.contains("content = loaded"))
let save = between(view, "private func save() {", "} catch {")
check("save() moves the baseline only after the write succeeded",
      (save.range(of: "writeSkillFile").map { w in
          save.range(of: "savedContent = content").map { w.upperBound <= $0.lowerBound } ?? false
      }) ?? false)
check("Save button is still gated on hasChanges",
      between(view, ".toolbar {", "ToolbarItem").contains("if hasChanges"))

print("▶️  2. the rule on the event sequence")
struct Editor {
    var content = ""
    var savedContent = ""
    var showsSave: Bool { content != savedContent }
    mutating func load(_ disk: String) { savedContent = disk; content = disk }
    mutating func type(_ s: String) { content += s }
    mutating func save() { savedContent = content }
}
var e = Editor()
e.load("---\nname: demo\n---\nbody\n")
check("after opening: no Save", !e.showsSave)
e.type("x")
check("after an edit: Save", e.showsSave)
e.save()
check("after saving: no Save", !e.showsSave)
e.type("y"); e.content.removeLast()
check("edit then undo back to the saved text: no Save", !e.showsSave)
var empty = Editor()
empty.load("")
check("an empty or unreadable file opens without Save", !empty.showsSave)

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
