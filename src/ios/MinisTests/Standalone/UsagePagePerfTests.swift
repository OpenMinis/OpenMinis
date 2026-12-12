#!/usr/bin/env swift
// [T-usage-page-perf] The usage page reads only a bounded range's rows from
// SQL (since = boundedRangeStart - 1 s) and aggregates off the store actor.
// That must not change any number the page shows: for Today / 7 / 30 days the
// report built from the prefiltered rows equals the one built from every row
// (rows on the boundary included), and boundedRangeStart is the report's own
// range start. The UsageReport block is compiled as-is.
//
// Run: swift UsagePagePerfTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let src = (try? String(contentsOf: iosRoot.appendingPathComponent("Agent/Chat/ChatStore+UsageStats.swift"), encoding: .utf8)) ?? ""
guard let a = src.range(of: "// BEGIN UsageReport"), let b = src.range(of: "// END UsageReport") else {
    print("❌ UsageReport block not found"); exit(1)
}
let block = String(src[a.upperBound..<b.lowerBound])
var failures = 0
func check(_ l: String, _ ok: Bool) { print(ok ? "  ✅ \(l)" : "  ❌ \(l)"); if !ok { failures += 1 } }

let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ l: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(l)"); if !ok { fails += 1 } }
func summary(_ r: UsageReport) -> String {
    func g(_ x: [UsageGroup]) -> String { x.map { "\\($0.key)|\\($0.label ?? "-")|\\($0.total)|\\($0.hitNum)/\\($0.hitDen)|[\\(g($0.children))]" }.joined(separator: ";") }
    let t = r.totals
    return "\\(t.input),\\(t.cacheRead),\\(t.cacheWrite),\\(t.output),\\(String(describing: t.reasoning)),\\(t.hitNum)/\\(t.hitDen)"
        + " days=\\(r.activeDays) cal=\\(r.calendarDays) range=\\(String(describing: r.range?.0))"
        + " series=\\(r.series.map { "\\($0.start.timeIntervalSince1970):\\($0.total)" })"
        + " groups=\\(g(r.groups)) legacy=\\(r.legacyTurnFinalRows)"
}
let tz = TimeZone(identifier: "Asia/Shanghai")!
var cal = Calendar(identifier: .gregorian); cal.timeZone = tz
let now = cal.date(from: DateComponents(year: 2026, month: 10, day: 18, hour: 15, minute: 30))!
let today = cal.startOfDay(for: now)
// Rows over 60 days, a few models / providers, cache numbers on some, and
// rows exactly on (and 1 ms around) every range boundary.
var rows: [UsageRow] = []
let models = ["claude-sonnet-4-5-20250929", "anthropic/claude-sonnet-4.5", "gpt-5", "deepseek-chat", "cn:glm-4.6"]
let types = ["anthropic", "openrouter", "openai", "deepseek", ""]
var t = today.addingTimeInterval(-60 * 86400)
var i = 0
while t < now {
    let m = i % models.count
    let usage = i % 7 == 0 ? "{\\"input\\":\\(100 + i),\\"output\\":\\(20 + i % 13),\\"cacheRead\\":\\(i % 50),\\"scope\\":\\"request\\"}"
                          : "{\\"input\\":\\(80 + i % 90),\\"output\\":\\(10 + i % 11)}"
    rows.append(UsageRow(atMs: Int64(t.timeIntervalSince1970 * 1000), sessionId: "s\\(i % 9)", modelId: models[m],
                         sessionModelId: nil, modelDisplayName: i % 3 == 0 ? "Model \\(m)" : nil,
                         providerType: types[m].isEmpty ? nil : types[m], providerInstanceId: nil, usageText: usage))
    t = t.addingTimeInterval(3 * 3600 + Double(i % 5) * 600)
    i += 1
}
for days in [0, -6, -29] {
    let edge = cal.startOfDay(for: cal.date(byAdding: .day, value: days, to: today)!)
    for d in [-0.001, 0, 0.001] {
        rows.append(UsageRow(atMs: Int64((edge.timeIntervalSince1970 + d) * 1000), sessionId: "edge", modelId: "gpt-5",
                             sessionModelId: nil, modelDisplayName: nil, providerType: "openai", providerInstanceId: nil,
                             usageText: "{\\"input\\":1000,\\"output\\":1}"))
    }
}
rows.append(UsageRow(atMs: Int64(now.timeIntervalSince1970 * 1000), sessionId: "c", modelId: "gpt-5", sessionModelId: nil,
                     modelDisplayName: nil, providerType: "openai", providerInstanceId: nil, usageText: "{\\"input\\":5,\\"output\\":5,\\"copied\\":true}"))
rows.sort { $0.atMs < $1.atMs }

for range in [UsageRange.today, .last7Days, .last30Days] {
    for groupBy in [UsageGroupBy.provider, .model] {
        var q = UsageQuery(range: range, timeZone: tz, now: now)
        q.groupBy = groupBy
        q.firstWeekday = 2
        q.liveModels = [(id: "gpt-5", type: "openai"), (id: "gpt-5", type: "azure")]
        let start = UsageAggregator.boundedRangeStart(q)!
        // What fetchUsageRows(since:) returns: created_at >= start - 1 s.
        let since = Int64((start.timeIntervalSince1970 - 1) * 1000)
        let pre = rows.filter { $0.atMs >= since }
        let full = UsageAggregator.report(rows: rows, query: q)
        let cut = UsageAggregator.report(rows: pre, query: q)
        CHECK("\\(range) / \\(groupBy): prefiltered rows give the same report (\\(rows.count) → \\(pre.count) rows)",
              summary(full) == summary(cut))
        CHECK("\\(range): boundedRangeStart is the report's range start", full.range?.0 == start)
    }
}
CHECK("ALL has no bounded start (it begins at the first counted row)",
      UsageAggregator.boundedRangeStart(UsageQuery(range: .all, timeZone: tz, now: now)) == nil)
exit(fails == 0 ? 0 : 1)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("usageperf-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let main = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("t").path
try? harness.write(to: main, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", main.path, "-o", bin])
check("UsageReport block compiles standalone", cc == 0)
if cc != 0 { print(ccOut.prefix(3000)) } else {
    let (st, out) = run(bin, []); print(out, terminator: "")
    check("equivalence checks pass", st == 0 && !out.contains("❌"))
}
print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
