#!/usr/bin/env swift
// [FIX-261018-18] The home list must not re-diff under a drag and drop.
//
// Crash point Bm8-03xOOcGk0wBOipoAmn (1.16 (4), iPad, iOS 26.6.1): UIKit's
// reorder timer (_reorderingDisplayLinkDidTick -> beginReorderingForItemAtIndexPath:cell:)
// asserted "cell != nil" - the dragged row's original index path no longer
// had a cell because the list had been refreshed mid-drag. HomeListDragGuard
// holds refreshSessionList() back while any collection view has an active
// drag or drop. UIKit cannot run in a script, so these are source pins on the
// shipping code:
//   [1] refreshSessionList() checks the guard before starting a refresh
//   [2] a refresh already reading the store re-checks before it publishes,
//       and publishes sessions and folders together after that check
//   [3] the guard uses only public API, re-runs held work, and has a ceiling
//
// Run: swift HomeListDragGuardTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}

let refresh = source("Views/ContentView/ContentView+SessionRefresh.swift")
let guardSrc = source("Views/ContentView/Sidebar/HomeListDragGuard.swift")
guard let fnStart = refresh.range(of: "    func refreshSessionList() {") else {
    print("❌ refreshSessionList() not found"); exit(1)
}
let fn = String(refresh[fnStart.lowerBound...])

print("▶️  1. before a refresh starts")
let entryCheck = fn.range(of: "if HomeListDragGuard.isDragInFlight() {\n            HomeListDragGuard.runWhenNoDrag(\"home.refreshSessionList\") { refreshSessionList() }\n            return\n        }")
let inFlight = fn.range(of: "guard !sessionRefreshInFlight else {")
check("guard checked at entry", entryCheck != nil)
check("…before the in-flight / cooldown logic", entryCheck != nil && inFlight != nil && entryCheck!.lowerBound < inFlight!.lowerBound)

print("\n▶️  2. before a refresh publishes")
let fetchS = fn.range(of: "let freshSessions = await ChatStore.shared.listSessions()")
let fetchF = fn.range(of: "let freshFolders = await ChatStore.shared.listFolders()")
let recheck = fn.range(of: "if HomeListDragGuard.isDragInFlight() {\n                sessionRefreshInFlight = false")
let publishS = fn.range(of: "sessions = freshSessions")
let publishF = fn.range(of: "folders = freshFolders")
check("both reads happen first", fetchS != nil && fetchF != nil)
check("drag re-checked after the reads", recheck != nil && fetchF != nil && fetchF!.upperBound < recheck!.lowerBound)
check("sessions and folders published only after the re-check",
      recheck != nil && publishS != nil && publishF != nil
          && recheck!.upperBound < publishS!.lowerBound && recheck!.upperBound < publishF!.lowerBound)
check("no direct `sessions = await` left in the refresh", !fn.contains("sessions = await ChatStore.shared.listSessions()"))

print("\n▶️  3. the guard")
check("public API only: hasActiveDrag / hasActiveDrop", guardSrc.contains("cv.hasActiveDrag || cv.hasActiveDrop"))
check("no private UIKit class names", !guardSrc.contains("NSClassFromString") && !guardSrc.contains("method_exchange"))
check("held work runs when the drag ends", guardSrc.contains("for key in work.keys.sorted() { work[key]?() }"))
check("a ceiling so a stuck drag state cannot freeze the list", guardSrc.contains("static let maxDeferral: TimeInterval = 120") && guardSrc.contains("waited < maxDeferral"))

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
