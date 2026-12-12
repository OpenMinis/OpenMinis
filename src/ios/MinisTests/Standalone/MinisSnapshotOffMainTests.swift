#!/usr/bin/env swift
// [GH #460, FIX-261022-05] The /var/minis snapshot around shell_execute must
// not run on the main thread and must not touch mounts the command does not
// name.
//
// MetricKit 0x8BADF00D reports from 1.16 (1) and 1.16 (8) (iPhone17,1,
// iOS 27.0.1): the main thread was in AIChatViewModel.snapshotMinisFiles(),
// called before and after every shell command, blocked in a stat that
// followed a /var/minis/mounts/<name> link onto a slow SMB / iCloud folder.
// The mount needs a live server, so these are source pins on the shipping
// code:
//   [1] the snapshot runs on a worker, bounded by a budget the caller races
//   [2] the local walk uses prefetched keys, skips /var/minis/mounts and does
//       not resolve symlinks per file
//   [3] only the mounts the command names are scanned, and the snapshot
//       after the command reuses the scopes resolved before it
//   [4] an unfinished scope is left out of the diff and the model is told
//
// Run: swift MinisSnapshotOffMainTests.swift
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
func slice(_ src: String, from: String, to: String) -> String {
    guard let a = src.range(of: from), let b = src.range(of: to, range: a.upperBound..<src.endIndex) else { return "" }
    return String(src[a.lowerBound..<b.lowerBound])
}

let files = source("Agent/Chat/AIChatViewModel+FileTools.swift")
let tools = source("Agent/Chat/AIChatViewModel+ConcurrentTools.swift")
let take = slice(files, from: "nonisolated static func takeMinisSnapshot(", to: "/// Worker side of `takeMinisSnapshot`")
let scan = slice(files, from: "nonisolated private static func scanMinisSnapshot(", to: "/// Resolve a minis:// URL string")
let scopes = slice(files, from: "nonisolated static func mountScanScopes(", to: "/// [GH #460] Snapshot the local /var/minis tree")
let shell = slice(tools, from: "case \"shell_execute\":", to: "case \"file_read\":")
guard !take.isEmpty, !scan.isEmpty, !scopes.isEmpty, !shell.isEmpty else {
    print("❌ snapshot code not found"); exit(1)
}

print("▶️  1. off the main thread, bounded")
check("the old main-actor snapshotMinisFiles() is gone", !files.contains("func snapshotMinisFiles()") && !tools.contains("snapshotMinisFiles("))
check("takeMinisSnapshot is nonisolated", files.contains("nonisolated static func takeMinisSnapshot("))
check("the scan runs on a global queue", take.contains("DispatchQueue.global(qos: .userInitiated).async {"))
check("a timer finishes the wait after the budget", take.contains("asyncAfter(deadline: .now() + minisSnapshotBudget)"))
check("the budget is 10 s", files.contains("static let minisSnapshotBudget: TimeInterval = 10"))
check("only the first finish() answers", files.contains("guard let cont = continuation else { lock.unlock(); return }"))
check("shell_execute awaits both snapshots", shell.components(separatedBy: "await Self.takeMinisSnapshot(").count == 3)

print("\n▶️  2. local walk")
check("prefetches isDirectory / isSymbolicLink / modification date",
      scan.contains("[.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]"))
check("skips /var/minis/mounts", scan.contains("if skipMounts, rel == \"/mounts\" { enumerator.skipDescendants(); continue }"))
check("no per-file resolvingSymlinksInPath", !slice(scan, from: "while let obj = enumerator.nextObject()", to: "state.add(found)").contains("resolvingSymlinksInPath"))
check("symlinks inside a mount are not followed", scan.contains("guard skipMounts else { continue }"))
check("stops at the deadline", scan.contains("if Date() >= deadline { complete = false; break }"))
check("relative paths strip the root's real path (/var → /private/var)",
      scan.contains("var rootPaths = [root.resolvingSymlinksInPath().path, root.path]")
      && scan.contains("if let real = realpath(root.path, nil) {"))

print("\n▶️  3. mounts")
check("scopes come from the command text", shell.contains("Self.mountScanScopes(command: command, hostBase: $0)"))
check("the mounts dir is read by name only", scopes.contains("contentsOfDirectory(atPath: mountsHost.path)"))
check("a name must end at a separator", scopes.contains("u == \"/\" || stops.contains(u)"))
check("'..' in a named path is refused", scopes.contains("guard !parts.contains(\"..\") else { continue }"))
check("the pre-command snapshot resolves the scopes", shell.contains("scopes: snapScopes, resolveScopes: true"))
check("the post-command snapshot reuses them", shell.contains("preSnapshot.mountScopes.filter") && shell.contains("scopes: postScopes, resolveScopes: false"))
check("no meta.db rows for mount files", shell.contains("for (path, _) in newOrModified where !path.hasPrefix(mountsPrefix) {"))

print("\n▶️  4. an unfinished scan")
check("unfinished scopes are left out of the diff", shell.contains("guard !unsure else { return false }"))
check("the model is told the list may be short", shell.contains("did not finish within"))

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
