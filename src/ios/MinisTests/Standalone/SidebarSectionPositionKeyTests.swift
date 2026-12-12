// [FIX-261023-02] iOS 16's List aborts when one batch update both inserts and
// moves a section to the same index ("attempt to perform an insert and a move
// to the same section (0)"). On iOS 16 the sidebar keys its sections by
// position, so a folder jumping to the top is never a section move.
//
// Run: cd src/ios/MinisTests/Standalone && swift SidebarSectionPositionKeyTests.swift
import Foundation

let root = FileManager.default.currentDirectoryPath + "/../../"
func read(_ p: String) -> String { (try? String(contentsOfFile: root + p, encoding: .utf8)) ?? "" }

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "  ✅ \(name)" : "  ❌ \(name)")
    if !ok { failures += 1 }
}

let list = read("Views/ContentView/ContentView+SessionList.swift")
let groups = read("Views/ContentView/Sidebar/SidebarGroups.swift")

print("▶️  wiring")
check("both sidebar Lists (stack and split) key sections through SidebarSectionSlot",
      list.components(separatedBy: "ForEach(SidebarSectionSlot.slots(groups)) { slot in").count == 3)
check("no section ForEach is keyed by group id or index directly any more",
      !list.contains("ForEach(Array(groups.enumerated())"))
check("the section body still reads index and group from the slot",
      list.components(separatedBy: "let index = slot.index\n                let group = slot.group").count == 3)
check("rows stay keyed by the session id", list.contains("ForEach(group.ids, id: \\.self)"))

print("▶️  the key")
check("position only below iOS 17",
      groups.contains("if #available(iOS 17.0, *) { return false }\n        return true"))
check("position key is p:<index>, otherwise the group id",
      groups.contains("id: byPosition ? \"p:\\(index)\" : group.id)"))

// Mirror of SidebarSectionSlot.slots, run on a real reorder: a send in the
// second folder makes it the newest, so it jumps to the top.
func keys(_ ids: [String], byPosition: Bool) -> [String] {
    ids.enumerated().map { byPosition ? "p:\($0.offset)" : $0.element }
}
/// Sections whose key survives but whose relative order changed = moves.
func sectionMoves(_ old: [String], _ new: [String]) -> Int {
    let common = old.filter(new.contains)
    let newOrder = new.filter(old.contains)
    return zip(common, newOrder).filter { $0 != $1 }.count
}
let before = ["b:Pinned", "f:A", "f:B", "f:C", "b:Today", "b:Yesterday"]
let after  = ["b:Pinned", "f:B", "f:A", "f:C", "b:Today", "b:Yesterday"]
check("by group id, the folder jump is a section move (the iOS 16 crash input)",
      sectionMoves(keys(before, byPosition: false), keys(after, byPosition: false)) > 0)
check("by position, the same jump moves no section",
      sectionMoves(keys(before, byPosition: true), keys(after, byPosition: true)) == 0)
let grown = ["b:Pinned", "f:B", "f:A", "f:C", "b:Today", "b:Yesterday", "b:Previous 7 Days"]
let k0 = keys(before, byPosition: true), k1 = keys(grown, byPosition: true)
check("by position, a new section is only ever appended at the end",
      Array(k1.prefix(k0.count)) == k0 && sectionMoves(k0, k1) == 0)

print(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
