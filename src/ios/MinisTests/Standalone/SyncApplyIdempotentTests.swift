// [T-sync-apply-idempotent] Field logs 2026-10-14: fetchRecentV2 re-pulled
// ~2,000 ProviderModelEntryV3 every 2 minutes. Nearly all of them hit the LWW
// or tombstone guard and wrote nothing, but SyncCore counted every merged
// record as "applied", so each 50-record slice posted
// .cloudSyncDidFetchChanges (and the session list + open conversation
// refreshed). Mergers can now report `.unchanged`; only `.applied` counts.
//
// The SyncMergeOutcome block is cut out of SyncCoreHydrators.swift and run;
// the merger / SyncCore wiring is checked in the shipping sources.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift SyncApplyIdempotentTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}

let hydrators = source("Agent/Sync/V2/SyncCoreHydrators.swift")
let chatHydrators = source("Agent/Sync/V2/ChatStoreSyncHydrators.swift")
let core = source("Agent/Sync/V2/SyncCore.swift")
guard let block = between(hydrators, "// BEGIN SyncMergeOutcome", "// END SyncMergeOutcome") else {
    print("❌ SyncMergeOutcome block not found"); exit(1)
}

let harness = """
import Foundation
\(block)
func out(_ k: String, _ v: Any) { print("R \\(k)=\\(v)") }
// A model entry merger in the shape of mergeProviderModelEntryV3: tombstoned
// or LWW-older rows write nothing.
struct Row { let ts: Double }
var db: [String: Row] = ["m1": Row(ts: 100), "m2": Row(ts: 100)]
let tombstones: Set<String> = ["gone"]
func merge(_ id: String, _ ts: Double) -> SyncMergeOutcome {
    if tombstones.contains(id) { return .unchanged }
    if let local = db[id], local.ts >= ts { return .unchanged }
    db[id] = Row(ts: ts); return .applied
}
// The field case: the same 50 records again, nothing newer.
var slice: [SyncMergeOutcome] = []
for i in 0..<48 { slice.append(merge("m\\(i % 2 + 1)", 100)) }
slice.append(merge("gone", 999)); slice.append(merge("gone", 1))
let t1 = SyncMergeOutcome.tally(slice)
out("replayApplied", t1.applied); out("replayUnchanged", t1.unchanged)
out("replayNotify", SyncMergeOutcome.shouldNotify(applied: t1.applied))
// One genuinely newer entry in the slice.
var slice2 = Array(repeating: SyncMergeOutcome.unchanged, count: 49)
slice2.append(merge("m1", 200))
let t2 = SyncMergeOutcome.tally(slice2)
out("oneNewApplied", t2.applied); out("oneNewNotify", SyncMergeOutcome.shouldNotify(applied: t2.applied))
out("empty", SyncMergeOutcome.shouldNotify(applied: SyncMergeOutcome.tally([]).applied))
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("syncidem_\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let mainFile = tmp.appendingPathComponent("main.swift")
try? harness.write(to: mainFile, atomically: true, encoding: .utf8)
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = ["swift", mainFile.path]
let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
try? p.run()
let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
p.waitUntilExit()
guard p.terminationStatus == 0 else { print("❌ harness failed\n\(output)"); exit(1) }
var r: [String: String] = [:]
for line in output.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}

print("1. A slice that changes nothing")
check("50 replayed / tombstoned entries: applied=0, unchanged=50",
      r["replayApplied"] == "0" && r["replayUnchanged"] == "50")
check("…posts no .cloudSyncDidFetchChanges", r["replayNotify"] == "false")
check("an empty slice posts nothing", r["empty"] == "false")

print("\n2. A slice with one real change")
check("one newer entry among 50: applied=1, notification posted",
      r["oneNewApplied"] == "1" && r["oneNewNotify"] == "true")

print("\n3. SyncCore wiring")
let loop = between(core, "for j in i..<end {", "i = end") ?? ""
check("only .applied counts and feeds the change scope; the rest count as unchanged",
      loop.contains("guard await SyncCoreHydrators.shared.mergeRemote(record) == .applied else {")
      && loop.contains("unchanged += 1")
      && loop.range(of: "unchanged += 1")!.lowerBound < loop.range(of: "applied += 1")!.lowerBound
      && loop.range(of: "applied += 1")!.lowerBound < loop.range(of: "scope.noteApplied")!.lowerBound)
check("the post is gated on applied > 0 via shouldNotify",
      core.contains("if SyncMergeOutcome.shouldNotify(applied: applied) {"))
check("the summary line reports unchanged", core.contains("applied=\\(applied) unchanged=\\(unchanged)"))
check("the cursor-commit callback still runs regardless (batch.onApplied after the post)",
      core.contains("batch.onApplied?()"))

print("\n4. Mergers")
check("plain mergers still count as applied (no behaviour change for other types)",
      hydrators.contains("mergers[recordType] = { record in await m(record); return .applied }"))
check("a type turned off in iCloud settings, or with no merger, is unchanged (nothing written)",
      hydrators.contains("guard UploadPolicy.allowsRecordType(record.id.type) else {\n            return .unchanged")
      && hydrators.contains("guard let m = mergers[record.id.type] else { return .unchanged }"))
let pme = between(chatHydrators, "private static func mergeProviderModelEntryV3(record: PortableRecord) async -> SyncMergeOutcome {", "private static func deleteProviderModelEntryV3") ?? ""
check("ProviderModelEntryV3: DB not open and tombstoned are unchanged, otherwise the upsert's own verdict",
      pme.components(separatedBy: "return .unchanged").count == 3
      && pme.contains("return applied ? .applied : .unchanged"))
check("ProviderModelEntryV3 / SessionFileV2 are registered as reporting mergers",
      chatHydrators.contains("reportingMerger: { record in await mergeProviderModelEntryV3(record: record) }")
      && chatHydrators.contains("reportingMerger: { record in await mergeSessionFile(record: record) }"))
let sf = between(chatHydrators, "private static func mergeSessionFile(record: PortableRecord) async -> SyncMergeOutcome {", "// MARK: - Skill") ?? ""
check("SessionFileV2: missing asset, deleted session, local newer and copy failure are unchanged; a written file is applied",
      sf.components(separatedBy: "return .unchanged").count == 5 && sf.contains("return .applied"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
