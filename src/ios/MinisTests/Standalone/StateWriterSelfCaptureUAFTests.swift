// [INV-261022-05] Guards for two 1.16(8) crashes on iOS 16.6 (iPhone14,2,
// 2026-10-22 11:33:44 and 11:51:38): SIGBUS on the main thread while SwiftUI
// released a closure context holding a whole view copy, faulting on a @State
// box that was already freed. Symbolicated against the 16.6 (20G75) SwiftUI:
//   - `destroy for SubscriptionView` -> `destroy for ModifiedContent` -> a
//     context with an AIChatView copy, dead at `_keepAwakeThisChat` (the only
//     writer is the Always On `.onReceive`);
//   - `assignWithTake for ForEach` (sidebar update) -> a context with a
//     ContentView copy, dead at `_searchFolderPages` (writers: the search task
//     and the folder "Show N more" row).
// Same stale-copy UAF family as AlertSelfCaptureUAFTests / CrashBatch0924Tests.
//
//   [1] AIChatView: the Always On .onReceive pair and the file importer
//   [2] ContentView: folderShowMoreRow and the search task
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift StateWriterSelfCaptureUAFTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func slice(_ s: String, from a: String, to b: String) -> String {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return "" }
    return String(s[r0.lowerBound..<r1.upperBound])
}

print("[1] AIChatView")
let chat = source("Views/Chat/AIChatView/AIChatView.swift")
check("keepAwake writer captures the projected Binding",
      chat.contains("$visibleEffective.removeDuplicates()) { [keepAwake = $keepAwakeThisChat] in"))
check("screenSaverNow writer captures the projected Binding",
      chat.contains("$visibleScreenSaverNow.removeDuplicates()) { [screenSaverNow = $screenSaverNowThisChat] in"))
check("no bare state write left in those .onReceive",
      !chat.contains("{ keepAwakeThisChat = $0 }") && !chat.contains("{ screenSaverNowThisChat = $0 }"))
let importer = slice(chat, from: ".fileImporter(\n            isPresented: $showDocumentPicker", to: "switch result {")
check("file importer found", !importer.isEmpty)
check("file importer completion captures [vm]", importer.contains(") { [vm] result in"))

print("[2] ContentView")
let list = source("Views/ContentView/ContentView+SessionList.swift")
let more = slice(list, from: "private func folderShowMoreRow(", to: "} label: {")
check("folderShowMoreRow found", !more.isEmpty)
check("Show more action captures Bindings only",
      more.contains("Button { [searchFolderPages = $searchFolderPages, folderPages = $folderPages, searchResultsActive] in"))
check("Show more writes through the Bindings",
      more.contains("searchFolderPages.wrappedValue[fid]") && more.contains("folderPages.wrappedValue[fid]"))

let search = source("Views/ContentView/ContentView+Search.swift")
let task = slice(search, from: "searchTask = Task {", to: "searchMatchSnippets.wrappedValue = snippets")
check("search task found", !task.isEmpty)
check("search task has a capture list", task.hasPrefix("searchTask = Task { [folders = $folders"))
for name in ["searchMatchedFolderIds", "searchFolderPages", "searchCollapsedFolderIds", "searchMatchedIds"] {
    check("search task writes \(name) through its Binding", task.contains("\(name).wrappedValue ="))
}
check("search task reads folders / sessions through Bindings",
      task.contains("folders.wrappedValue.filter") && task.contains("sessions.wrappedValue.filter"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
