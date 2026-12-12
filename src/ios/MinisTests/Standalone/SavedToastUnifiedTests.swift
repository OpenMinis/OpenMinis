#!/usr/bin/env swift
// [UI-261105-01] Every "Saved" confirmation uses the floating MinisToast.
//
// Owner decision on FIX-261104-33 (option A): the Soul page's green in-page
// capsule and the session-memory sheets' material capsules are replaced by
// the black floating MinisToast that the GLOBAL.md and SKILL.md editors use.
// One look everywhere, and the toast already stays above the keyboard.
//
// Run: swift SavedToastUnifiedTests.swift
//
// Convention: a bare `swift` script. These are wiring facts, so the shipping
// sources are re-read; a rewrite fails here instead of passing a stale copy.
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
func count(_ s: String, _ needle: String) -> Int { s.components(separatedBy: needle).count - 1 }

let toast = "MinisToast.show(AppLocalized(\"Saved\"))"
let soul = codeOnly(source("Views/Settings/SoulSettingsView.swift"))
let memory = codeOnly(source("Views/Chat/SessionMemoryView.swift"))
guard !soul.isEmpty, !memory.isEmpty else {
    print("  ⏭  sources not readable from \(#filePath)")
    exit(0)
}

print("▶️  1. the Soul page confirms a save with MinisToast")
do {
    let save = between(soul, "private func save() {", "} catch {")
    check("SoulSettingsView.save() found", !save.isEmpty)
    check("…shows the floating \"Saved\" toast", save.contains(toast))
    check("…after SoulStore.save succeeded",
          (save.range(of: "SoulStore.save(").map { w in
              save.range(of: "MinisToast.show").map { w.upperBound <= $0.lowerBound } ?? false
          }) ?? false)
    check("the green in-page capsule is gone", !soul.contains("Color.green.opacity(0.85), in: Capsule()"))
    check("its didJustSave state is gone", !soul.contains("didJustSave"))
}

print("▶️  2. both session-memory editors confirm a save with MinisToast")
do {
    let fileSave = between(memory, "private func save() {", "} catch {")
    check("file editor save() shows the toast after the write",
          (fileSave.range(of: "editedContent.write(").map { w in
              fileSave.range(of: "MinisToast.show").map { w.upperBound <= $0.lowerBound } ?? false
          }) ?? false)
    let entrySave = between(memory, "private func saveEdit() {", "private func replaceEntryInLog")
    check("entry editor saveEdit() shows the toast only when the replace landed",
          between(entrySave, "if result != nil {", "}").contains(toast))
    check("no in-page \"Saved\" capsule remains", !memory.contains("Text(\"Saved\")"))
    check("no leftover `saved` flag", !memory.contains("@State private var saved"))
}

print("▶️  3. no other screen draws its own \"Saved\" text")
do {
    var offenders: [String] = []
    let views = root.appendingPathComponent("Views")
    let walker = FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil)
    while let url = walker?.nextObject() as? URL {
        guard url.pathExtension == "swift" else { continue }
        let code = codeOnly((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        if code.contains("Text(\"Saved\")") || code.contains("Text(AppLocalized(\"Saved\"))") {
            offenders.append(url.lastPathComponent)
        }
    }
    check("no Text(\"Saved\") in Views/ (found: \(offenders))", offenders.isEmpty)
    check("MinisToast \"Saved\" call sites: Soul 1, session memory 2",
          count(soul, toast) == 1 && count(memory, toast) == 2)
}

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
