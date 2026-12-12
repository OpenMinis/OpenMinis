#!/usr/bin/env swift
// [T-path-ellipsis] The file browser's path bar folds a deep path:
//   [1] PathBreadcrumbBar.slots (cut from FileBrowserView.swift and compiled
//       as-is): <= 4 components in full; > 4 -> root, "···" (the middle, in
//       order), parent, current; every component reachable exactly once
//   [2] rendering: "···" is a Menu whose items jump with onTap(index), styled
//       as a 44pt capsule; chevrons only between slots; both bars share it
//
// Run: swift PathBreadcrumbFoldTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let browser = (try? String(contentsOf: iosRoot.appendingPathComponent("Views/Rootfs/FileBrowserView.swift"), encoding: .utf8)) ?? ""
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

guard let block = between(browser, "// BEGIN path-breadcrumb-slots", "// END path-breadcrumb-slots") else {
    print("❌ path-breadcrumb-slots block not found"); exit(1)
}

print("[1] slots")
let harness = """
import Foundation
struct PathBreadcrumbBar {
\(block)
}
typealias B = PathBreadcrumbBar
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
CHECK("threshold is 4", B.maxFullCount == 4)
CHECK("empty path: nothing", B.slots(count: 0).isEmpty)
CHECK("1..4 components: all shown", (1...4).allSatisfy { n in B.slots(count: n) == (0..<n).map { .component($0) } })
CHECK("5: root · ··· [1,2] · parent · current", B.slots(count: 5) == [.component(0), .folded([1, 2]), .component(3), .component(4)])
CHECK("6: ··· holds [1,2,3]", B.slots(count: 6) == [.component(0), .folded([1, 2, 3]), .component(4), .component(5)])
CHECK("deep path always 4 slots", (5...40).allSatisfy { B.slots(count: $0).count == 4 })
// Every component reachable exactly once, in order, root to current.
func flat(_ s: [B.Slot]) -> [Int] { s.flatMap { if case .component(let i) = $0 { return [i] }; if case .folded(let a) = $0 { return a }; return [] } }
CHECK("every component reachable once, in order", (0...40).allSatisfy { flat(B.slots(count: $0)) == Array(0..<$0) })
CHECK("folded part never empty", (5...40).allSatisfy { n in B.slots(count: n).contains { if case .folded(let a) = $0 { return !a.isEmpty }; return false } })
exit(fails == 0 ? 0 : 1)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pathfold-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("t").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("slots block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("slot checks all pass", status == 0 && !out.contains("❌"))
}

print("[2] rendering")
let bar = between(browser, "struct PathBreadcrumbBar: View {", "\n}\n") ?? ""
let folded = between(bar, "private func foldedCapsule(_ indices: [Int]) -> some View {", "\n    }\n") ?? ""
check("the bar lays out from slots", bar.contains("let slots = Self.slots(count: components.count)")
      && bar.contains("case .component(let index):\n                            componentCapsule(index)")
      && bar.contains("case .folded(let indices):\n                            foldedCapsule(indices)"))
check("chevrons only between slots", bar.contains("if slot != slots.last {"))
check("··· is a Menu of the folded folders, each jumping with onTap", folded.contains("Menu {")
      && folded.contains("ForEach(indices, id: \\.self) { index in\n                Button { onTap(index) } label: {")
      && folded.contains("Label(components[index], systemImage: \"folder\")"))
check("··· looks like its neighbours: ellipsis on a tertiary-fill capsule, 44pt hit",
      folded.contains("Image(systemName: \"ellipsis\")") && folded.contains(".background(Color(UIColor.tertiarySystemFill), in: Capsule())")
        && folded.contains(".frame(minWidth: Self.minHitSize, minHeight: Self.minHitSize)"))
check("··· is as tall as the text capsules (hidden subheadline glyph sizes it)",
      folded.contains("Text(verbatim: \"M\")\n                .font(.subheadline)\n                .hidden()"))
check("··· has a spoken label", folded.contains(".accessibilityLabel(AppLocalized(\"More\"))"))
check("current folder still inert and tinted", bar.contains(".disabled(current)") && bar.contains("Color.accentColor.opacity(0.15)"))
check("still scrolls to the current folder (its id is kept)", bar.contains(".id(index)") && bar.contains("proxy.scrollTo(last, anchor: .trailing)"))
check("browser and folder picker both use the bar",
      browser.components(separatedBy: "PathBreadcrumbBar(\n").count == 3)

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
