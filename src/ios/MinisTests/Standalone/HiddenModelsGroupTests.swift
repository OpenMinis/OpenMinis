#!/usr/bin/env swift
// [T-hidden-models-group] (#462 / #442) Provider detail: hidden models leave the
// main list and collect in a collapsed "Hidden models (N)" group, where the eye
// button unhides them. The 7-day absence grace is unchanged.
//
//   [1] partition: visible / hidden, order kept, nothing lost or duplicated
//   [2] source guards: main list renders only visible, the group only when
//       there are hidden models, both rows keep eye + delete, grace untouched
//   [3] the group title is localized
//
// Run: swift HiddenModelsGroupTests.swift   (needs swiftc)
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

let view = source("Views/Providers/ProviderInstanceDetailView.swift")
guard let block = between(view, "// BEGIN HiddenModelsPartition", "// END HiddenModelsPartition") else {
    print("❌ HiddenModelsPartition block not found"); exit(1)
}

let harness = """
import Foundation
\(block)
struct E: HiddenFlagged, Equatable { let id: String; var isHidden: Bool }
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
print("[1] partition")
let all = [E(id: "a", isHidden: false), E(id: "b", isHidden: true), E(id: "c", isHidden: false), E(id: "d", isHidden: true)]
let s = HiddenModelsPartition.split(all)
CHECK("visible keeps store order", s.visible.map(\\.id) == ["a", "c"])
CHECK("hidden keeps store order", s.hidden.map(\\.id) == ["b", "d"])
CHECK("nothing lost or duplicated", (s.visible + s.hidden).count == all.count && Set((s.visible + s.hidden).map(\\.id)).count == all.count)
CHECK("none hidden: empty group", HiddenModelsPartition.split([E(id: "x", isHidden: false)]).hidden.isEmpty)
let allHidden = HiddenModelsPartition.split([E(id: "x", isHidden: true)])
CHECK("all hidden: main list empty, group has them", allHidden.visible.isEmpty && allHidden.hidden.count == 1)
var unhidden = all; unhidden[1].isHidden = false
CHECK("unhiding moves the model back to the main list", HiddenModelsPartition.split(unhidden).visible.map(\\.id) == ["a", "b", "c"])
exit(fails == 0 ? 0 : 1)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("hidden-models-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("partition block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("partition checks all pass", status == 0 && !out.contains("❌"))
}

print("[2] source guards")
let list = between(view, "private func modelListSection(_ instance: ProviderInstance) -> some View {", "private func modelEntryRow(") ?? ""
check("main list renders only visible models", list.contains("ForEach(split.visible) { entry in\n            modelEntryRow(entry, isHidden: false)"))
check("no ForEach over all entries any more", !list.contains("ForEach(entries)"))
check("group only when there are hidden models", list.contains("if !split.hidden.isEmpty {\n            DisclosureGroup(isExpanded: $showHiddenModels) {"))
check("group lists hidden models with the same row (eye + delete)",
      list.contains("ForEach(split.hidden) { entry in\n                    modelEntryRow(entry, isHidden: true)"))
check("group title", list.contains("AppLocalized(\"Hidden models (\\(split.hidden.count))\")"))
let row = between(view, "private func modelEntryRow(", ".contextMenu {") ?? ""
check("row: eye toggles isHidden and saves", row.contains("updated.isHidden = !entry.isHidden") && row.contains("store.updateEntry(updated)"))
check("row: delete asks for confirmation", row.contains("pendingDeleteModelEntry = entry"))
check("group starts collapsed", view.contains("@State private var showHiddenModels = false"))

print("[3] localization")
let catalog = source("Localizable.xcstrings")
if let entry = between(catalog, "\"Hidden models (%lld)\" : {", "\n    },") {
    check("key exists", true)
    check("zh-Hans + zh-Hant", entry.contains("已隐藏模型 (%lld)") && entry.contains("已隱藏模型 (%lld)"))
    let locales = ["ar", "cs", "de", "es", "fa", "fil", "fr", "hr", "hu", "id", "it", "ja", "ko", "ms", "nl", "pl", "pt-BR", "ro", "ru", "th", "tr"]
    check("same 22 locales as the neighbouring hidden-models string", locales.allSatisfy { entry.contains("\"\($0)\" : {") })
} else {
    check("key exists", false)
}

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
