// [T-sync-config-cursor-window] Field logs 2026-10-14: every anchored config
// type (ProviderModelEntryV3 among them) re-pulled a fixed 7-day window on
// every 2-minute fetchRecentV2 run - ~2,000 model entries each time, applied
// in ~40 slices. The 7-day window now runs only early after anchoring and
// once a day; in between the cursor with a 1 h overlap is used. Force Full
// Sync clears the anchors (full history) as the manual reconcile.
//
// The ConfigFetchCutoff block is cut out of ICloudSharedZoneTransport.swift
// and run; the wiring is checked in the shipping sources.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift ConfigFetchCutoffTests.swift`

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

let transport = source("Agent/Sync/V2/ICloudSharedZoneTransport.swift")
let engine = source("Agent/Sync/CloudSyncEngine.swift")
let helper = source("Agent/Sync/V2/ForceSyncHelper.swift")
guard let block = between(transport, "// BEGIN ConfigFetchCutoff", "// END ConfigFetchCutoff") else {
    print("❌ ConfigFetchCutoff block not found"); exit(1)
}

let harness = """
import Foundation
\(block)
func out(_ k: String, _ v: Any) { print("R \\(k)=\\(v)") }
let now = Date(timeIntervalSince1970: 2_000_000_000)
let h: TimeInterval = 3600, d: TimeInterval = 86400
let cursor = now.addingTimeInterval(-120)                 // last run 2 min ago
let defaultCutoff = now.addingTimeInterval(-d)            // the high-volume types' floor
func ago(_ t: Date) -> Int { Int((now.timeIntervalSince(t) / 60).rounded()) }  // minutes
func dec(anchored: Bool = true, anchoredAgo: TimeInterval? = 10 * d, deepAgo: TimeInterval? = h,
         cursor c: Date? = cursor) -> (cutoff: Date, deep: Bool) {
    ConfigFetchCutoff.decide(now: now, anchored: anchored,
                             anchoredAt: anchoredAgo.map { now.addingTimeInterval(-$0) },
                             lastDeepPull: deepAgo.map { now.addingTimeInterval(-$0) },
                             cursor: c, defaultCutoff: defaultCutoff)
}
let notAnchored = dec(anchored: false)
out("notAnchored", notAnchored.cutoff == .distantPast)
let steady = dec()
out("steadyMin", ago(steady.cutoff)); out("steadyDeep", steady.deep)
let early = dec(anchoredAgo: 2 * h)
out("earlyDays", ago(early.cutoff) / 1440); out("earlyDeep", early.deep)
let unknownAnchor = dec(anchoredAgo: nil)
out("unknownAnchorDeep", unknownAnchor.deep)
let noCursor = dec(cursor: nil)
out("noCursorDays", ago(noCursor.cutoff) / 1440)
let deepDue = dec(deepAgo: 25 * h)
out("deepDueDays", ago(deepDue.cutoff) / 1440); out("deepDue", deepDue.deep)
let neverDeep = dec(deepAgo: nil)
out("neverDeep", neverDeep.deep)
// Offline for 3 days: cursor is old; no 24 h floor cuts it off.
let offline = dec(cursor: now.addingTimeInterval(-3 * d))
out("offlineMin", ago(offline.cutoff))
// Simulate 24 h of 2-minute runs after the grace period: how many are 7-day pulls?
var lastDeep: Date? = now.addingTimeInterval(-25 * h)
var deepRuns = 0
for i in 0..<720 {
    let t = now.addingTimeInterval(Double(i) * 120)
    let r = ConfigFetchCutoff.decide(now: t, anchored: true, anchoredAt: now.addingTimeInterval(-10 * d),
                                     lastDeepPull: lastDeep, cursor: t.addingTimeInterval(-120),
                                     defaultCutoff: t.addingTimeInterval(-d))
    if r.deep { deepRuns += 1; lastDeep = t }
}
out("deepRunsPerDay", deepRuns)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cfgcut_\(UUID().uuidString)")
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

print("1. Unchanged cases")
check("not anchored yet: full history", r["notAnchored"] == "true")
check("first 24 h after anchoring: the 7-day overlap", r["earlyDays"] == "7" && r["earlyDeep"] == "true")
check("anchored without a known anchor time, or without a cursor: 7 days (never narrower than before)",
      r["unknownAnchorDeep"] == "true" && r["noCursorDays"] == "7")

print("\n2. Steady state")
check("after the grace period: cursor minus 1 h (62 min back), not 7 days",
      r["steadyMin"] == "62" && r["steadyDeep"] == "false")
check("a device offline for 3 days pulls from its cursor (no 24 h floor)", r["offlineMin"] == "\(3 * 1440 + 60)")
check("the deep 7-day pull comes back once it is a day old, and when never done",
      r["deepDueDays"] == "7" && r["deepDue"] == "true" && r["neverDeep"] == "true")
check("720 two-minute runs in a day: exactly 1 is a 7-day pull (was 720)", r["deepRunsPerDay"] == "1")

print("\n3. Wiring")
let cutoffFor = between(transport, "func cutoffFor(_ type: String) -> Date {", "return defaultCutoff") ?? ""
check("cutoffFor asks ConfigFetchCutoff and remembers which types went deep",
      cutoffFor.contains("ConfigFetchCutoff.decide(") && cutoffFor.contains("deepConfigTypesThisRun.insert(type)"))
check("a type anchored by an older build gets its anchor time set now (grace starts now)",
      cutoffFor.contains("defaults.set(now.timeIntervalSince1970, forKey: Self.configTypeAnchoredAtKey(type))"))
check("a clean deep pull restarts the daily clock; an errored one does not",
      transport.contains("for type in deepConfigTypesThisRun where !typesWithError.contains(type) {"))
check("anchoring records the anchor time",
      transport.contains("UserDefaults.standard.set(true, forKey: Self.configTypeAnchoredKey(type))\n                UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.configTypeAnchoredAtKey(type))"))
check("Force Full Sync clears every config type's anchor (manual full reconcile)",
      engine.contains("ICloudSharedZoneTransport.resetConfigTypeAnchors()")
      && transport.contains("for t in fullHistoryConfigTypes { clearConfigTypeAnchor(t) }"))
check("the Providers force-sync button still resets the provider anchors, now incl. the new keys",
      helper.contains("ICloudSharedZoneTransport.resetProviderConfigAnchors()")
      && transport.contains("for t in types { clearConfigTypeAnchor(t) }"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
