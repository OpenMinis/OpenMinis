#!/usr/bin/env swift
// [FIX-261024-07]
//
// After moving to a new phone and restoring a backup, every external mount
// was dead: each resolve failed in a few ms with NSCocoaErrorDomain 257 (no
// permission), the launch pass and every foreground retry tried the same
// resolve again, and nothing told the user the folders had to be picked
// again. A dead bookmark (257, 259) now becomes `.needsReauthorization`: it
// is not retried automatically, Mount External Folders shows it with a
// Re-select Folder button that keeps the entry (id, name, allow-write) and
// replaces only its bookmark, and a red dot marks the settings entry points.
//
// Compiles the shipping MountBookmarkFailure block and checks the wiring.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'MountReauthorization*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let mfm = read("Views/Settings/MountedFoldersManager.swift")
let view = read("Views/Settings/MountedFoldersSettingsView.swift")
let settings = read("Views/Settings/SettingsSheet.swift")
let toolbar = read("Views/ContentView/ContentView+SidebarToolbar.swift")

guard let b = mfm.range(of: "// BEGIN MountBookmarkFailure\n"),
      let e = mfm.range(of: "// END MountBookmarkFailure", range: b.upperBound..<mfm.endIndex) else {
    print("❌ BEGIN/END MountBookmarkFailure block not found in MountedFoldersManager.swift")
    exit(1)
}
let classifier = String(mfm[b.upperBound..<e.lowerBound])

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
func cocoa(_ code: Int) -> Error { NSError(domain: NSCocoaErrorDomain, code: code) }

print("▶️  classification")
check("257 no permission (new device / restored backup) needs re-authorization",
      MountBookmarkFailure.classify(cocoa(257)) == .needsReauthorization)
check("NSFileReadNoPermissionError is 257", NSFileReadNoPermissionError == 257)
check("259 corrupt bookmark data needs re-authorization",
      MountBookmarkFailure.classify(cocoa(259)) == .needsReauthorization)
check("260 file not found stays retryable (iCloud may still be syncing)",
      MountBookmarkFailure.classify(cocoa(260)) == .retryable)
check("256 unknown read error stays retryable", MountBookmarkFailure.classify(cocoa(256)) == .retryable)
check("257 from another domain is not a dead bookmark",
      MountBookmarkFailure.classify(NSError(domain: NSPOSIXErrorDomain, code: 257)) == .retryable)
check("a plain Swift error stays retryable",
      MountBookmarkFailure.classify(URLError(.timedOut)) == .retryable)
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mount-reauth-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (classifier + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swift", main.path]
try! proc.run(); proc.waitUntilExit()

var failures = proc.terminationStatus == 0 ? 0 : 1
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
func body(_ src: String, _ signature: String) -> String {
    guard let s = src.range(of: signature),
          let e = src.range(of: "\n    }\n", range: s.upperBound..<src.endIndex) else { return "" }
    return String(src[s.lowerBound..<e.upperBound])
}
let retryBody = body(mfm, "func retryFailedMounts(reason: String) {")
let reauthBody = body(mfm, "func reauthorize(id: UUID, pickedURL: URL) throws {")
let resolveBody = body(mfm, "private static func resolveAndCommit(entry: MountedFolderEntry) async {")
let lateBody = body(mfm, "fileprivate func commitLate(")

print("\n▶️  manager wiring (source guards)")
check("retry skips mounts that need re-authorization",
      retryBody.contains("activationStates[$0.id]?.needsReauthorization != true"))
check("…and keeps its launch-pass, ledger and rate-limit gates",
      retryBody.contains("guard didCompleteActivationPass, activationPass == nil, retryPass == nil else { return }")
      && retryBody.contains("!resolveLedger.isInFlight($0.id)")
      && retryBody.contains("retryPolicy.allowsRetry($0.id, now: now)"))
check("an on-time resolve failure is classified", resolveBody.contains("manager.recordResolveFailure(entry.id, error: error)"))
check("a timeout is still a retryable .failed", resolveBody.contains("case .timedOut:\n                let msg = \"resolve timed out")
      && resolveBody.contains("manager.activationStates[entry.id] = .failed(msg)"))
check("a late failure is classified, only while the mount is inactive",
      lateBody.contains("if activeURLs[entry.id] == nil, entries.contains(where: { $0.id == entry.id }) {\n                recordResolveFailure(entry.id, error: error)"))
check("reauthorize exists", !reauthBody.isEmpty)
check("…keeps the entry: replaces only its bookmark, mints no new id or name",
      reauthBody.contains("entries[idx].bookmark = bookmark")
      && !reauthBody.contains("UUID()") && !reauthBody.contains(".name =") && !reauthBody.contains("userAllowWrite ="))
check("…activates, re-probes writability, restores the link and the guest mount",
      reauthBody.contains("activate(entry: entries[idx])") && reauthBody.contains("refreshWritability(id: id)")
      && reauthBody.contains("AIChatViewModel.refreshMountedFolderSymlinks()") && reauthBody.contains("pushExternalMountSnapshot()"))
check("…refuses while the list is unreadable (before first unlock)",
      reauthBody.contains("guard !waitingForProtectedData else { throw AddError.waitingForUnlock }"))
check("the pass summary names the state", mfm.contains("case needsReauthorization = \"needs re-authorization\""))

print("\n▶️  UI wiring (source guards)")
check("rows that need it show the label and a Re-select Folder button",
      view.contains("AppLocalized(\"Needs re-authorization\")") && view.contains("AppLocalized(\"Re-select Folder\")")
      && view.contains("reauthorizing = entry"))
check("the picked folder goes to reauthorize", view.contains("try model.reauthorize(id: target.id, pickedURL: url)"))
check("the page explains it with a banner", view.contains("ReauthorizationBanner(count:"))
check("the page refreshes when the set changes", view.contains("publisher(for: MountedFoldersManager.reauthorizationChanged)"))
check("red dot on the Mount External Folders row", settings.contains("MountReauthorizationDot()"))
check("red dot on the sidebar settings button", toolbar.contains("MountReauthorizationDot()"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
