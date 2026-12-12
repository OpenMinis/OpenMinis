#!/usr/bin/env swift
// [FIX-261107-11] (INV-261107-04) A test phone turned iCloud sync on and its
// one-time memory backfill pushed its own SOUL.md / GLOBAL.md, edited days
// earlier while sync was off. Last-writer-wins by file mtime let them replace
// the customized Soul ("Pikachu") and GLOBAL.md the user's main device had
// kept for weeks.
//
//   [1] the one-time backfill leaves SOUL.md / GLOBAL.md out (daily logs stay
//       in); the Memory screen's Force iCloud Sync still sends everything
//   [2] a serverRecordChanged conflict on SoulV2 / MemoryGlobalV2 does not
//       re-send our copy when the server's updatedAt is newer
//   [3] before iCloud replaces a customized SOUL.md or GLOBAL.md with
//       different text, the local copy is saved to
//       Library/MinisChat/MemoryOverwriteBackups (newest 10 per file)
//
// Compiles the shipping SingletonConflictRule and MemoryOverwriteBackup
// sections and checks them, then pins the wiring in the source.
//
// Run: swift MemorySingletonSyncTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ begin: String, _ end: String) -> String? {
    guard let b = s.range(of: begin), let e = s.range(of: end, range: b.upperBound..<s.endIndex) else { return nil }
    return String(s[b.upperBound..<e.lowerBound])
}

let transport = source("Agent/Sync/V2/ICloudSharedZoneTransport.swift")
let scanner = source("Agent/Sync/SyncDirtyScanner.swift")
guard let rule = between(transport, "// BEGIN SingletonConflictRule\n", "// END SingletonConflictRule"),
      let backup = between(scanner, "// BEGIN MemoryOverwriteBackup\n", "// END MemoryOverwriteBackup") else {
    print("❌ shipping sections not found"); exit(1)
}

let tests = #"""
var failures = 0
func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !ok { failures += 1 }
}
let t0 = Date(timeIntervalSince1970: 1_793_900_000)
print("▶️  [2] conflict: who is re-sent")
check("SoulV2, server newer: not re-sent", R.serverWinsSingletonConflict(type: "SoulV2", local: t0, server: t0.addingTimeInterval(60)))
check("MemoryGlobalV2, server newer: not re-sent", R.serverWinsSingletonConflict(type: "MemoryGlobalV2", local: t0, server: t0.addingTimeInterval(1)))
check("SoulV2, ours newer: re-sent (a real later edit wins)", !R.serverWinsSingletonConflict(type: "SoulV2", local: t0.addingTimeInterval(60), server: t0))
check("equal dates: re-sent (the same edit)", !R.serverWinsSingletonConflict(type: "SoulV2", local: t0, server: t0))
check("a missing date on either side keeps the old behaviour",
      !R.serverWinsSingletonConflict(type: "SoulV2", local: nil, server: t0) && !R.serverWinsSingletonConflict(type: "SoulV2", local: t0, server: nil))
for type in ["MemoryDailyV2", "SessionV2", "MessageV2", "ProviderInstanceV3"] {
    check("\(type) is untouched (re-sent as before)", !R.serverWinsSingletonConflict(type: type, local: t0, server: t0.addingTimeInterval(60)))
}

print("\n▶️  [3] backup names and pruning")
var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
let name = MemoryOverwriteBackup.fileName(stem: "SOUL", at: t0)
check("timestamped name", name.hasPrefix("SOUL-") && name.hasSuffix(".md") && name.count == "SOUL-20261106-123320.md".count, name)
let names = (1...13).map { String(format: "SOUL-202611%02d-120000.md", $0) } + ["GLOBAL-20261101-120000.md", "notes.txt"]
let prune = MemoryOverwriteBackup.namesToPrune(names, stem: "SOUL")
check("13 SOUL backups: the 3 oldest go", prune == ["SOUL-20261101-120000.md", "SOUL-20261102-120000.md", "SOUL-20261103-120000.md"], "\(prune)")
check("other stems and files are never pruned", !prune.contains { !$0.hasPrefix("SOUL-") })
check("10 or fewer: nothing goes", MemoryOverwriteBackup.namesToPrune(Array(names.prefix(10)), stem: "SOUL").isEmpty)
check("keeps 10", MemoryOverwriteBackup.keep == 10)
exit(failures == 0 ? 0 : 1)
"""#

let stub = """
import Foundation
struct AppLogger { init(category: String) {}; func info(_ m: String) {}; func warning(_ m: String) {} }
enum R {
\(rule)
}
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("memsingleton-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (stub + "\n" + backup + "\n" + tests).write(to: main, atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swift", main.path]
try! proc.run(); proc.waitUntilExit()
if proc.terminationStatus != 0 { failures += 1 }

print("\n▶️  wiring")
let force = source("Agent/Sync/V2/ForceSyncHelper.swift")
check("[1] the one-time backfill leaves the singletons out",
      force.contains("static let backfillSkippedTypes: Set<String> = [\"SoulV2\", \"MemoryGlobalV2\"]")
      && force.contains("let result = await markMemoryFiles(includeSingletons: false)")
      && force.contains(".filter { includeSingletons || !backfillSkippedTypes.contains($0.type) }"))
check("[1] Force iCloud Sync (markMemoryFiles default) still sends everything",
      force.contains("static func markMemoryFiles(includeSingletons: Bool = true)"))
check("[2] the conflict branch skips the re-send when the server wins",
      transport.contains("if Self.serverWinsSingletonConflict(type: failed.record.recordType,\n                                                    local: failed.record[\"updatedAt\"] as? Date,\n                                                    server: server[\"updatedAt\"] as? Date) {")
      && transport.contains("not re-sending ours\")\n                    continue\n                }\n                // Re-queue with the fresh etag."))
let soul = source("Agent/Session/SoulStore.swift")
if let apply = between(soul, "static func applyRemoteContent(", "NotificationCenter.default.post(name: .soulMdChanged") {
    let b = apply.range(of: "MemoryOverwriteBackup.save(stem: \"SOUL\", content: wire)")
    let w = apply.range(of: "try Data(textToWrite.utf8).write(to: url, options: .atomic)")
    check("[3] SOUL.md: a customized copy is saved before the write", b != nil && w != nil && b!.lowerBound < w!.lowerBound
          && apply.contains("if wire != defaultContent { MemoryOverwriteBackup.save"))
    let skips = ["skipped - local file is newer", "skipped - same content as the local file", "skipped - remote is the default seed"]
    check("[3] SOUL.md: no backup on the skip paths (they return before it)",
          skips.allSatisfy { apply.range(of: $0).map { $0.lowerBound < b!.lowerBound } ?? false })
} else { check("applyRemoteContent found", false) }
let hyd = source("Agent/Sync/V2/ChatStoreSyncHydrators.swift")
if let merge = between(hyd, "private static func mergeMemoryGlobal(", "logger.error(\"[SyncCore] mergeMemoryGlobal write failed") {
    let eq = merge.range(of: "localText == text {")
    let newer = merge.range(of: "mergeMemoryGlobal: local is newer, skipping")
    let b = merge.range(of: "MemoryOverwriteBackup.save(stem: \"GLOBAL\", content: localText)")
    let w = merge.range(of: "try text.write(to: url, atomically: true, encoding: .utf8)")
    check("[3] GLOBAL.md: saved after the equal / newer skips, before the write",
          eq != nil && newer != nil && b != nil && w != nil
          && eq!.lowerBound < b!.lowerBound && newer!.lowerBound < b!.lowerBound && b!.lowerBound < w!.lowerBound)
} else { check("mergeMemoryGlobal found", false) }
check("[3] backups live in the app Library, not the synced memory folder",
      scanner.contains(".appendingPathComponent(\"MemoryOverwriteBackups\", isDirectory: true)")
      && scanner.contains("FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
