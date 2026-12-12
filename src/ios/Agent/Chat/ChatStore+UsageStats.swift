//
//  ChatStore+UsageStats.swift
//  Minis - chat persistence (Agent/Chat)
//
//  ChatStore, usage statistics: per-model token usage records and the most
//  used model.
//
//  Map of the ChatStore files: ChatStore.swift.
//

import Foundation
import SQLite3
import SwiftAnthropic
import os.log

extension ChatStore {
    // MARK: - Usage Statistics

    /// A single usage record from a message with token usage data.
    struct UsageRecord {
        let modelId: String
        let sessionId: String
        let date: Date
        let usage: StoredTokenUsage
        /// [T-token-attribution-snapshot] Display name captured at write time.
        /// Non-nil only when `hasSnapshot` — and then it is the only reliable
        /// name for a model whose provider has since been deleted.
        let modelDisplayName: String?
        /// `ProviderType` rawValue captured at write time.
        let providerType: String?
        /// True when this row carries a per-message snapshot. False means the
        /// model was inferred from the session's CURRENT model and may be
        /// wrong; the UI must present it as an estimate.
        let hasSnapshot: Bool
    }

    /// Fetch all messages that have token usage, joined with their session's model_id.
    /// [T-ios-usage-orphan-rows GH#168] LEFT JOIN, not INNER JOIN.
    ///
    /// The Usage page is built entirely from this query, so any row it drops is
    /// silently missing from the user's reported totals. With an INNER JOIN, a
    /// message whose `sessions` row is gone — deleted, orphaned by a failed
    /// sync/migration, or never written — vanished from the totals even though
    /// its `token_usage` is still sitting in the table. The tokens were really
    /// billed by the provider, so the page under-reported with no way to tell.
    ///
    /// LEFT JOIN keeps those rows; `model_id` then comes back NULL, which
    /// `UsageStatsView` already handles (unknown ids fall back to the raw id
    /// for the display name and to the "Other" provider group).
    ///
    /// This does NOT recover usage from sessions the user deleted outright —
    /// `deleteSession` removes the message rows themselves (:2960). It only
    /// stops orphaned-but-present rows from being discarded.
    func fetchUsageStats() -> [UsageRecord] {
        // [T-token-attribution-snapshot] Prefer the per-message snapshot; fall
        // back to the session's model only for rows written before it existed.
        // `s.model_id` alone is what caused a session's whole history to be
        // re-attributed on every model switch — it is a mutable column and the
        // join has no time dimension. `has_snapshot` travels with the row so
        // the UI can label fallback rows as estimates instead of passing them
        // off as measurements.
        let sql = """
            SELECT COALESCE(m.model_id, s.model_id), m.token_usage, m.created_at, m.session_id,
                   m.model_display_name, m.provider_type, (m.model_id IS NOT NULL)
            FROM messages m LEFT JOIN sessions s ON m.session_id = s.id
            WHERE m.token_usage IS NOT NULL
        """
        var stmt: OpaquePointer?
        var records: [UsageRecord] = []

        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                // `model_id` is NULL for an orphaned message (no sessions row).
                // sqlite3_column_text returns a NULL pointer there, and
                // String(cString:) on NULL is undefined behaviour — so the
                // LEFT JOIN above REQUIRES this guarded read, not the bare
                // String(cString:) the INNER JOIN could get away with.
                let modelId = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                guard let usagePtr = sqlite3_column_text(stmt, 1) else { continue }
                let usageStr = String(cString: usagePtr)
                let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2))
                let sessionId = sqlite3_column_text(stmt, 3).map { String(cString: $0) } ?? ""
                let displayName = sqlite3_column_text(stmt, 4).map { String(cString: $0) }
                let providerType = sqlite3_column_text(stmt, 5).map { String(cString: $0) }
                let hasSnapshot = sqlite3_column_int(stmt, 6) != 0

                // [T-usage-metrics] Lenient parse (USAGE_METRICS_SPEC §4.2), not
                // the strict Codable decode: a row missing a core key, or written
                // with the older `cacheReadInputTokens` names, used to fail to
                // decode and vanish from the totals; a string "300" or a bool
                // now reads as 0 instead. A row copied by duplicating / forking
                // a session is skipped, so the same tokens are not counted twice.
                guard case .row(let parsed) = UsageMetrics.parseStored(usageStr), !parsed.copied else {
                    continue
                }
                let usage = StoredTokenUsage(
                    inputTokens: parsed.input, outputTokens: parsed.output,
                    cacheCreationTokens: parsed.cacheWrite, cacheReadTokens: parsed.cacheRead,
                    latestContextTokens: nil,
                    reasoningTokens: parsed.reasoning, cacheReported: parsed.cacheReported,
                    scope: parsed.scope)

                records.append(UsageRecord(
                    modelId: modelId, sessionId: sessionId,
                    date: createdAt, usage: usage,
                    modelDisplayName: displayName, providerType: providerType,
                    hasSnapshot: hasSnapshot
                ))
            }
        }
        sqlite3_finalize(stmt)
        return records
    }

    /// [T-usage-metrics] Every stored assistant usage row, raw, for
    /// `UsageAggregator.report` (which parses, skips copied / invalid rows and
    /// aggregates per USAGE_METRICS_SPEC). LEFT JOIN for the same reason as
    /// `fetchUsageStats` (GH#168): an orphaned row is still billed usage.
    ///
    /// [T-usage-page-perf] `since` (a bounded range's start) skips older rows
    /// in SQL: Today / 7 / 30 days no longer read and JSON-parse the whole
    /// history inside this actor. One second of slack so a row on the boundary
    /// is never lost to REAL rounding; the report filters exactly.
    func fetchUsageRows(since: Date? = nil) -> [UsageRow] {
        let sql = """
            SELECT m.created_at, m.session_id, m.model_id, s.model_id, m.model_display_name,
                   m.provider_type, m.provider_instance_id, m.token_usage
            FROM messages m LEFT JOIN sessions s ON m.session_id = s.id
            WHERE m.token_usage IS NOT NULL\(since == nil ? "" : " AND m.created_at >= ?")
        """
        var stmt: OpaquePointer?
        var rows: [UsageRow] = []
        func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            if let since { sqlite3_bind_double(stmt, 1, since.timeIntervalSince1970 - 1) }
            while sqlite3_step(stmt) == SQLITE_ROW {
                rows.append(UsageRow(
                    // REAL seconds → epoch ms (spec §7.1).
                    atMs: Int64((sqlite3_column_double(stmt, 0) * 1000).rounded()),
                    sessionId: text(1) ?? "", modelId: text(2), sessionModelId: text(3),
                    modelDisplayName: text(4), providerType: text(5), providerInstanceId: text(6),
                    usageText: text(7)))
            }
        }
        sqlite3_finalize(stmt)
        return rows
    }

    /// [T-usage-metrics] The usage page's report for one range and grouping.
    func usageReport(_ query: UsageQuery) -> UsageReport {
        UsageAggregator.report(rows: fetchUsageRows(since: UsageAggregator.boundedRangeStart(query)), query: query)
    }

    /// Return the model_id most frequently used (by message count with token usage) since `date`.
    func fetchMostUsedModelId(since date: Date) -> String? {
        // [T-token-attribution-snapshot] Same fix as fetchUsageStats: group by
        // the per-message snapshot where present. Grouping purely on
        // `s.model_id` made "most used" follow whatever each session currently
        // points at rather than what actually ran.
        let sql = """
            SELECT COALESCE(m.model_id, s.model_id) AS mid, COUNT(*) as cnt
            FROM messages m JOIN sessions s ON m.session_id = s.id
            WHERE m.created_at >= ? AND m.token_usage IS NOT NULL
            GROUP BY mid
            ORDER BY cnt DESC
            LIMIT 1
        """
        var stmt: OpaquePointer?
        var result: String?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
            if sqlite3_step(stmt) == SQLITE_ROW,
               let cStr = sqlite3_column_text(stmt, 0) {
                result = String(cString: cStr)
            }
        }
        sqlite3_finalize(stmt)
        return result
    }
}

extension UsageQuery {
    /// [T-usage-metrics] Fill the live provider configuration the report
    /// resolves types and instance names against (spec §8.1-§8.2).
    @MainActor mutating func loadLiveProviders(from store: ProviderConfigStore = .shared) {
        liveInstances = Dictionary(store.instances.map { ($0.id, (type: $0.providerType.rawValue, name: $0.label)) },
                                   uniquingKeysWith: { first, _ in first })
        liveModels = store.modelEntries.compactMap { entry in
            store.instance(for: entry.providerInstanceId).map { (id: entry.model.id, type: $0.providerType.rawValue) }
        }
    }
}

// BEGIN UsageReport
/// [T-usage-metrics] The usage page's numbers, as pure functions over stored
/// rows (src/shared/usage/USAGE_METRICS_SPEC.md §1, §4-§8; vectors S01-S02,
/// M01, R01-R26 in usage_test_vectors.json). Android implements the same spec
/// against the same vectors, so both platforms report the same totals.
///
/// No UI reads this yet (step 1 is correctness + aggregation only).

/// One `messages.token_usage` value, parsed leniently (spec §4.2).
struct ParsedStoredUsage: Equatable {
    var input = 0
    var cacheRead = 0
    var cacheWrite = 0
    var output = 0
    /// nil = not reported. Never above `output`.
    var reasoning: Int? = nil
    /// nil = older row, unknown.
    var cacheReported: Bool? = nil
    var copied = false
    /// "request" on rows written one per request; nil on older iOS rows, which
    /// carried only the last request of each turn.
    var scope: String? = nil

    var total: Int64 { Int64(input) + Int64(cacheRead) + Int64(cacheWrite) + Int64(output) }
    /// input + cacheRead + cacheWrite: the hit-rate denominator's share.
    var inputWithCache: Int64 { Int64(input) + Int64(cacheRead) + Int64(cacheWrite) }
}

enum StoredUsageParse: Equatable {
    /// NULL or empty column: not a usage row.
    case noUsage
    /// Not JSON, or not a JSON object.
    case invalid
    case row(ParsedStoredUsage)
}

enum UsageMetrics {
    // MARK: Stored rows (spec §4.2)

    /// Token count from a stored JSON value: only a JSON number counts; a
    /// fraction truncates, a negative or a value above 2^53-1 is 0, and a
    /// string ("300"), a bool, null or an object is 0. `JSONSerialization`
    /// turns `true` into an NSNumber whose int64Value is 1, so bools are told
    /// apart by their CFBoolean type before anything else.
    static func storedCount(_ value: Any?) -> Int {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return 0 }
        let d = n.doubleValue
        // Range check on the Double first: 1e20 must not be converted to an
        // integer before it is rejected.
        guard d.isFinite, d >= 0, d <= 9_007_199_254_740_991 else { return 0 }
        if d == d.rounded(.towardZero) { return Int(n.int64Value) }
        return Int(d.rounded(.towardZero))
    }

    /// A JSON `true` / `false`; anything else (1, "yes") is not a bool.
    static func storedBool(_ value: Any?) -> Bool? {
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    static func parseStored(_ text: String?) -> StoredUsageParse {
        guard let text, !text.isEmpty else { return .noUsage }
        guard let data = text.data(using: .utf8),
              let any = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
              let o = any as? [String: Any] else { return .invalid }
        // The new key wins whenever it is present, even with a bad value; the
        // older key is read only when the new one is absent.
        func pick(_ keys: String...) -> Int {
            for k in keys where o[k] != nil { return storedCount(o[k]) }
            return 0
        }
        var r = ParsedStoredUsage()
        r.input = pick("inputTokens")
        r.cacheRead = pick("cacheReadTokens", "cacheReadInputTokens")
        r.cacheWrite = pick("cacheCreationTokens", "cacheCreationInputTokens")
        r.output = pick("outputTokens")
        if o["reasoningTokens"] != nil { r.reasoning = min(storedCount(o["reasoningTokens"]), r.output) }
        r.cacheReported = storedBool(o["cacheReported"])
        r.copied = storedBool(o["copied"]) == true
        r.scope = o["scope"] as? String
        return .row(r)
    }

    // MARK: Model names (spec §6)

    /// Trim ASCII whitespace only (spec §6.1).
    static func trimASCII(_ s: String) -> String {
        let ws: Set<Character> = [" ", "\t", "\n", "\r", "\u{0B}", "\u{0C}"]
        var sub = Substring(s)
        while let f = sub.first, ws.contains(f) { sub = sub.dropFirst() }
        while let l = sub.last, ws.contains(l) { sub = sub.dropLast() }
        return String(sub)
    }

    /// Merge-mode model key: drop a routing path, a short channel prefix
    /// ("cn:"), one trailing date snapshot and "-latest"; "4.5" → "4-5".
    /// Mirrors the regex in src/shared/usage/check_vectors.py line 2.
    static func modelKey(_ id: String) -> String {
        var s = trimASCII(id).lowercased()
        if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
        if let r = s.range(of: #"^[a-z]{2,3}:(?=[a-z][a-z0-9.]*-)"#, options: .regularExpression) {
            s.removeSubrange(r)
        }
        if let r = s.range(of: #"(-20\d{6}|-20\d\d-\d\d-\d\d|@20\d{6}|-(0[1-9]|1[0-2])(0[1-9]|[12]\d|3[01]))$"#,
                           options: .regularExpression) {
            s.removeSubrange(r)
        }
        if let r = s.range(of: "-latest$", options: .regularExpression) { s.removeSubrange(r) }
        return s.replacingOccurrences(of: #"(?<=\d)\.(?=\d)"#, with: "-", options: .regularExpression)
    }

    /// Exact-ID mode key: trimmed, case kept.
    static func exactModelKey(_ id: String) -> String { trimASCII(id) }

    /// Order by Unicode code points (spec §6.3, §8.4), not Swift's String order.
    static func codepointLess(_ a: String, _ b: String) -> Bool {
        a.unicodeScalars.map(\.value).lexicographicallyPrecedes(b.unicodeScalars.map(\.value))
    }
}

/// One stored assistant row, as the query returns it.
struct UsageRow {
    /// Epoch milliseconds (iOS stores REAL seconds; round(sec × 1000)).
    var atMs: Int64
    var sessionId: String
    var modelId: String?
    /// The session's model, for rows written before the per-message snapshot.
    var sessionModelId: String?
    var modelDisplayName: String?
    var providerType: String?
    var providerInstanceId: String?
    /// The raw `token_usage` column; nil = NULL.
    var usageText: String?
}

enum UsageRange: String { case today, last7Days, last30Days, all }
enum UsageGroupBy: String { case provider, model }

struct UsageQuery {
    var range: UsageRange
    var timeZone: TimeZone
    var now: Date
    var groupBy: UsageGroupBy = .provider
    var exactModelId = false
    /// Current provider instances: id → (type rawValue, display name).
    var liveInstances: [String: (type: String, name: String)] = [:]
    /// Current model entries in configuration order: (model id, type rawValue).
    var liveModels: [(id: String, type: String)] = []
    /// 1 = Sunday … 7 = Saturday (Calendar.firstWeekday).
    var firstWeekday = Calendar.current.firstWeekday
}

struct UsageGroup {
    var key: String
    /// nil = the UI's "unknown" / "removed" / "not recorded" label.
    var label: String?
    var total: Int64
    var hitNum: Int64
    var hitDen: Int64
    var hitRate: Double? { hitDen > 0 ? Double(hitNum) / Double(hitDen) : nil }
    /// Model view only: every raw id merged into this group.
    var rawIds: [String]?
    /// Present only when there are 2 or more child keys.
    var children: [UsageGroup] = []
}

struct UsageReport {
    struct Totals {
        var input: Int64 = 0, cacheRead: Int64 = 0, cacheWrite: Int64 = 0, output: Int64 = 0
        var reasoning: Int64? = nil
        var reasoningComplete = false
        var hitNum: Int64 = 0, hitDen: Int64 = 0
        var cacheBasis: Double? = nil
        var total: Int64 { input + cacheRead + cacheWrite + output }
        /// The "excluding cache reads" figure.
        var nonCached: Int64 { input + cacheWrite + output }
        var hitRate: Double? { hitDen > 0 ? Double(hitNum) / Double(hitDen) : nil }
    }
    struct Skipped: Equatable { var copied = 0, invalid = 0, noUsage = 0 }
    struct Bucket { var start: Date; var total: Int64 }

    /// [start, end) in local midnights; nil for ALL with no counted rows.
    var range: (start: Date, end: Date)?
    /// "hour" | "day" | "week" | "month"; nil with no range.
    var granularity: String?
    var skipped = Skipped()
    var totals = Totals()
    var activeDays = 0
    var sessions = 0
    var calendarDays = 0
    var dailyAvg: Double? { calendarDays > 0 ? Double(totals.total) / Double(calendarDays) : nil }
    var series: [Bucket] = []
    var seriesEnd: Date?
    var groups: [UsageGroup] = []
    /// Rows in range without `scope` (older iOS rows: last request of each
    /// turn only), for the page's footnote.
    var legacyTurnFinalRows = 0
}

enum UsageAggregator {
    private struct Counted {
        let row: UsageRow
        let usage: ParsedStoredUsage
        let order: Int
        let providerType: String
        let modelId: String
        /// UsageMetrics.modelKey(modelId), and the (type, model) cohort -
        /// computed once per row from a per-model memo (four regexes each).
        let mergedKey: String
        let cohort: String
    }

    /// [T-usage-page-perf] Start of a bounded range (today / 7 / 30 days) in
    /// the query's calendar; nil for ALL, which starts at the first counted
    /// row. The store uses it to fetch only rows that can fall in range; the
    /// report still filters exactly.
    static func boundedRangeStart(_ q: UsageQuery) -> Date? {
        let cal = calendar(q)
        let todayStart = cal.startOfDay(for: q.now)
        switch q.range {
        case .today: return todayStart
        case .last7Days: return dayStart(cal, todayStart, plusDays: -6)
        case .last30Days: return dayStart(cal, todayStart, plusDays: -29)
        case .all: return nil
        }
    }

    private static func calendar(_ q: UsageQuery) -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = q.timeZone
        cal.firstWeekday = q.firstWeekday
        return cal
    }

    static func report(rows: [UsageRow], query q: UsageQuery) -> UsageReport {
        var report = UsageReport()
        let cal = calendar(q)

        // [T-usage-page-perf] Per-report memos: a history has thousands of rows
        // but few distinct models, and modelKey runs four regexes; the live
        // model list was scanned linearly per row. Same results, computed once.
        var keyMemo: [String: String] = [:]
        func mergedKey(_ id: String) -> String {
            if let k = keyMemo[id] { return k }
            let k = UsageMetrics.modelKey(id)
            keyMemo[id] = k
            return k
        }
        var liveModelTypes: [String: String] = [:]
        for m in q.liveModels where liveModelTypes[m.id] == nil { liveModelTypes[m.id] = m.type }  // first wins, as first(where:)

        // 1. Parse; copied and invalid rows go before anything else, so they
        //    affect neither the ALL range's start nor the cohorts (spec §5).
        var counted: [Counted] = []
        for (i, row) in rows.enumerated() {
            switch UsageMetrics.parseStored(row.usageText) {
            case .noUsage: report.skipped.noUsage += 1
            case .invalid: report.skipped.invalid += 1
            case .row(let u):
                if u.copied { report.skipped.copied += 1; continue }
                let model = coalescedModel(row)
                let type = resolveProviderType(row, model: model, q, liveModelTypes: liveModelTypes)
                let key = mergedKey(model)
                counted.append(Counted(row: row, usage: u, order: i, providerType: type, modelId: model,
                                       mergedKey: key, cohort: type + "\u{1F}" + key))
            }
        }

        // 2. Range: local midnights, end = tomorrow 00:00 (spec §7.2).
        let todayStart = cal.startOfDay(for: q.now)
        let tomorrow = dayStart(cal, todayStart, plusDays: 1)
        let start: Date?
        switch q.range {
        case .today: start = boundedRangeStart(q); report.calendarDays = 1
        case .last7Days: start = boundedRangeStart(q); report.calendarDays = 7
        case .last30Days: start = boundedRangeStart(q); report.calendarDays = 30
        case .all:
            if let first = counted.map(\.row.atMs).min() {
                let s = cal.startOfDay(for: date(first))
                start = s
                report.calendarDays = (cal.dateComponents([.day], from: s, to: todayStart).day ?? 0) + 1
            } else {
                start = nil
            }
        }
        guard let start else { return report }
        report.range = (start, tomorrow)
        let lo = ms(start), hi = ms(tomorrow)
        let inRange = counted.filter { $0.row.atMs >= lo && $0.row.atMs < hi }

        // 3. Cache-reportable rows (spec §4.4): reported, or has cache numbers,
        //    or an older row whose (type, model) cohort has cache numbers here.
        var cohorts = Set<String>()
        for c in inRange where c.usage.cacheRead + c.usage.cacheWrite > 0 { cohorts.insert(c.cohort) }
        func capable(_ c: Counted) -> Bool {
            if c.usage.cacheReported == true || c.usage.cacheRead + c.usage.cacheWrite > 0 { return true }
            return c.usage.cacheReported == nil && cohorts.contains(c.cohort)
        }

        // 4. Totals.
        var t = UsageReport.Totals()
        var allDen: Int64 = 0
        var outputRows = 0, outputRowsWithReasoning = 0
        var days = Set<DateComponents>(), sessions = Set<String>()
        for c in inRange {
            let u = c.usage
            t.input += Int64(u.input); t.cacheRead += Int64(u.cacheRead)
            t.cacheWrite += Int64(u.cacheWrite); t.output += Int64(u.output)
            allDen += u.inputWithCache
            if let r = u.reasoning { t.reasoning = (t.reasoning ?? 0) + Int64(r) }
            if u.output > 0 {
                outputRows += 1
                if u.reasoning != nil { outputRowsWithReasoning += 1 }
            }
            if capable(c) { t.hitNum += Int64(u.cacheRead); t.hitDen += u.inputWithCache }
            if u.total > 0 {
                days.insert(cal.dateComponents([.year, .month, .day], from: date(c.row.atMs)))
                sessions.insert(c.row.sessionId)
            }
            if u.scope == nil { report.legacyTurnFinalRows += 1 }
        }
        t.reasoningComplete = outputRows > 0 && outputRowsWithReasoning == outputRows
        t.cacheBasis = allDen > 0 ? Double(t.hitDen) / Double(allDen) : nil
        report.totals = t
        report.activeDays = days.count
        report.sessions = sessions.count

        // 5. Series.
        let (granularity, starts, end) = buckets(cal, q.range, start: start, todayStart: todayStart,
                                                 tomorrow: tomorrow, calendarDays: report.calendarDays)
        report.granularity = granularity
        report.seriesEnd = end
        var totals = [Int64](repeating: 0, count: starts.count)
        let startMs = starts.map(ms)
        for c in inRange {
            // Last bucket whose start <= at (buckets cover the whole range).
            var lo = 0, hi = startMs.count - 1, found = -1
            while lo <= hi {
                let mid = (lo + hi) / 2
                if startMs[mid] <= c.row.atMs { found = mid; lo = mid + 1 } else { hi = mid - 1 }
            }
            if found >= 0 { totals[found] += c.usage.total }
        }
        report.series = zip(starts, totals).map { UsageReport.Bucket(start: $0, total: $1) }

        // 6. Groups.
        report.groups = q.groupBy == .provider
            ? providerGroups(inRange, q, capable: capable)
            : modelGroups(inRange, q, capable: capable)
        return report
    }

    // MARK: Helpers

    private static func date(_ ms: Int64) -> Date { Date(timeIntervalSince1970: Double(ms) / 1000) }
    private static func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }

    /// Local midnight `days` calendar days from `day` (never start + n × 86400).
    private static func dayStart(_ cal: Calendar, _ day: Date, plusDays days: Int) -> Date {
        cal.startOfDay(for: cal.date(byAdding: .day, value: days, to: day) ?? day)
    }

    /// COALESCE(message model, session model); a blank value falls through.
    private static func coalescedModel(_ r: UsageRow) -> String {
        for v in [r.modelId, r.sessionModelId] {
            if let v, !UsageMetrics.trimASCII(v).isEmpty { return v }
        }
        return ""
    }

    /// Spec §8.1: snapshot → live instance's type → live model's type → "unknown".
    private static func resolveProviderType(_ r: UsageRow, model: String, _ q: UsageQuery,
                                            liveModelTypes: [String: String]) -> String {
        if let t = r.providerType.map(UsageMetrics.trimASCII), !t.isEmpty { return t }
        if let id = r.providerInstanceId, let inst = q.liveInstances[id] { return inst.type }
        if !model.isEmpty, let type = liveModelTypes[model] { return type }
        return "unknown"
    }

    private static func buckets(_ cal: Calendar, _ range: UsageRange, start: Date, todayStart: Date,
                                tomorrow: Date, calendarDays: Int) -> (String, [Date], Date) {
        func step(_ from: Date, _ unit: Calendar.Component, until end: Date) -> [Date] {
            var out: [Date] = []
            var t = from
            while t < end {
                out.append(t)
                guard let next = cal.date(byAdding: unit, value: 1, to: t), next > t else { break }
                // Days, weeks and months land on a local midnight even across DST.
                t = unit == .hour ? next : cal.startOfDay(for: next)
            }
            return out
        }
        switch range {
        case .today:
            // Hour by hour on the local clock: 23 buckets on a spring-forward
            // day, 25 on a fall-back day (two "01:00"s with different offsets).
            return ("hour", step(start, .hour, until: tomorrow), tomorrow)
        case .last7Days, .last30Days:
            return ("day", step(start, .day, until: tomorrow), tomorrow)
        case .all:
            if calendarDays <= 60 { return ("day", step(start, .day, until: tomorrow), tomorrow) }
            if let w0 = cal.dateInterval(of: .weekOfYear, for: start)?.start,
               let w1 = cal.dateInterval(of: .weekOfYear, for: todayStart)?.end {
                let weeks = step(w0, .weekOfYear, until: w1)
                if weeks.count <= 26 { return ("week", weeks, w1) }
            }
            let m0 = cal.dateInterval(of: .month, for: start)?.start ?? start
            let m1 = cal.dateInterval(of: .month, for: todayStart)?.end ?? tomorrow
            return ("month", step(m0, .month, until: m1), m1)
        }
    }

    /// Total desc, then key by code point; keys in `last` go to the end in the
    /// given order.
    private static func sorted(_ groups: [UsageGroup], last: [String]) -> [UsageGroup] {
        groups.sorted { a, b in
            let ra = last.firstIndex(of: a.key), rb = last.firstIndex(of: b.key)
            if ra != rb { return (ra ?? -1) < (rb ?? -1) }
            if a.total != b.total { return a.total > b.total }
            return UsageMetrics.codepointLess(a.key, b.key)
        }
    }

    private static func sum(_ rows: [Counted], key: String, label: String?,
                            capable: (Counted) -> Bool) -> UsageGroup {
        var g = UsageGroup(key: key, label: label, total: 0, hitNum: 0, hitDen: 0)
        for c in rows {
            g.total += c.usage.total
            if capable(c) { g.hitNum += Int64(c.usage.cacheRead); g.hitDen += c.usage.inputWithCache }
        }
        return g
    }

    private static func providerGroups(_ rows: [Counted], _ q: UsageQuery,
                                       capable: (Counted) -> Bool) -> [UsageGroup] {
        let byType = Dictionary(grouping: rows, by: \.providerType)
        let groups = byType.map { type, members -> UsageGroup in
            var g = sum(members, key: type, label: type == "unknown" ? nil : type, capable: capable)
            // Instance rows (spec §8.2): a live instance by id, every deleted
            // one merged as "removed", no id at all as "unrecorded".
            let byInstance = Dictionary(grouping: members) { c -> String in
                guard let id = c.row.providerInstanceId, !id.isEmpty else { return "unrecorded" }
                return q.liveInstances[id] != nil ? id : "removed"
            }
            if byInstance.count >= 2 {
                g.children = sorted(byInstance.map { key, m in
                    sum(m, key: key, label: q.liveInstances[key]?.name, capable: capable)
                }, last: ["removed", "unrecorded"])
            }
            return g
        }
        return sorted(groups, last: ["unknown"])
    }

    private static func modelGroups(_ rows: [Counted], _ q: UsageQuery,
                                    capable: (Counted) -> Bool) -> [UsageGroup] {
        let byKey = Dictionary(grouping: rows) { c in
            q.exactModelId ? UsageMetrics.exactModelKey(c.modelId) : c.mergedKey
        }
        let groups = byKey.map { key, members -> UsageGroup in
            // Label (spec §6.3): the newest row's display name, else its raw id.
            let newest = members.max { a, b in
                a.row.atMs != b.row.atMs ? a.row.atMs < b.row.atMs : a.order < b.order
            }
            let name = newest?.row.modelDisplayName.map(UsageMetrics.trimASCII) ?? ""
            let raw = newest.map { UsageMetrics.trimASCII($0.modelId) } ?? ""
            var g = sum(members, key: key, label: !name.isEmpty ? name : (!raw.isEmpty ? raw : nil),
                        capable: capable)
            g.rawIds = Set(members.map { UsageMetrics.trimASCII($0.modelId) }.filter { !$0.isEmpty })
                .sorted(by: UsageMetrics.codepointLess)
            let byType = Dictionary(grouping: members, by: \.providerType)
            if byType.count >= 2 {
                g.children = sorted(byType.map { type, m in
                    sum(m, key: type, label: type == "unknown" ? nil : type, capable: capable)
                }, last: ["unknown"])
            }
            return g
        }
        return sorted(groups, last: [""])
    }
}
// END UsageReport
