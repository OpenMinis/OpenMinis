#!/usr/bin/env swift
// [UI-261024-01] FoldAvoidance.clearance - how far the home button group
// moves off iPhone Duo's hinge. Compiles the shipping block from
// Views/ContentView/Support/FoldAvoidance.swift.
//
//   [1] no fold / a fold elsewhere: no move
//   [2] book posture (vertical fold over the group): trailing (+x) just clear
//   [3] tabletop (horizontal fold over the group): down (+y) just clear
//   [4] a fold that would need a big jump: no move (no drastic relayout)
//
// Run: swift FoldAvoidanceTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let source = (try? String(contentsOf: iosRoot.appendingPathComponent("Views/ContentView/Support/FoldAvoidance.swift"), encoding: .utf8)) ?? ""
guard let b = source.range(of: "    // BEGIN clearance\n"),
      let e = source.range(of: "    // END clearance", range: b.upperBound..<source.endIndex) else {
    print("❌ clearance block not found"); exit(1)
}
let program = "import CoreGraphics\nenum FoldAvoidance {\n" + source[b.upperBound..<e.lowerBound] + "}\n\n" + #"""
var failures = 0
func check(_ label: String, _ ok: Bool) { print(ok ? "  ✅ \(label)" : "  ❌ \(label)"); if !ok { failures += 1 } }
let group = CGRect(x: 0, y: 0, width: 56, height: 124)
print("[1] nothing to avoid")
check("no folds", FoldAvoidance.clearance(of: group, from: [], maxShift: 96) == .zero)
check("a fold elsewhere", FoldAvoidance.clearance(of: group, from: [CGRect(x: 300, y: -500, width: 20, height: 2000)], maxShift: 96) == .zero)
print("[2] book posture")
let book = FoldAvoidance.clearance(of: group, from: [CGRect(x: 30, y: -400, width: 24, height: 1200)], maxShift: 96)
check("moves trailing just past the fold: \(book)", book == CGSize(width: 54, height: 0))
print("[3] tabletop posture")
let table = FoldAvoidance.clearance(of: group, from: [CGRect(x: -500, y: 40, width: 1400, height: 20)], maxShift: 96)
check("moves down just past the fold: \(table)", table == CGSize(width: 0, height: 60))
print("[4] small moves only")
// A 200pt-wide row (the search bar beside new chat) over a fold at 120-150
// would need 150pt to clear: that is a jump, not a nudge.
check("a 150pt jump is not made",
      FoldAvoidance.clearance(of: CGRect(x: 0, y: 0, width: 200, height: 56),
                              from: [CGRect(x: 120, y: -400, width: 30, height: 1200)], maxShift: 96) == .zero)
check("but the same fold nearer the edge is cleared",
      FoldAvoidance.clearance(of: CGRect(x: 0, y: 0, width: 200, height: 56),
                              from: [CGRect(x: 40, y: -400, width: 30, height: 1200)], maxShift: 96) == CGSize(width: 70, height: 0))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
"""#
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fold-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! program.write(to: file, atomically: true, encoding: .utf8)
let run = Process()
run.executableURL = URL(fileURLWithPath: "/usr/bin/env")
run.arguments = ["swift", file.path]
try! run.run()
run.waitUntilExit()
exit(run.terminationStatus)
