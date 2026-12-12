#!/usr/bin/env swift
// [FIX-261104-24] Editing a saved backup server, and the Restore tab after
// adding one.
//
// Field report 2026-11-03: saving "Edit Connection" on a working WebDAV
// destination failed with
//     Couldn't connect with these settings, so they weren't saved.
//     didn't find section in config file ("Server__r1")
// while deleting the server and adding it again worked. Reproduced on vphone
// against a local `rclone serve webdav`, with no field changed at all.
//
// Root cause: `RcloneRemoteStore.update` bumps the remote's `revision`, so the
// edited fs is registered in rclone under a NEW section name
// (`<name>__r<N>`), and it only STARTS that registration on a detached task
// (`syncToRclone()`). The editor listed the server straight away, before the
// section existed. Every other server screen already awaited
// `syncToRcloneAndWait()` (T-restore-list-sync-race); the editor was missed.
//
// Second report, same message: right after adding a server, the Restore tab
// was empty until the user left the screen and came back. Backup and Restore
// live side by side in a ZStack in `BackupAndRestoreView`, so the Restore
// view's `onAppear` ran once, when the screen opened, and never saw a server
// added on the Backup tab afterwards.
//
// Run: swift BackupConnectionEditSyncTests.swift
//
// Convention: a bare `swift` script (the app cannot link for the simulator).
// These are wiring facts in SwiftUI views, so the shipping sources are re-read;
// a rewrite fails here instead of silently passing a stale copy.
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) — expected true, got false")
    if !cond { failures += 1 }
}

func source(_ rel: String) -> String {
    let here = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: here.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
/// Strip `//` comment lines, so a comment that quotes code never counts as code.
func codeOnly(_ src: String) -> String {
    src.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}
/// The text between two markers (exclusive), or "" when either is missing.
func between(_ s: String, _ start: String, _ end: String) -> String {
    guard let a = s.range(of: start),
          let b = s.range(of: end, range: a.upperBound..<s.endIndex) else { return "" }
    return String(s[a.upperBound..<b.lowerBound])
}

let detailRaw  = source("Views/Settings/BackupDestinationDetailView.swift")
let restoreRaw = source("Views/Settings/BackupRestoreView.swift")
let tabsRaw    = source("Views/Settings/BackupAndRestoreView.swift")
let storeRaw   = source("Agent/Backup/Remote/RcloneRemoteStore.swift")
guard !detailRaw.isEmpty, !restoreRaw.isEmpty, !tabsRaw.isEmpty, !storeRaw.isEmpty else {
    print("  ⏭  sources not readable from \(#filePath)")
    exit(0)
}
let detail = codeOnly(detailRaw)
let restore = codeOnly(restoreRaw)
let tabs = codeOnly(tabsRaw)
let store = codeOnly(storeRaw)

print("▶️  1. the premise: an edit moves the remote to a new rclone section, written asynchronously")
do {
    check("configName carries the revision",
          store.contains("revision == 0 ? name : \"\\(name)__r\\(revision)\""))
    let update = between(store, "static func update(name: String", "static func setEnabled")
    check("update bumps the revision when params or secret change",
          update.contains("all[i].revision += 1"))
    check("update only starts the rclone write (fire-and-forget)",
          update.contains("syncToRclone()") && !update.contains("syncToRcloneAndWait"))
}

print("▶️  2. the connection editor waits for that write before listing")
do {
    let save = between(detail, "private func save() async {", "private func keyboardType")
    check("save() found", !save.isEmpty)
    guard let upd = save.range(of: "RcloneRemoteStore.update("),
          let wait = save.range(of: "await RcloneRemoteStore.syncToRcloneAndWait()"),
          let list = save.range(of: "\"operations/list\"") else {
        check("update, wait and list are all present in save()", false)
        exit(1)
    }
    check("the wait comes after the update", upd.upperBound <= wait.lowerBound)
    check("…and before the first rclone call that needs the new section",
          wait.upperBound <= list.lowerBound)
}

print("▶️  3. a failed edit rolls back fields the user newly filled in")
do {
    let save = between(detail, "private func save() async {", "private func keyboardType")
    // `update` merges params and removes a key only when sent as "". Rolling
    // back with `previousParams` alone would keep a field that was blank
    // before the edit (e.g. a username typed in for the first time).
    check("keys absent before the edit are sent as \"\" on rollback",
          save.contains("for key in values.keys where previousParams[key] == nil { rollback[key] = \"\" }"))
    check("the rollback sends that merged map",
          save.contains("RcloneRemoteStore.update(name: remote.name, newParams: rollback)"))
}

print("▶️  4. after an edit the detail screen uses the edited remote")
do {
    check("Test Connection tests the current remote, not the one the screen opened with",
          detail.contains("Task { await test(current) }") && !detail.contains("Task { await test(r) }"))
    check("the stored-backups list is re-read through the saved connection",
          detail.contains("if let updated { Task { await loadPackages(updated) } }"))
}

print("▶️  5. the Restore tab refreshes its servers when it becomes visible")
do {
    check("Restore declares isVisible", restore.contains("var isVisible = true"))
    check("…and re-reads the remotes when it turns visible",
          restore.contains(".onChange(of: isVisible) { visible in")
          && restore.contains("if visible { remotes = RcloneRemoteStore.remotes }"))
    check("the tab host passes whether Restore is the selected tab",
          tabs.contains("isVisible: tab == .restore)"))
    check("both tabs still live in one ZStack (the reason onAppear is not enough)",
          tabs.contains("ZStack {") && tabs.contains("BackupSettingsView(embedded: true)"))
}

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)") }
exit(failures == 0 ? 0 : 1)
