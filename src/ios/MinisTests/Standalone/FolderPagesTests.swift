#!/usr/bin/env swift
// [T-folder-pages] An open folder in the normal sidebar list shows its first
// 20 members; "Show N more" adds 20 at a time. A row that must stay visible
// (the selected / open session, a new-chat draft) widens the folder to the
// page that holds it. Closing a folder forgets its pages.
// [T-search-folder-collapse] In search results a folder can be folded for the
// current search only: a separate, unsaved set, cleared by a new query or by
// leaving search; the saved collapse state and UserDefaults are not touched.
//
//   [1] folderPage — pure: 15 / 20 / 21 / 45 members
//   [2] folderPagesRevealing — pure: the page that holds a revealed row
//   [3] state model: show-more from a revealed page, collapse resets pages,
//       pages kept across search, search collapse set lifetime
//   [4] source guards: grouping, memo key, toggle, both layouts, mini-bar,
//       selection commit, localization in every locale
//
// The search-results pager itself is covered by SearchFolderPagesTests.swift.
//
// Run: swift FolderPagesTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

// MARK: - Port (byte-identical with Views/ContentView/ContentView+SessionList.swift, guarded in [4])

enum ContentView {
    static let folderPageSize = 20

    // BEGIN folderPage
    static func folderPage(total: Int, pages: Int, pageSize: Int = folderPageSize)
        -> (shown: Int, remaining: Int) {
        let shown = min(max(0, total), max(1, pages) * max(1, pageSize))
        return (shown, max(0, total) - shown)
    }

    static func folderPagesRevealing(index: Int?, stored: Int, pageSize: Int = folderPageSize) -> Int {
        let floor = max(1, stored)
        guard let index, index >= 0 else { return floor }
        return max(floor, index / max(1, pageSize) + 1)
    }
    // END folderPage
}

// MARK: - [1] folderPage

print("▶️  1. folderPage — normal list")
for (total, shown, left) in [(15, 15, 0), (20, 20, 0), (21, 20, 1), (45, 20, 25), (0, 0, 0)] {
    let p = ContentView.folderPage(total: total, pages: 1)
    check("\(total) members, first page → \(shown) shown, \(left) behind Show more",
          p.shown == shown && p.remaining == left)
}
check("45 members, page 2 → 40 / 5", ContentView.folderPage(total: 45, pages: 2) == (40, 5))
check("45 members, page 3 → 45 / 0", ContentView.folderPage(total: 45, pages: 3) == (45, 0))

// MARK: - [2] folderPagesRevealing

print("\n▶️  2. folderPagesRevealing")
let R = ContentView.folderPagesRevealing
check("nothing to reveal keeps the stored pages", R(nil, 1, 20) == 1 && R(nil, 3, 20) == 3)
check("rows 0-19 are on page 1", R(0, 1, 20) == 1 && R(19, 1, 20) == 1)
check("row 20 (the 21st) needs page 2", R(20, 1, 20) == 2)
check("row 44 (the 45th) needs page 3", R(44, 1, 20) == 3)
check("never fewer than stored", R(5, 3, 20) == 3)
check("bad input clamps to one page", R(-1, 0, 20) == 1 && R(nil, 0, 20) == 1)

// MARK: - [3] state model (the rules the source guards in [4] pin to the app)

print("\n▶️  3. state model")
struct Sidebar {
    var members: [String: Int]          // folder → member count
    var collapsed: Set<String>          // saved
    var folderPages: [String: Int] = [:]
    var searching = false
    var searchCollapsed: Set<String> = []
    var searchPages: [String: Int] = [:]
    var revealIndex: [String: Int] = [:] // folder → display index of a must-show row
    var defaults: [String] = []          // what UserDefaults would hold

    func isCollapsed(_ f: String) -> Bool { searching ? searchCollapsed.contains(f) : collapsed.contains(f) }
    func pagesShown(_ f: String) -> Int {
        guard !isCollapsed(f) else { return 0 }
        if searching { return max(1, searchPages[f] ?? 1) }
        return ContentView.folderPagesRevealing(index: revealIndex[f], stored: folderPages[f] ?? 1)
    }
    func visible(_ f: String) -> (shown: Int, remaining: Int) {
        guard !isCollapsed(f) else { return (0, 0) }
        return ContentView.folderPage(total: members[f] ?? 0, pages: pagesShown(f))
    }
    mutating func showMore(_ f: String) {
        if searching { searchPages[f] = pagesShown(f) + 1 } else { folderPages[f] = pagesShown(f) + 1 }
    }
    mutating func toggle(_ f: String) {
        if searching {
            if searchCollapsed.contains(f) { searchCollapsed.remove(f) } else { searchCollapsed.insert(f) }
            return
        }
        if collapsed.contains(f) {
            collapsed = Set(members.keys); collapsed.remove(f)          // accordion
        } else {
            collapsed.insert(f)
        }
        folderPages = folderPages.filter { !collapsed.contains($0.key) }
        defaults = collapsed.sorted()
    }
    mutating func commitReveal() {
        for f in members.keys where !isCollapsed(f) && pagesShown(f) > (folderPages[f] ?? 1) {
            folderPages[f] = pagesShown(f)
        }
    }
    mutating func newQuery() { searchPages = [:]; searchCollapsed = [] }
    mutating func leaveSearch() { searching = false; searchPages = [:]; searchCollapsed = [] }
}

var s = Sidebar(members: ["A": 45, "B": 30], collapsed: ["B"])
check("open folder starts on the first 20", s.visible("A") == (20, 25))
s.showMore("A")
check("Show more → 40 shown, 5 left", s.visible("A") == (40, 5))
s.showMore("A")
check("Show more again → all 45, no row left", s.visible("A") == (45, 0))
s.toggle("A")
check("collapse forgets the pages", s.folderPages["A"] == nil && s.visible("A") == (0, 0))
s.toggle("A")
check("reopening starts on page 1 again", s.visible("A") == (20, 25))

s.revealIndex["A"] = 30
check("a selected 31st row widens the folder to page 2", s.visible("A") == (40, 5))
check("…without writing the stored pages yet", s.folderPages["A"] == nil)
s.showMore("A")
check("Show more counts from the page on screen (2 → 3), not the stored 1", s.visible("A") == (45, 0))
s.revealIndex = [:]
s.folderPages = [:]
s.revealIndex["A"] = 30
s.commitReveal()
s.revealIndex = [:]
check("selection moving on keeps the revealed page (rows don't vanish)", s.visible("A") == (40, 5))

let savedBefore = s.collapsed
let defaultsBefore = s.defaults
s.searching = true
s.searchPages["A"] = 2
check("search starts with every result folder open", !s.isCollapsed("A") && !s.isCollapsed("B"))
s.toggle("A")
check("search tap folds the folder for this search", s.isCollapsed("A") && s.visible("A") == (0, 0))
check("…saved collapse state untouched", s.collapsed == savedBefore)
check("…nothing written to UserDefaults", s.defaults == defaultsBefore)
s.toggle("A")
check("unfolding keeps its search pages", s.visible("A") == (40, 5))
s.toggle("B")
s.newQuery()
check("a new query clears search folds and pages", s.searchCollapsed.isEmpty && s.visible("A") == (20, 25))
s.toggle("A")
s.leaveSearch()
check("leaving search clears the folds", s.searchCollapsed.isEmpty)
check("leaving search restores the normal pages", s.visible("A") == (40, 5))
check("leaving search restores the saved collapse", s.isCollapsed("B") && !s.isCollapsed("A"))

// MARK: - [4] source guards

print("\n▶️  4. source guards")
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String { (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? "" }
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let r1 = s.range(of: a), let r2 = s.range(of: b, range: r1.upperBound..<s.endIndex) else { return "" }
    return String(s[r1.upperBound..<r2.lowerBound])
}
let dir = "Views/ContentView/"
let grouping = source(dir + "ContentView+SidebarGrouping.swift")
let list = source(dir + "ContentView+SessionList.swift")
let headers = source(dir + "ContentView+SectionHeaders.swift")
let search = source(dir + "ContentView+Search.swift")
let root = source(dir + "ContentView.swift")
let groups = source(dir + "Sidebar/SidebarGroups.swift")
let me = (try? String(contentsOf: URL(fileURLWithPath: #filePath), encoding: .utf8)) ?? ""

let appFn = between(list, "// BEGIN folderPage", "// END folderPage")
check("port is byte-identical with ContentView+SessionList",
      !appFn.isEmpty && appFn == between(me, "// BEGIN folderPage", "// END folderPage"))

// Grouping
check("collapse reads the search-only set in search, the saved set otherwise",
      grouping.contains("g.isCollapsed = searchResultsActive\n                ? searchCollapsedFolderIds.contains(fid)\n                : collapsedFolderIds.contains(fid)"))
check("normal list pages by folderPages, widened to a revealed row, not in select mode",
      grouping.contains("} else if !isSelecting {")
      && grouping.contains("pages = Self.folderPagesRevealing(index: revealIndex, stored: folderPages[fid] ?? 1)"))
check("reveal set = selected + open session + new-chat draft",
      grouping.contains("Set([selectedSessionId, currentStackSessionId, pendingFolderDraft?.draftId].compactMap { $0 })"))
check("a collapsed folder has no rows and no Show more", grouping.contains("if g.isCollapsed { g.ids = []; g.hiddenMatchCount = 0 }"))
check("aggregates and counts still read every member",
      grouping.contains("g.totalCount = m.count") && grouping.contains("for s in m {")
      && grouping.contains("g.latestDate = m.first?.updatedAt"))

// Memo key
let key = between(groups, "struct SidebarGroupsMemoKey: Equatable {", "\n}")
check("memo key carries folderPages / searchCollapsedFolderIds / isSelecting / revealIds",
      key.contains("let folderPages: [String: Int]") && key.contains("let searchCollapsedFolderIds: Set<String>")
      && key.contains("let isSelecting: Bool") && key.contains("let revealIds: Set<String>"))
check("…each only in the mode that reads it",
      grouping.contains("folderPages: pagesNormalList ? folderPages : [:],")
      && grouping.contains("searchCollapsedFolderIds: searchResultsActive ? searchCollapsedFolderIds : [],"))

// Toggle
let toggle = between(grouping, "func toggleFolderCollapsed(", "\n    }\n\n")
let searchBranch = between(toggle, "if searchResultsActive {", "return\n")
check("search branch flips only the search-only set",
      searchBranch.contains("searchCollapsedFolderIds.remove(folderId)")
      && searchBranch.contains("searchCollapsedFolderIds.insert(folderId)")
      && !searchBranch.contains("collapsedFolderIds =") && !searchBranch.contains("UserDefaults"))
check("normal toggle drops the pages of every folder that is now closed",
      toggle.contains("folderPages = folderPages.filter { !collapsedFolderIds.contains($0.key) }"))
check("both header entry points go through toggleFolderCollapsed",
      headers.components(separatedBy: "if let fid = group.folderId { toggleFolderCollapsed(fid, scrollProxy: scrollProxy) }").count - 1 == 2)
check("new chat in a search-folded folder reopens it there, not the saved state",
      between(headers, "private func newChatInFolder(_ folderId: String) {", "let draftId")
        .contains("if searchResultsActive {\n            searchCollapsedFolderIds.remove(folderId)"))

// Lifetime of the search-only set
check("search folds cleared when the query is emptied",
      between(search, "guard !query.isEmpty else {", "return").contains("searchCollapsedFolderIds = []"))
check("search folds cleared when a new result set arrives",
      search.contains("searchFolderPages = [:]\n                searchCollapsedFolderIds = []\n                searchMatchedIds = ids"))
check("search folds cleared when search is dismissed",
      between(search, "func dismissSearch() {", "\n    }\n").contains("searchCollapsedFolderIds = []"))
check("dismissing search leaves folderPages alone", !between(search, "func dismissSearch() {", "\n    }\n").contains("folderPages = [:]"))

// Rendering
check("Show more row in BOTH list layouts",
      list.components(separatedBy: "if group.hiddenMatchCount > 0, !isSelecting {\n                        folderShowMoreRow(group)").count - 1 == 2)
let row = between(list, "private func folderShowMoreRow(_ group: SidebarGroup) -> some View {", "\n    }\n")
check("normal-list tap writes folderPages from the pages on screen",
      row.contains("} else {\n                    folderPages[fid] = group.pagesShown + 1"))
check("fold chevron shows in search too", !between(headers, "if group.isFolderPinned {", ".rotationEffect").contains("if !searchResultsActive"))
check("a search-folded card says how many matches it hides",
      headers.contains("if searchResultsActive, group.isCollapsed, group.totalCount > 0 {")
      && headers.contains("Text(\"\\(group.totalCount) matches hidden\")"))
check("mini-bar treats a search-folded folder as closed",
      grouping.contains("&& !(searchResultsActive\n                     ? searchCollapsedFolderIds.contains($0.id)\n                     : collapsedFolderIds.contains($0.id))"))
check("mini-bar still shows only for an open, populated folder",
      headers.contains("if let fid = group.folderId, !group.isCollapsed, !group.ids.isEmpty {"))

// Selection commit
check("selection change stores pages a reveal opened",
      between(root, ".onChange(of: selectedSessionId) { newValue in", "if let sid = newValue {")
        .contains("commitRevealedFolderPages()"))
check("commit is gated on the pass's own key (not search / select passes)",
      between(grouping, "func commitRevealedFolderPages() {", "\n    }\n")
        .contains("guard let key = sidebarGroupsMemo.key,\n              !key.searchResultsActive, !key.isSelecting else { return }"))

// Localization: every locale of the catalog's most complete folder string.
let catalog = (try? JSONSerialization.jsonObject(with: Data(source("Localizable.xcstrings").utf8)) as? [String: Any])?["strings"] as? [String: Any] ?? [:]
func locales(_ k: String) -> Set<String> {
    Set((((catalog[k] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]).keys)
}
let all = locales("%lld chats")
check("reference locale set is non-trivial (\(all.count))", all.count >= 20)
for k in ["%lld matches hidden", "Show %lld more (%lld left)", "%lld matching chats"] {
    let missing = all.subtracting(locales(k))
    check("\"\(k)\" in every locale\(missing.isEmpty ? "" : " — missing \(missing.sorted())")", missing.isEmpty)
}

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
