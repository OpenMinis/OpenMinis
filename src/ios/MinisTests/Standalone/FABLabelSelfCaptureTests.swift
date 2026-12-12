// Tests for [T-ios-crash-objectdestroy-fab-uaf] — the home screen's search /
// new-chat controls must not capture ContentView in stored closures.
// (DraggableFAB gave way to a corner button group in UI-261024-01, and that to
// bottom-bar toolbar items in UI-261025-02.)
//
// The crash: `objectdestroy.90Tm` (owner: ContentView, resolved by
// disassembling the archive — `Tm` is a linker-merged outlined destructor with
// no DWARF name). A child view that stores an escaping closure capturing `self`
// drags an entire ContentView struct copy into that closure's heap context.
// When SwiftUI tears the graph down it releases the closure and destroys the
// stale copy field by field, but its `@State` boxes are already gone —
// SIGSEGV. iOS 16/17 only (old AttributeGraph teardown timing).
//
// `e3579b381` (2026-09-13) fixed the `onTap` half by routing it through a
// FABActionChannel with an explicit `[fabActions]` capture list, and
// deliberately left `label` alone pending crash data. That data arrived:
// build 1.14(21) — which contains e3579b381 — still crashed at
// `objectdestroy.90Tm` twice on 2026-09-20/21 (iOS 16.0.3 and 16.5.1). So the
// remaining leg is `label`, whose only `self` capture was the call to
// `fabCircleSurface` — an instance method that reads no instance state.
//
// These are SOURCE-LEVEL checks. The property that matters ("this closure does
// not capture self") is a compile-time fact about the ContentView sources, and
// ContentView cannot be instantiated in a standalone script — it pulls in the
// whole app graph. So the suite asserts the shape of the code that guarantees
// it, which is also what would catch a future regression.

import Foundation

/// The home screen sources - Views/ContentView/ plus Views/Settings/SettingsSheet.swift
/// and AppearanceSettingsView.swift, formerly the single file ContentView.swift -
/// read as one text with the files in path order.
func contentViewSource() -> String {
    var dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    for _ in 0..<7 {
        let ios = dir.appendingPathComponent("src/ios")
        let module = ios.appendingPathComponent("Views/ContentView")
        var files = (FileManager.default.enumerator(at: module, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "swift" }
        if !files.isEmpty {
            files += ["Views/Settings/SettingsSheet.swift", "Views/Settings/AppearanceSettingsView.swift"]
                .map { ios.appendingPathComponent($0) }
            return files.sorted { $0.path < $1.path }
                .compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
        }
        dir = dir.deletingLastPathComponent()
    }
    return ""
}

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}

let root = FileManager.default.currentDirectoryPath
func source(_ rel: String) -> String {
    var dir = URL(fileURLWithPath: root)
    for _ in 0..<7 {
        let p = dir.appendingPathComponent("src/ios/" + rel).path
        if let s = try? String(contentsOfFile: p, encoding: .utf8) { return s }
        dir = dir.deletingLastPathComponent()
    }
    return ""
}

let src = contentViewSource()
guard !src.isEmpty else {
    print("❌ could not locate Views/ContentView"); exit(1)
}
let lines = src.components(separatedBy: "\n")

print("\n[1] [UI-261025-02] the floating buttons are gone")
// Search and new chat became bottom-bar toolbar items; the stored-closure
// surfaces this suite guarded (DraggableFAB, fabCircleSurface) no longer exist.

check("no DraggableFAB", src.contains("DraggableFAB("), false)
check("no fabCircleSurface", src.contains("fabCircleSurface("), false)

print("\n[2] the toolbar items' closures capture the channel, never self")
func block(_ start: String) -> String {
    guard let r = src.range(of: start) else { return "" }
    var depth = 0, started = false
    var i = src.index(before: r.upperBound)
    while i < src.endIndex {
        let c = src[i]
        if c == "{" { depth += 1; started = true }
        else if c == "}" { depth -= 1; if started && depth == 0 { return String(src[r.lowerBound...i]) } }
        i = src.index(after: i)
    }
    return ""
}
let search = block("var homeSearchToolbarButton: some View {")
let newChat = block("var homeNewChatToolbarButton: some View {")
check("search button found", !search.isEmpty)
check("new chat button found", !newChat.isEmpty)
check("search action captures only the channel", search.contains("Button { [fabActions] in"))
check("new chat hands its closures a local channel", newChat.contains("let actions = fabActions"))
check("new chat: primary action captures the local", newChat.contains("primaryAction: { [actions] in"))
check("new chat: group entries capture the local", newChat.contains("Button { [actions] in"))
check("no `fabActions` used inside the stored closures of new chat",
      newChat.components(separatedBy: "fabActions").count - 1 == 1)
for (name, b) in [("search", search), ("new chat", newChat)] {
    check("\(name): no explicit `self.`", b.contains("self."), false)
}

print(failures == 0 ? "\n✅ ALL PASS" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
