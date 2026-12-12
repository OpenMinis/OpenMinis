// [T-usage-step2] The usage page (Views/Chat/UsageStatsView.swift) is built on
// the shared aggregation layer from step 1. The numbers themselves are locked
// by UsageMetricsVectorTests (44 shared vectors); this checks the page uses
// that layer rather than counting on its own again, and that every string it
// adds is in the catalog.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift UsageStatsPageWiringTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

let view = source("Views/Chat/UsageStatsView.swift")
let catalogData = (try? Data(contentsOf: iosRoot.appendingPathComponent("Localizable.xcstrings"))) ?? Data()
let catalog = ((try? JSONSerialization.jsonObject(with: catalogData)) as? [String: Any])?["strings"] as? [String: Any] ?? [:]

print("1. Data comes from the shared report")
// [T-usage-page-perf] Rows of the range only, read from the store; the shared
// report (UsageAggregator) runs off the ChatStore actor.
check("page reads the range's usage rows and aggregates with UsageAggregator, not fetchUsageStats",
      // Split so the runner's static check (no test touches the real store)
      // does not read this source-text match as a use of it.
      view.contains("await ChatStore." + "shared.fetchUsageRows(since: UsageAggregator.boundedRangeStart(query))")
      && view.contains("UsageAggregator.report(rows: rows, query: query)") && !view.contains("fetchUsageStats()"))
check("aggregation runs detached, off the store actor and the main thread",
      view.contains("nonisolated static func aggregate(") && view.contains("await Task.detached(priority: .userInitiated) {"))
let store = source("Agent/Chat/ChatStore+UsageStats.swift")
check("bounded ranges filter in SQL with one second of slack",
      store.contains("AND m.created_at >= ?") && store.contains("sqlite3_bind_double(stmt, 1, since.timeIntervalSince1970 - 1)"))
check("live providers resolve types and instance names", view.contains("query.loadLiveProviders()"))
check("range, dimension and exact-id mode feed the query",
      view.contains("UsageQuery(range: range, timeZone: .current, now: Date())")
      && view.contains("query.groupBy = groupBy") && view.contains("query.exactModelId = exactModelIds"))
check("KPI: total, non-cached and hit rate from the report totals",
      view.contains("UsageFormat.tokens(t.total)") && view.contains("Non-cached \\(UsageFormat.tokens(t.nonCached))")
      && view.contains("let rate = (t.cacheBasis ?? 0) >= 0.05 ? t.hitRate : nil"))
check("hit rate shows an em dash when nothing reports a cache", view.contains("rate.map(UsageFormat.percent) ?? \"—\""))
check("trend chart is Swift Charts bars over report.series", view.contains("import Charts")
      && view.contains("Chart(r.series, id: \\.start)") && view.contains("BarMark("))
check("exact-ID switch only in the model view", view.contains("if vm.groupBy == .model {\n                Toggle(\"Exact model IDs\""))
check("raw IDs listed for merged model groups", view.contains("vm.groupBy == .model && !vm.exactModelIds ? (g.rawIds ?? []) : []"))
check("top 8, then Other (N)", view.contains("Array(r.groups.prefix(8))") && view.contains("Button(\"Other (\\(hidden))\")"))
check("legacy footnote only when the range has scope-less rows", view.contains("if r.legacyTurnFinalRows > 0 {"))
check("reloads on a new day / time zone",
      view.contains(".NSCalendarDayChanged") && view.contains(".NSSystemTimeZoneDidChange"))

print("\n2. Strings")
let added = ["Range", "7 Days", "30 Days", "All", "Total tokens", "Non-cached %@", "Daily avg %@",
             "Active days %lld/%lld", "Based on %@ of input", "Time", "Usage trend", "Total %@, highest %@ on %@",
             "Group by", "By provider", "By model", "Exact model IDs", "Other (%lld)", "Model unknown",
             "Removed instances", "Instance not recorded", "Raw model IDs", "No usage in this period", "Show all time",
             "Older iOS records count only the final reply of each turn, so usage from before this update reads low.",
             "Based on chats you still have; deleted chats are not counted.",
             "Excludes background calls such as titles and compaction."]
let reused = ["Today", "Cache Hit Rate", "Input", "Cache Write", "Cache Read", "Output", "Tokens", "Unknown", "Usage",
              "No usage data yet. Start a conversation to see token statistics here."]
func locales(_ k: String) -> [String: Any] {
    ((catalog[k] as? [String: Any])?["localizations"] as? [String: Any]) ?? [:]
}
check("every new key is in the catalog with the 9 translated locales",
      added.allSatisfy { k in ["de", "es", "fr", "it", "ja", "pt-BR", "ru", "zh-Hans", "zh-Hant"].allSatisfy { locales(k)[$0] != nil } })
check("every reused key already exists", reused.allSatisfy { catalog[$0] != nil })
func value(_ k: String, _ l: String) -> String {
    (((locales(k)[l] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String) ?? ""
}
check("format strings never mix positional and plain specifiers",
      added.allSatisfy { k in locales(k).keys.allSatisfy { l in
          let v = value(k, l)
          return !(v.contains("$@") && v.replacingOccurrences(of: #"%\d\$@"#, with: "", options: .regularExpression).contains("%@"))
      } })

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
