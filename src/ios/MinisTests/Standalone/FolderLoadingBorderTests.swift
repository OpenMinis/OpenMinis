// [UI-261023-02] A group with a running member shows a lit arc travelling
// round its tile border; members' running state is no longer passed through
// to the tile cells.
//
// Run: cd src/ios/MinisTests/Standalone && swift FolderLoadingBorderTests.swift
import Foundation

let root = FileManager.default.currentDirectoryPath + "/../../"
func read(_ p: String) -> String { (try? String(contentsOfFile: root + p, encoding: .utf8)) ?? "" }

var failures = 0
func check(_ name: String, _ ok: Bool) {
    print(ok ? "  ✅ \(name)" : "  ❌ \(name)")
    if !ok { failures += 1 }
}

let row = read("Views/ContentView/Sidebar/SessionRow.swift")
let groups = read("Views/ContentView/Sidebar/SidebarGroups.swift")
let grouping = read("Views/ContentView/ContentView+SidebarGrouping.swift")
let header = read("Views/ContentView/ContentView+SectionHeaders.swift")

let icon: String = {
    guard let r = row.range(of: "struct FolderComposedIcon: View {"),
          let end = row.range(of: "\nstruct FolderLoadingBorder: View {", range: r.upperBound..<row.endIndex)
    else { return "" }
    return String(row[r.lowerBound..<end.lowerBound])
}()
let border: String = {
    guard let r = row.range(of: "struct FolderLoadingBorder: View {"),
          let end = row.range(of: "\nstruct SessionRow: View, Equatable {", range: r.upperBound..<row.endIndex)
    else { return "" }
    return String(row[r.lowerBound..<end.lowerBound])
}()

print("▶️  the tile")
check("FolderComposedIcon and FolderLoadingBorder found", !icon.isEmpty && !border.isEmpty)
check("the tile takes isLoading and overlays the border only then",
      icon.contains("var isLoading = false")
      && icon.contains("if isLoading {\n                FolderLoadingBorder(cornerRadius: 12 * scale, lineWidth: 2 * scale,\n                                    color: loadingTint ?? .accentColor)"))
check("no per-cell spinner is left on the tile", !icon.contains("SpinningRing") && !icon.contains("spinsActive"))

print("▶️  the border")
check("drawn inside the tile on the tile's own rounded shape",
      border.contains("RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)")
      && border.contains("shape.strokeBorder("))
check("ring and arc are drawn in the given colour, no hard-coded accent [UI-261023-05]",
      border.contains("var color: Color = .accentColor")
      && border.contains("shape.strokeBorder(color.opacity(reduceMotion ? 0.9 : 0.25)")
      && border.contains(".init(color: color, location: 0.97)")
      && !border.contains("Color.accentColor"))
check("the arc is an angular gradient turned by the timeline",
      border.contains("AngularGradient(") && border.contains("angle: .degrees(t * 360)"))
check("the timeline pauses when the scene is not active",
      border.contains("TimelineView(.animation(minimumInterval: nil, paused: scenePhase != .active))"))
check("Reduce Motion: a still, lit ring and no timeline",
      border.contains("@Environment(\\.accessibilityReduceMotion) private var reduceMotion")
      && border.contains("opacity(reduceMotion ? 0.9 : 0.25)")
      && border.contains("if !reduceMotion {"))
check("the border takes no touches and is hidden from VoiceOver",
      border.contains(".allowsHitTesting(false)") && border.contains(".accessibilityHidden(true)"))

print("▶️  wiring")
check("the header lights the border only while folded, in the running member's colour [UI-261023-05]",
      header.contains("isLoading: group.isCollapsed && group.anyActive,")
      && header.contains("loadingTint: group.activeTint)"))
check("activeTint is the newest running member's colour (members are newest-first)",
      grouping.contains("g.anyActive = true\n                        g.activeTint = FolderGlyph.loadingTint(for: s.category)"))
check("no category colour of its own -> nil, so the accent is used",
      groups.contains("return icon == sessionCategoryIcon(for: nil) ? nil : icon.color"))
check("anyActive is computed over every member, not just the tile's four",
      grouping.contains("for s in m {") && grouping.contains("if !g.anyActive, activeIds.contains(s.id) {"))
check("members' running state no longer reaches the glyphs",
      groups.contains("static func memberTile(_ members: [ChatSession]) -> [FolderGlyph] {")
      && !groups.contains("var isActive = false")
      && grouping.contains("g.glyphs = FolderGlyph.memberTile(m)"))

print(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
