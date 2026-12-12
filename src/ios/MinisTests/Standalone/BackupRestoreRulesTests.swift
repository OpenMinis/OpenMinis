#!/usr/bin/env swift
// [FIX-261106-05] What a restore keeps (Shared/Platform/BackupRestoreRules.swift):
//   - MCP servers merge by id: the backup's definition wins for the same id,
//     servers only on this device stay, other top-level keys stay;
//   - a local file (memory / Soul / chat, shared and skill files) changed here
//     after the backup was taken is kept, identical files are not "kept",
//     unknown times keep the local file;
//   - running chats are counted apart from "Already up to date";
// plus source guards for the wiring a unit test cannot see.
//
// Run: swift BackupRestoreRulesTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String { (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? "" }
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let main = #"""
import Foundation
typealias R = BackupRestoreRules
func r(_ name: String, _ ok: Bool, _ why: @autoclosure () -> String = "") { print("R \(name)=\(ok ? "ok" : why())") }

// MCP merge.
let local: [String: Any] = ["mcpServers": ["onlyHere": ["url": "a"], "both": ["url": "old"], "same": ["url": "s"]],
                            "localKey": 1]
let backup: [String: Any] = ["mcpServers": ["both": ["url": "new"], "fromBackup": ["command": "x"], "same": ["url": "s"]],
                             "backupKey": 2]
let m = R.mergedMCPServers(local: local, backup: backup)
let servers = m.merged["mcpServers"] as! [String: [String: String]]
r("mcp_local_only_kept", servers["onlyHere"]?["url"] == "a")
r("mcp_same_id_backup_wins", servers["both"]?["url"] == "new")
r("mcp_backup_only_added", servers["fromBackup"]?["command"] == "x")
r("mcp_counts", m.added == 1 && m.updated == 1, "added=\(m.added) updated=\(m.updated)")
r("mcp_other_keys", (m.merged["localKey"] as? Int) == 1 && (m.merged["backupKey"] as? Int) == 2)
let fresh = R.mergedMCPServers(local: nil, backup: backup)
r("mcp_no_local_file", (fresh.merged["mcpServers"] as! [String: Any]).count == 3 && fresh.added == 3)

// Newer-local rule.
let t = Date(timeIntervalSince1970: 1_800_000_000)
r("local_newer_kept", R.keepsLocal(localModified: t.addingTimeInterval(60), backupCreatedAt: t))
r("local_older_replaced", !R.keepsLocal(localModified: t.addingTimeInterval(-60), backupCreatedAt: t))
r("within_slack_replaced", !R.keepsLocal(localModified: t.addingTimeInterval(1), backupCreatedAt: t))
r("no_backup_time_keeps_local", R.keepsLocal(localModified: t, backupCreatedAt: nil))
r("no_local_time_keeps_local", R.keepsLocal(localModified: nil, backupCreatedAt: t))

// Policy on real files.
let fm = FileManager.default
let dir = fm.temporaryDirectory.appendingPathComponent("restore-rules-\(UUID().uuidString)")
try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? fm.removeItem(at: dir) }
func file(_ name: String, _ text: String, mtime: Date) -> URL {
    let u = dir.appendingPathComponent(name)
    try! text.write(to: u, atomically: true, encoding: .utf8)
    try! fm.setAttributes([.modificationDate: mtime], ofItemAtPath: u.path)
    return u
}
let backupCopy = file("pkg-GLOBAL.md", "old memory", mtime: t)
let policy = BackupLocalNewerPolicy(backupCreatedAt: t)
let edited = file("GLOBAL.md", "memory edited after the backup", mtime: t.addingTimeInterval(3600))
r("policy_keeps_newer_local", policy.keeps(existing: edited, incoming: backupCopy) && policy.kept == 1)
let stale = file("2026-01-01.md", "stale daily", mtime: t.addingTimeInterval(-3600))
r("policy_replaces_older_local", !policy.keeps(existing: stale, incoming: backupCopy) && policy.kept == 1)
let same = file("SOUL.md", "old memory", mtime: t.addingTimeInterval(3600))
r("policy_identical_not_counted", !policy.keeps(existing: same, incoming: backupCopy) && policy.kept == 1)
r("policy_missing_local_written", !policy.keeps(existing: dir.appendingPathComponent("absent.md"), incoming: backupCopy))
let noTime = BackupLocalNewerPolicy(backupCreatedAt: nil)
r("policy_no_backup_time_keeps", noTime.keeps(existing: stale, incoming: backupCopy) && noTime.kept == 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("restore-rules-bin-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
var paths: [String] = []
for (n, t) in [("main.swift", main), ("a.swift", source("Shared/Platform/BackupRestoreRules.swift"))] {
    let u = tmp.appendingPathComponent(n); try! t.write(to: u, atomically: true, encoding: .utf8); paths.append(u.path)
}
let bin = tmp.appendingPathComponent("bin").path
let (cc, cout) = run("/usr/bin/xcrun", ["swiftc"] + paths + ["-o", bin])
check("BackupRestoreRules compiles alone", cc == 0, String(cout.prefix(3000)))
let (rc, out) = run(bin, [])
check("run exits 0", rc == 0, String(out.prefix(2000)))
let lines = out.split(separator: "\n").filter { $0.hasPrefix("R ") }
check("checks ran", lines.count >= 16, "\(lines.count)")
for l in lines {
    let kv = l.dropFirst(2).split(separator: "=", maxSplits: 1)
    check(String(kv[0]), kv.count == 2 && kv[1] == "ok", kv.count == 2 ? String(kv[1]) : "")
}

print("\n[guards]")
let importer = source("Agent/Backup/BackupImporter+Categories.swift")
let core = source("Agent/Backup/BackupImporter.swift")
let view = source("Views/Settings/BackupRestoreView.swift")
func between(_ s: String, _ a: String, _ b: String) -> String {
    guard let r1 = s.range(of: a), let r2 = s.range(of: b, range: r1.upperBound..<s.endIndex) else { return "" }
    return String(s[r1.upperBound..<r2.lowerBound])
}
let mcp = between(importer, "func importMCPServers(", "// MARK: - Environment variables")
check("MCP restore merges, never replaces the file",
      mcp.contains("BackupRestoreRules.mergedMCPServers") && !mcp.contains("removeItem(at: dst)") && !mcp.contains("copyItem(at: src, to: dst)"))
let mem = between(importer, "func importMemory(", "// MARK: - Providers")
check("memory restore keeps newer local files", mem.contains("policy.keeps(existing: to, incoming: from)") && mem.contains("report.keptNewerLocal += 1"))
let tree = between(importer, "func restoreFileTree(", "return (written, bytes, missingBlobs, rejected, directories)")
check("file trees keep newer local files", tree.contains("localNewer.keeps(existing: dest, incoming: blob)"))
check("chats, shared files and skills pass the policy",
      importer.components(separatedBy: "localNewer: options.localNewer,").count - 1 >= 1
      && importer.components(separatedBy: "category: .sharedFiles, localNewer: localNewer").count == 2
      && importer.components(separatedBy: "category: .skills, localNewer: localNewer").count == 2)
check("ordinary restore sets the policy, handoff (unpackedRoot) does not",
      core.contains("if options.unpackedRoot == nil {\n            options.localNewer = BackupLocalNewerPolicy(backupCreatedAt: manifest.createdAt)"))
check("running chats counted apart", importer.contains("report.skippedRunning += 1"))
check("unused sessionsRunning error removed", !core.contains("sessionsRunning"))
check("restore page shows both new counts",
      view.contains("LabeledContent(\"Kept, newer on this device\"") && view.contains("LabeledContent(\"Skipped, chat was running\""))

if failures == 0 { print("🎉 all checks passed") } else { print("❌ \(failures) FAILED"); exit(1) }
