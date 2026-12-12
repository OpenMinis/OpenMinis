#!/usr/bin/env swift
// [FIX-261107-02] (INV-261107-01 RC3) Memory file change detection survives a
// relaunch, covers SOUL.md / GLOBAL.md / every daily log, and shell writes
// are marked dirty through the fakefs tracker.
//
// Before: SyncDirtyScanner kept its mtimes in memory only, and the first scan
// of every run just recorded a baseline - a change made while the app was not
// running (or just before it was killed) was never pushed. SOUL.md was not
// scanned, daily logs older than 30 days were skipped, and the iSH change
// tracker dropped every /var/minis/memory event.
//
// Compiles the shipping MemoryFileSyncRules and FakefsMemoryPathCheck.paths
// blocks; the restart is simulated with the persisted baseline the scanner
// reads.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'MemoryScanBaseline*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let scanner = read("Agent/Sync/SyncDirtyScanner.swift")
let tracker = read("Agent/Sync/V2/SessionFileChangeTracker.swift")
let hydrators = read("Agent/Sync/V2/ChatStoreSyncHydrators.swift")
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
func block(_ src: String, _ name: String) -> String? {
    guard let b = src.range(of: "// BEGIN \(name)\n"),
          let e = src.range(of: "// END \(name)", range: b.upperBound..<src.endIndex) else { return nil }
    return String(src[b.upperBound..<e.lowerBound])
}
guard let rules = block(scanner, "MemoryFileSyncRules"), let paths = block(tracker, "FakefsMemoryPathCheck.paths") else {
    print("❌ blocks not found"); exit(1)
}

let harness = #"""
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
typealias R = MemoryFileSyncRules

print("▶️  1. which files sync")
check("GLOBAL.md → MemoryGlobalV2", R.record(forFileName: "GLOBAL.md") == .init(type: "MemoryGlobalV2", id: "memory-global"))
check("SOUL.md → SoulV2 (was not scanned)", R.record(forFileName: "SOUL.md") == .init(type: "SoulV2", id: "soul"))
check("2026-11-06.md → MemoryDailyV2", R.record(forFileName: "2026-11-06.md") == .init(type: "MemoryDailyV2", id: "2026-11-06"))
check("a year-old daily log too (no 30-day window)", R.record(forFileName: "2025-07-08.md")?.id == "2025-07-08")
for bad in ["notes.md", "2026-13-01.md", "2026-11-6.md", "SOUL.icon.png", "2026-11-06.txt", "GLOBAL.md.bak", "２０２６-11-06.md"] {
    check("\(bad) → not synced", R.record(forFileName: bad) == nil)
}

print("▶️  2. first scan after a restart (persisted baseline)")
let t0 = Date(timeIntervalSince1970: 1_800_000_000)
// Run 1 recorded these; the app was killed; files changed before run 2.
let persisted: [String: Date] = ["2026-11-06.md": t0, "GLOBAL.md": t0, "SOUL.md": t0]
check("edited while the app was not running → dirty (was: baseline only)",
      R.scanDecision(modDate: t0.addingTimeInterval(60), known: persisted["2026-11-06.md"], baselineExisted: true) == .markDirty)
check("new file since the last run → dirty",
      R.scanDecision(modDate: t0, known: persisted["2026-11-07.md"], baselineExisted: true) == .markDirty)
check("untouched → nothing", R.scanDecision(modDate: t0, known: persisted["GLOBAL.md"], baselineExisted: true) == .unchanged)
check("backdated by an inbound apply → tracked, not pushed",
      R.scanDecision(modDate: t0.addingTimeInterval(-60), known: persisted["SOUL.md"], baselineExisted: true) == .track)
check("very first run with persistence: unknown files only recorded (the backfill pushes them)",
      R.scanDecision(modDate: t0, known: nil, baselineExisted: false) == .track)

print("▶️  2a. a persisted mtime read back is the same mtime (FIX-261107-04)")
do {
    // A file mtime with sub-microsecond digits, through the 1970-based Double
    // the baseline stores, comes back tens of nanoseconds off.
    let fileMtime = Date(timeIntervalSinceReferenceDate: 815_738_048.123456789)
    let readBack = Date(timeIntervalSince1970: fileMtime.timeIntervalSince1970)
    var inexact = 0
    for i in 0..<500 {
        let m = Date(timeIntervalSinceReferenceDate: 815_000_000 + Double(i) * 0.123456789)
        if Date(timeIntervalSince1970: m.timeIntervalSince1970) != m { inexact += 1 }
    }
    check("the stored form is not bit-exact for many mtimes (the trap): \(inexact)/500", inexact > 0)
    check("rounding difference → unchanged, not dirty",
          R.scanDecision(modDate: fileMtime, known: readBack, baselineExisted: true) == .unchanged)
    check("1 µs off → unchanged", R.scanDecision(modDate: t0.addingTimeInterval(0.000001), known: t0, baselineExisted: true) == .unchanged)
    check("2 ms later → dirty", R.scanDecision(modDate: t0.addingTimeInterval(0.002), known: t0, baselineExisted: true) == .markDirty)
    var stuck = 0
    for i in 0..<500 {
        let m = Date(timeIntervalSinceReferenceDate: 815_000_000 + Double(i) * 0.123456789)
        if R.scanDecision(modDate: m, known: Date(timeIntervalSince1970: m.timeIntervalSince1970), baselineExisted: true) != .unchanged { stuck += 1 }
    }
    check("500 random mtimes through the stored form: none reads as an edit", stuck == 0)
}

print("▶️  2b. inbound writes are not echoed (FIX-261107-04)")
do {
    // The scanner's persisted baseline after a first run.
    var baseline: [String: Date]? = R.mergedBaseline(nil, ["GLOBAL.md": t0], create: true)
    check("first scan creates the baseline", baseline == ["GLOBAL.md": t0])
    check("an inbound record writes nothing while no baseline exists",
          R.mergedBaseline(nil, ["2026-05-20.md": t0], create: false) == nil)
    check("removal through a nil change", R.mergedBaseline(["a.md": t0], ["a.md": nil] as [String: Date?], create: false) == [:])
    // Pull: a new day arrives and equals the remote record → recorded.
    let applied = t0.addingTimeInterval(500)
    check("file equal to the remote record → no push back",
          !R.inboundNeedsPushBack(mergedKeys: ["2026-05-20 10:00:00"], remoteKeys: ["2026-05-20 10:00:00", "2026-05-20 09:00:00"]))
    baseline = R.mergedBaseline(baseline, ["2026-05-20.md": applied], create: false)
    check("next scan: the inbound file is unchanged, not dirty (was 128 echoes)",
          R.scanDecision(modDate: applied, known: baseline?["2026-05-20.md"], baselineExisted: true) == .unchanged)
    check("a local edit after it is still pushed",
          R.scanDecision(modDate: applied.addingTimeInterval(30), known: baseline?["2026-05-20.md"], baselineExisted: true) == .markDirty)
    // Restart: the scanner reloads the persisted baseline, which has the inbound mtime.
    let reloaded = baseline
    check("after a restart the inbound file is still not dirty",
          R.scanDecision(modDate: applied, known: reloaded?["2026-05-20.md"], baselineExisted: reloaded != nil) == .unchanged)
    check("union holding local-only entries → pushed back so devices converge",
          R.inboundNeedsPushBack(mergedKeys: ["2026-05-20 10:00:00", "2026-05-20 11:00:00"], remoteKeys: ["2026-05-20 10:00:00"]))
    check("a conflict variant of a remote entry → pushed back",
          R.inboundNeedsPushBack(mergedKeys: ["2026-05-20 10:00:00", "2026-05-20 10:00:00#123"], remoteKeys: ["2026-05-20 10:00:00"]))
}

print("▶️  3. fakefs memory writes")
let host = "/var/mobile/Containers/Shared/AppGroup/ABC/minis/memory"
let names = FakefsMemoryPathCheck.writtenFileNames(paths: [
    "/var/minis/memory/2026-11-07.md",
    host + "/GLOBAL.md",
    "/private" + host + "/SOUL.md",
    "/var/minis/memory/sub/x.md",
    "/var/minis/workspace/notes.md",
    host + "/",
], hostDir: host)
check("guest, host and /private host paths; top-level only; other folders ignored",
      names == ["2026-11-07.md", "GLOBAL.md", "SOUL.md"])
check("trailing slash on the host dir is fine",
      FakefsMemoryPathCheck.writtenFileNames(paths: [host + "/2026-11-07.md"], hostDir: host + "/") == ["2026-11-07.md"])
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("memscan-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! ("import Foundation\n" + rules + "\nenum FakefsMemoryPathCheck {\n" + paths + "\n}\n" + harness)
    .write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1 }

print("\n▶️  4. wiring")
check("scanner re-reads the persisted baseline on every scan",
      scanner.contains("let stored = MemoryScanBaseline.load()"))
check("…decides through MemoryFileSyncRules and merges only its own changes under the lock",
      scanner.contains("MemoryFileSyncRules.scanDecision(modDate: modDate, known: known,")
      && scanner.contains("MemoryScanBaseline.apply(changes, create: true)"))
let soul = read("Agent/Session/SoulStore.swift")
check("inbound daily merge records the baseline only when nothing needs pushing back",
      hydrators.contains("if !pushBack,") && hydrators.contains("MemoryScanBaseline.recordInbound(fileName: \"\\(dateKey).md\", mtime: mtime)"))
check("inbound GLOBAL.md / SOUL.md applies record the baseline",
      hydrators.contains("MemoryScanBaseline.recordInbound(fileName: \"GLOBAL.md\", mtime: remoteUpdatedAt)")
      && soul.contains("MemoryScanBaseline.recordInbound(fileName: \"SOUL.md\", mtime: remoteUpdatedAt)"))
check("scanner has no 30-day cutoff left", !scanner.contains("byAdding: .day, value: -30"))
check("tracker marks memory writes dirty", tracker.contains("FakefsMemoryPathCheck.writtenFileNames(")
      && tracker.contains("guard let r = MemoryFileSyncRules.record(forFileName: name) else { continue }"))
check("daily merge sets the mtime to max(record time, previous mtime)",
      hydrators.contains("let stamp = max(remoteUpdatedAt, localMtime ?? .distantPast)"))
// [FIX-261107-02 part 3] RC4 backfill: every file, no 30-day window, once.
let force = read("Agent/Sync/V2/ForceSyncHelper.swift")
let boot = read("Agent/Sync/V2/SyncV2Bootstrap.swift")
check("force sync / backfill enumerate memory through the same rules, no 30-day cutoff",
      force.contains("names.compactMap(MemoryFileSyncRules.record(forFileName:))") && !force.contains("byAdding: .day, value: -30"))
check("backfill is one-time and only marked done when every file was accepted",
      force.contains("guard !defaults.bool(forKey: memoryBackfillDoneKey) else { return }")
      && force.contains("if result.marked == result.found {"))
check("backfill runs at v2 startup before the scanner starts",
      boot.contains("await ForceSyncHelper.markAllMemoryForBackfillIfNeeded()\n                SyncDirtyScanner.shared.start()"))
let policy = read("Agent/Sync/V2/UploadPolicy.swift")
check("SoulV2 follows the Memory Files switch (no 'matches NO category')",
      policy.contains("return [\"MemoryGlobalV2\", \"MemoryDailyV2\", \"SoulV2\"]")
      && policy.components(separatedBy: "\"SoulV2\"").count - 1 == 1)
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
