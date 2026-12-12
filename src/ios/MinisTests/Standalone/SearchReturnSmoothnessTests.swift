#!/usr/bin/env swift
// [PERF-261030-01] Search -> open a result -> back dropped frames:
//   (a) the 0.6 s refresh after the pop re-diffed the whole list (50-90 ms
//       with ~2000 rows) as the pop landed, though the rows already showed
//       current data;
//   (b) the search bar's onAppear focused the field every time it appeared,
//       so the keyboard came up a second time on the way back.
// Compiles the shipping functions out of ContentView+SessionRefresh.swift and
// ContentView+Search.swift into a harness class with the same state, and runs
// the user's sequences; then pins the wiring in source.
//
// Run: swift SearchReturnSmoothnessTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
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
/// A method of the extension, from its `func` line to its closing brace.
func method(_ s: String, _ name: String) -> String? {
    guard let r0 = s.range(of: "    func \(name)("),
          let r1 = s.range(of: "\n    }\n", range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.lowerBound..<r1.upperBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let refresh = source("Views/ContentView/ContentView+SessionRefresh.swift")
let search = source("Views/ContentView/ContentView+Search.swift")
let content = source("Views/ContentView/ContentView.swift")
let fab = source("Views/ContentView/ContentView+FAB.swift")
guard let flush = method(search, "flushRefreshDeferredForSearch"),
      let note = method(search, "noteSearchFocusForNavigation"),
      let appeared = method(search, "searchBarAppeared"),
      let skip = between(refresh, "        outgoingPreviewRefreshWork?.cancel()\n", "        let work = DispatchWorkItem {") else {
    print("❌ shipping functions not found"); exit(1)
}

print("[1] the shipping functions, run")
let harness = """
import Foundation
struct Log { func info(_ s: String) {} }
let refreshLogger = Log()
final class Home {
    var showSearchBar = false
    var searchText = ""
    var isSearching: Bool { showSearchBar && !searchText.isEmpty }
    var searchFocused = false
    var navigationPath: [String] = []
    var outgoingRefreshDeferredForSearch = false
    var searchRefocusOnReturn: Bool?
    var refreshes = 0
    var scheduled = 0
    func refreshSessionList() { refreshes += 1 }
    // the start of scheduleOutgoingPreviewRefresh, then "scheduled"
    func scheduleOutgoingPreviewRefresh() {
\(skip)
        scheduled += 1
    }
\(flush)
\(note)
\(appeared)
    // what the views do
    func openSearch() { showSearchBar = true; searchBarAppeared() }
    func push() { navigationPath = ["chat"]; noteSearchFocusForNavigation(); searchFocused = false }
    func pop() { navigationPath = []; noteSearchFocusForNavigation(); scheduleOutgoingPreviewRefresh(); searchBarAppeared() }
    func clearSearch() { searchText = ""; if outgoingRefreshDeferredForSearch && searchText.isEmpty { flushRefreshDeferredForSearch() } }
}
func p(_ k: String, _ v: Any) { print("\\(k)=\\(v)") }
// A: search, keyboard up, open a result, back
var h = Home(); h.openSearch(); h.searchText = "trip"
p("openFocus", h.searchFocused)
h.push(); h.pop()
p("A.scheduled", h.scheduled); p("A.deferred", h.outgoingRefreshDeferredForSearch); p("A.refocus", h.searchFocused)
h.clearSearch()
p("A.afterClear.refreshes", h.refreshes); p("A.afterClear.deferred", h.outgoingRefreshDeferredForSearch)
// B: search, keyboard put away, open a result, back
h = Home(); h.openSearch(); h.searchText = "trip"; h.searchFocused = false
h.push(); h.pop()
p("B.refocus", h.searchFocused); p("B.pending", h.searchRefocusOnReturn as Any)
// C: no search, open a chat, back: the refresh is scheduled as before
h = Home(); h.push(); h.pop()
p("C.scheduled", h.scheduled); p("C.deferred", h.outgoingRefreshDeferredForSearch)
// D: search bar open but empty text: not searching, refresh as before
h = Home(); h.openSearch(); h.push(); h.pop()
p("D.scheduled", h.scheduled)
// E: two round trips: the second remembers its own focus
h = Home(); h.openSearch(); h.searchText = "x"; h.push(); h.pop(); h.searchFocused = false; h.push(); h.pop()
p("E.refocus", h.searchFocused)
// F: flushing twice refreshes once
h = Home(); h.outgoingRefreshDeferredForSearch = true; h.flushRefreshDeferredForSearch(); h.flushRefreshDeferredForSearch()
p("F.refreshes", h.refreshes)
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("searchreturn-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! harness.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-o", exe, file.path])
check("the shipping functions compile into the harness", cc == 0, ccOut)
if cc != 0 { exit(1) }
var o: [String: String] = [:]
for line in run(exe, []).1.split(separator: "\n") {
    let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
    if parts.count == 2 { o[parts[0]] = parts[1] }
}
func r(_ k: String) -> String { o[k] ?? "<missing>" }
check("opening search still focuses the field", r("openFocus") == "true")
check("back to search results: the 0.6 s full refresh is skipped, and owed", r("A.scheduled") == "0" && r("A.deferred") == "true")
check("…the field had focus when the chat opened, so it gets it back", r("A.refocus") == "true")
check("…clearing the search runs the owed refresh once", r("A.afterClear.refreshes") == "1" && r("A.afterClear.deferred") == "false")
check("keyboard put away before opening the chat: it does not come back on the way back",
      r("B.refocus") == "false" && r("B.pending") == "nil")
check("no search: the refresh is scheduled exactly as before", r("C.scheduled") == "1" && r("C.deferred") == "false")
check("search bar open but nothing typed (not searching): refresh as before", r("D.scheduled") == "1")
check("each round trip remembers its own focus", r("E.refocus") == "false")
check("an owed refresh runs once", r("F.refreshes") == "1")

print("[2] wiring")
check("the skip is keyed on isSearching and logged", skip.contains("if isSearching {\n            outgoingRefreshDeferredForSearch = true")
      && skip.contains("[SessionRefresh] pop refresh deferred: search showing"))
check("…with the reason it shows nothing stale written next to it",
      refresh.contains("the rows (search results included - they are\n        // `sessions` filtered by searchMatchedIds) read the in-memory sessions"))
check("the rows' freshness source is real: ContentView refreshes on .sessionDidUpdate while a chat is on top",
      content.contains("NotificationCenter.default.publisher(for: .sessionDidUpdate)"))
check("the search ending (empty query, dismiss) runs the owed refresh",
      search.contains("guard !query.isEmpty else {\n            // [PERF-261030-01] The search is over: the refresh it held back.\n            flushRefreshDeferredForSearch()")
      && (method(search, "dismissSearch") ?? "").contains("flushRefreshDeferredForSearch()"))
check("dismissing the search forgets a pending refocus", (method(search, "dismissSearch") ?? "").contains("searchRefocusOnReturn = nil"))
check("focus is remembered on every navigation change", content.contains(".onChange(of: navigationPath) { _ in\n            // [PERF-261030-01] Remember the search field's focus on the way in.\n            noteSearchFocusForNavigation()"))
check("the search bar no longer focuses itself unconditionally", fab.contains(".onAppear { searchBarAppeared() }")
      && !fab.contains(".onAppear { searchFocused = true }"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
