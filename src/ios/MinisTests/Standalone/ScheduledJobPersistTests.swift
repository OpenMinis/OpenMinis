// [T-sched-persist] Scheduled tasks (`minis-scheduled`) lived only in the
// in-memory AgentJobRegistry: killing the app (swipe-up, jetsam, a crash, an
// update) dropped every timer, in or out of a conversation. They are now
// written to disk and re-armed at the next launch, which also catches up a run
// missed while the app was not running; a run that was in progress when the
// app stopped is counted, not repeated.
//
// The ScheduledJobPersistence block (record + recovery rules) is cut out of
// ScheduledJobRunner.swift and run; the wiring is checked in the sources.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift ScheduledJobPersistTests.swift`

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

let runner = source("Agent/Jobs/ScheduledJobRunner.swift")
let registry = source("Agent/Jobs/AgentJobRegistry.swift")
let app = source("MinisApp.swift")
let bridge = source("NativeOffloads/ScheduledOffloadBridge.swift")
let help = source("NativeOffloads/ScheduledOffload.m")
let prompt = source("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
guard let block = between(runner, "// BEGIN ScheduledJobPersistence", "// END ScheduledJobPersistence") else {
    print("❌ ScheduledJobPersistence block not found"); exit(1)
}

let harness = """
import Foundation
struct ScheduledPresetToolCall: Codable, Equatable { var command: String }
\(block)
func out(_ k: String, _ v: Any) { print("R \\(k)=\\(v)") }
let now = Date(timeIntervalSince1970: 1_800_000_000)
let m: TimeInterval = 60, h: TimeInterval = 3600
func rec(_ trigger: ScheduledJobRecord.Trigger, next: Date?, enabled: Bool = true, remaining: Int? = nil,
         fired: Int = 0, firing: Date? = nil, created: Date = now.addingTimeInterval(-10 * h)) -> ScheduledJobRecord {
    ScheduledJobRecord(id: "J", label: "watch", title: "t", origin: "cli", trigger: trigger,
                       target: .followUp(sessionId: "S"), prompt: "p", followsUpParent: false, thenTemplate: nil,
                       isEnabled: enabled, remaining: remaining, skippedCount: 0, firedCount: fired, lastFireOk: true,
                       nextFireAt: next, firingStartedAt: firing, createdAt: created, modelEntryId: "e",
                       thinkingLevel: "low", presetToolCall: ScheduledPresetToolCall(command: "date"),
                       creatorSessionId: "S")
}
// Daily 08:00 in this fake world: every 24 h from a fixed origin.
let origin = now.addingTimeInterval(-2 * h)          // a slot 2 h ago
func nextCron(_ after: Date) -> Date? {
    var t = origin
    while t <= after { t = t.addingTimeInterval(24 * h) }
    while t.addingTimeInterval(-24 * h) > after { t = t.addingTimeInterval(-24 * h) }
    return t
}
func plan(_ r: ScheduledJobRecord, upstream: Bool = false) -> String {
    switch ScheduledJobRecovery.plan(r, now: now, upstreamRestored: upstream, nextCron: nextCron) {
    case .drop: return "drop"
    case .keepDisabled: return "disabled"
    case .catchUp: return "catchUp"
    case .arm(let at): return at.map { "arm\\(Int(($0.timeIntervalSince(now)) / 60))m" } ?? "armEvent"
    }
}
// 1. Round trip
let all: [ScheduledJobRecord] = [
    rec(.once(after: 90), next: now.addingTimeInterval(m)),
    rec(.loop(interval: 600, count: 6), next: now, remaining: 4, fired: 2),
    rec(.cron(hour: 8, minute: 0, days: [2, 3, 4], start: now, end: nil), next: now),
    rec(.onCompletion(ofJobId: "UP"), next: nil),
]
var withTargets = all
withTargets[1].target = .new
withTargets[2].target = .rerun(sessionId: "S", messageId: "M")
withTargets[3].target = .childOfCurrent(parentSessionId: "P", parentToolUseId: nil)
withTargets[3].followsUpParent = true
let enc = JSONEncoder(); enc.dateEncodingStrategy = .secondsSince1970
let dec = JSONDecoder(); dec.dateDecodingStrategy = .secondsSince1970
let data = try! enc.encode(ScheduledJobFile(jobs: withTargets))
let back = try! dec.decode(ScheduledJobFile.self, from: data)
out("roundTrip", back.jobs == withTargets && back.version == 1)
// 2. once
out("once.future", plan(rec(.once(after: 90), next: now.addingTimeInterval(20 * m))))
out("once.missed", plan(rec(.once(after: 90), next: now.addingTimeInterval(-3 * h))))
out("once.noNext", plan(rec(.once(after: 90), next: nil, created: now.addingTimeInterval(-h))))
out("once.midFire", plan(rec(.once(after: 90), next: now.addingTimeInterval(-m), firing: now.addingTimeInterval(-m))))
// 3. loop (10 min)
out("loop.future", plan(rec(.loop(interval: 600, count: nil), next: now.addingTimeInterval(4 * m))))
out("loop.missed", plan(rec(.loop(interval: 600, count: nil), next: now.addingTimeInterval(-5 * h))))
out("loop.midFireRecent", plan(rec(.loop(interval: 600, count: 6), next: now.addingTimeInterval(-3 * m), remaining: 3,
                                   firing: now.addingTimeInterval(-3 * m))))
out("loop.midFireOld", plan(rec(.loop(interval: 600, count: 6), next: now.addingTimeInterval(-2 * h), remaining: 3,
                                firing: now.addingTimeInterval(-2 * h))))
out("loop.lastRunMidFire", plan(rec(.loop(interval: 600, count: 6), next: now.addingTimeInterval(-m), remaining: 1,
                                    firing: now.addingTimeInterval(-m))))
out("loop.usedUp", plan(rec(.loop(interval: 600, count: 6), next: now.addingTimeInterval(m), remaining: 0)))
// 4. cron (daily; slot 2 h ago, next one in 22 h)
out("cron.future", plan(rec(.cron(hour: 8, minute: 0, days: [], start: nil, end: nil), next: now.addingTimeInterval(22 * h))))
out("cron.missedShort", plan(rec(.cron(hour: 8, minute: 0, days: [], start: nil, end: nil), next: now.addingTimeInterval(-10 * m))))
out("cron.missedLong", plan(rec(.cron(hour: 8, minute: 0, days: [], start: nil, end: nil), next: origin)))
out("cron.midFire", plan(rec(.cron(hour: 8, minute: 0, days: [], start: nil, end: nil), next: origin, firing: origin)))
// 5. on-completion
out("onc.up", plan(rec(.onCompletion(ofJobId: "UP"), next: nil), upstream: true))
out("onc.gone", plan(rec(.onCompletion(ofJobId: "UP"), next: nil), upstream: false))
// 6. disabled stays disabled whatever the time
out("disabled", plan(rec(.loop(interval: 600, count: nil), next: now.addingTimeInterval(-h), enabled: false)))
// 7. counters
let c1 = ScheduledJobRecovery.settledCounters(rec(.loop(interval: 600, count: 6), next: now, remaining: 3, fired: 3,
                                                   firing: now))
let c2 = ScheduledJobRecovery.settledCounters(rec(.loop(interval: 600, count: 6), next: now, remaining: 3, fired: 3))
out("counters", "\\(c1.fired)/\\(c1.remaining!)|\\(c2.fired)/\\(c2.remaining!)")
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("schedpersist_\(UUID().uuidString)")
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

print("1. Record")
check("every trigger and target round-trips through the file format", r["roundTrip"] == "true")

print("\n2. Once")
check("not due yet: re-armed at its original time (20 min)", r["once.future"] == "arm20m")
check("missed while the app was not running: caught up", r["once.missed"] == "catchUp")
check("older record without nextFireAt: time from createdAt + after, missed → caught up", r["once.noNext"] == "catchUp")
check("killed while it was firing: not run again", r["once.midFire"] == "drop")

print("\n3. Loop")
check("next run in the future: re-armed at it", r["loop.future"] == "arm4m")
check("missed (even many times): one catch-up, then the interval continues", r["loop.missed"] == "catchUp")
check("killed mid-fire 3 min ago: that run counts, next is 7 min away", r["loop.midFireRecent"] == "arm7m")
check("killed mid-fire 2 h ago: that run counts, the next one is missed → one catch-up", r["loop.midFireOld"] == "catchUp")
check("killed during its last run: nothing left, not restored", r["loop.lastRunMidFire"] == "drop")
check("count already used up: not restored", r["loop.usedUp"] == "drop")

print("\n4. Calendar")
check("next calendar time in the future: re-armed at it", r["cron.future"] == "arm1320m")
check("missed by 10 min (inside 30 min): caught up", r["cron.missedShort"] == "catchUp")
check("missed by 2 h: skipped to the next calendar time", r["cron.missedLong"] == "arm1320m")
check("killed while firing a slot: that slot is used up, next calendar time", r["cron.midFire"] == "arm1320m")

print("\n5. On-completion, disabled, counters")
check("waits again when its upstream job was restored too", r["onc.up"] == "armEvent")
check("dropped when its upstream job is gone", r["onc.gone"] == "drop")
check("a disabled job comes back disabled and unarmed", r["disabled"] == "disabled")
check("a fire the previous process started is counted once; an idle record is unchanged",
      r["counters"] == "4/2|3/3")

print("\n6. Wiring")
check("restored once per launch from MinisApp.init (covers background launches)",
      app.contains("Task { @MainActor in ScheduledJobStore.shared.restoreAtLaunch() }"))
let fireHead = between(runner, "private static func fire(_ job: AgentJob, upstreamJobId: String? = nil, claimed: Bool = false) async -> String? {", "let registry = AgentJobRegistry.shared") ?? ""
check("a fire is written to disk after its claim and before its prompt; cleared when it returns",
      fireHead.range(of: "guard claimFire(job)")!.lowerBound < fireHead.range(of: "ScheduledJobStore.shared.fireStarted(job)")!.lowerBound
      && fireHead.contains("defer { ScheduledJobStore.shared.fireEnded(job) }")
      && runner.contains("func fireStarted(_ job: AgentJob) {\n        firing[job.id] = Date()\n        if Self.isPersisted(job) { saveNow() }"))
check("nothing is saved before the launch restore has run",
      runner.contains("func scheduleSave() {\n        guard restored, saveTask == nil else { return }")
      && runner.contains("func saveNow() {\n        guard restored else { return }"))
check("saves follow every change: jobsDidChange, recordFire and nextFireAt",
      registry.contains("ScheduledJobStore.shared.scheduleSave()\n        SessionActivityTracker.shared.setJobSessions(")
      && registry.contains("job.recordFire(sessionId: sessionId, ok: ok)\n        ScheduledJobStore.shared.scheduleSave()")
      && registry.contains("didSet { if nextFireAt != oldValue { ScheduledJobStore.shared.scheduleSave() } }"))
check("only scheduled jobs are persisted: not delegate_task runs, not run-now one-shots",
      runner.contains("job.origin != .tool && job.trigger != .immediate"))
check("a restored job keeps its id, creation time and counters",
      registry.contains("createdAt: r.createdAt)") && registry.contains("job.restoreCounters(firedCount: firedCount, lastFireOk: r.lastFireOk)"))
check("a once job can be re-armed at a given time",
      runner.contains("let at = preclaimed ? Date() : (firstFireAt ?? Date().addingTimeInterval(after))"))
check("CLI note, --help and the system prompt no longer say timers die with the app",
      !bridge.contains("lives only while the Minis app process is alive")
      && !help.contains("timers live in the app process only")
      && !prompt.contains("dies with the app process") && !prompt.contains("timers live only while the app process is alive")
      && help.contains("tasks are saved"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
