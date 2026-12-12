// [FIX-261103-10] Where a session dropped on the home list lands.
//
// 1. The router's nearest-target rule (FolderFileDrop.swift, block between
//    "BEGIN/END FolderDropNearest"), compiled and run here: a card takes a
//    drop up to `tolerance` outside its edge, an expanded card's member rows
//    are part of it, a gap goes to the nearer edge and then the nearer
//    centre, a header row competes the same way.
// 2. Source guards: every row and header carries a zone, headers bleed into
//    their insets, the list itself has a catcher, the highlight and the drop
//    use the router, member rows light up with their card.
//
// Run: swift FolderDropHitAreaTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    if !cond { failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String { (try? String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8)) ?? "" }
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r1 = s.range(of: a), let r2 = s.range(of: b, range: r1.upperBound..<s.endIndex) else { return nil }
    return String(s[r1.upperBound..<r2.lowerBound])
}
@discardableResult
func run(_ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try? p.run()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
}

let drop = source("Views/ContentView/Sidebar/FolderFileDrop.swift")
let block = between(drop, "// BEGIN FolderDropNearest (FolderDropHitAreaTests compiles this block)", "// END FolderDropNearest") ?? ""

print("▶️  nearest-target rule")
check("the rule block was found", block.contains("static func nearest("))
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("drophit-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let program = """
import Foundation
import CoreGraphics
struct Target: Equatable { let key: String; let folderId: String? }
enum R {
    static let tolerance: CGFloat = 10
\(block)
}
func r(_ y: CGFloat, _ h: CGFloat, x: CGFloat = 6, w: CGFloat = 418) -> CGRect { CGRect(x: x, y: y, width: w, height: h) }
let card1 = Target(key: "c1", folderId: "c1")      // collapsed card 373-437
let card2 = Target(key: "c2", folderId: "c2")      // expanded: header 445-509, members 509-573, 573-637
let header = Target(key: "date-header:Today", folderId: nil)  // 135-173
let areas: [(Target, [CGRect])] = [
    (card1, [r(373, 64)]),
    (card2, [r(445, 64), r(509, 64), r(573, 64)]),
    (header, [r(135, 38, x: 0, w: 430)]),
]
func at(_ y: CGFloat, _ x: CGFloat = 200) -> String { R.nearest(to: CGPoint(x: x, y: y), among: areas)?.key ?? "nil" }
print([at(405), at(366), at(362), at(441 - 2), at(441 + 2), at(441), at(600), at(645), at(649), at(180), at(190), at(405, 2), at(405, -8)].joined(separator: ","))
"""
let file = dir.appendingPathComponent("main.swift")
try? program.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run(["xcrun", "swiftc", "-suppress-warnings", "-o", exe, file.path])
check("the rule compiles on its own", cc == 0, ccOut)
if cc == 0 {
    let (_, out) = run([exe])
    let v = out.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: ",")
    let expected = ["c1", "c1", "nil", "c1", "c2", "c1", "c2", "c2", "nil", "date-header:Today", "nil", "c1", "nil"]
    let labels = ["inside the card", "7pt above its top edge", "11pt above: outside the tolerance",
                  "gap, nearer card 1", "gap, nearer card 2", "gap midpoint: the nearer centre (card 1)",
                  "an expanded card's member row", "8pt below its last member", "12pt below: outside",
                  "7pt below a header row", "17pt below a header: outside",
                  "4pt left of the card", "14pt left of the card: outside"]
    for (i, label) in labels.enumerated() {
        check(label, v.count == expected.count && v[i] == expected[i], "got \(v.count > i ? v[i] : "?"), want \(expected[i])")
    }
}
try? FileManager.default.removeItem(at: dir)

print("▶️  source guards")
check("tolerance is 10pt", drop.contains("static let tolerance: CGFloat = 10"))
check("one router decides for every zone", drop.contains("view.addInteraction(UIDropInteraction(delegate: FolderDropRouter.shared))"))
check("highlight and drop use the same resolution",
      drop.contains("setHovered(hit?.0)") && drop.contains("guard let (target, payload) = accepted(session, interaction) else { return }"))
check("files never land on a date header", drop.contains("if payload == .files && target.folderId == nil { return nil }"))
check("the list itself has a catcher for the gaps between cells",
      drop.contains("while let cur = v, !(cur is UICollectionView) { v = cur.superview }")
      && drop.contains("list.addInteraction(UIDropInteraction(delegate: FolderDropRouter.shared))"))
check("member rows count as their card, 6pt in like their background",
      drop.contains("case .member(let id):") && drop.contains("UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)"))
let rows = source("Views/ContentView/Sidebar/SessionListRows.swift")
check("both row kinds carry a zone", rows.components(separatedBy: ".background { FolderDropZone(role: dropRole) }").count - 1 == 2)
check("a member row is part of its folder", rows.contains("if inFolder, let fid = session.folderId { return .member(folderId: fid) }"))
check("member rows light up with the card", rows.components(separatedBy: ".overlay { if isDropTarget { FolderMemberRowDropTint(isLast: isLastInFolder) } }").count - 1 == 2)
let headers = source("Views/ContentView/ContentView+SectionHeaders.swift")
check("the card's zone measures from the card as drawn",
      headers.contains("FolderDropZone(role: .folder(") && headers.contains("bottom: (group.isCollapsed || group.ids.isEmpty) ? 4 : 0, right: 6)))"))
check("date headers: the whole row, bleeding into its insets",
      headers.contains("FolderDropZone(role: .dateHeader(key: Self.dateHeaderDropKey(group.label)))\n                    .padding(FolderDropZone.headerBleed)"))
check("the router sets the highlight and runs the drop",
      headers.contains("router.onHover = { key in") && headers.contains("router.onSessions = { folderId, ids in moveDroppedSessions(ids, toFolder: folderId) }"))
let list = source("Views/ContentView/ContentView+SessionList.swift")
check("the Groups divider carries a catcher on both lists",
      list.components(separatedBy: ".background { FolderDropZone(role: .catcher).padding(FolderDropZone.headerBleed) }").count - 1 == 2)
check("rows learn when their folder is the target",
      list.components(separatedBy: "isDropTarget: group.folderId != nil && dropTargetFolderId == group.folderId,").count - 1 == 2)
check("the router is configured with the other list actions", source("Views/ContentView/ContentView.swift").contains("configureFolderDropRouter()  // [FIX-261103-10]"))
check("the old per-card target is gone", !drop.contains("struct FolderFileDropTarget") && !headers.contains("FolderFileDropTarget("))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
