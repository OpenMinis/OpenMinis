// [T-usage-metrics] Usage statistics, step 1 (iOS): run the shared vectors in
// src/shared/usage/usage_test_vectors.json (44 cases; Android runs the same
// file) against the shipping code, cut out of the app sources:
//   • UsageWire (Providers/LLMTypes.swift): provider usage → five fields and the
//     per-field merge of one request's chunks (parse_provider, P01-P15);
//   • UsageReport (Agent/Chat/ChatStore+UsageStats.swift): lenient stored-row
//     parse (parse_stored, S01-S02), modelKey (model_key, M01) and the report
//     aggregator (report, R01-R26: ranges ending at tomorrow 00:00, DST hour
//     buckets, week/month buckets, cache-reportable rows, copied rows skipped,
//     groups, labels, rawIds, children).
// Every field present in a case's `expected` is compared; hit rates, cache
// basis and daily averages at 6 decimals.
//
// Plus wiring checks in the sources: every tool-loop request row carries its
// own usage, TokenUsage.add merges through UsageMergeState, the providers parse
// through UsageWire, new rows are marked scope "request", copied sessions are
// marked, and the existing usage page skips copied rows and parses leniently.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift UsageMetricsVectorTests.swift`
// or `scripts/ios-unit-tests.sh --no-xctest --standalone 'UsageMetricsVector*'`

import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repoRoot = iosRoot.deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func block(_ s: String, _ name: String) -> String? {
    guard let a = s.range(of: "// BEGIN \(name)\n"), let b = s.range(of: "// END \(name)", range: a.upperBound..<s.endIndex)
    else { return nil }
    return String(s[a.upperBound..<b.lowerBound])
}

let llmTypes = source("Providers/LLMTypes.swift")
let usageStats = source("Agent/Chat/ChatStore+UsageStats.swift")
let vectorsPath = repoRoot.appendingPathComponent("src/shared/usage/usage_test_vectors.json").path
guard let wire = block(llmTypes, "UsageWire"), let report = block(usageStats, "UsageReport") else {
    print("❌ UsageWire / UsageReport block not found"); exit(1)
}
guard FileManager.default.fileExists(atPath: vectorsPath) else { print("❌ vectors not found at \(vectorsPath)"); exit(1) }

let harness = #"""
import Foundation
\#(wire)
\#(report)

// ---- vector runner ----
let data = try! Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
let root = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
let cases = root["cases"] as! [[String: Any]]
let iso = ISO8601DateFormatter()
let isoFrac: ISO8601DateFormatter = { let f = ISO8601DateFormatter(); f.formatOptions.insert(.withFractionalSeconds); return f }()
func date(_ s: String) -> Date { iso.date(from: s) ?? isoFrac.date(from: s)! }
func msOf(_ s: String) -> Int64 { Int64((date(s).timeIntervalSince1970 * 1000).rounded()) }
func msOf(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }
func i64(_ v: Any?) -> Int64? { (v as? NSNumber).map { $0.int64Value } }
func r6(_ x: Double) -> Double { (x * 1_000_000).rounded() / 1_000_000 }
func sameDouble(_ mine: Double?, _ exp: Any?) -> Bool {
    if exp is NSNull || exp == nil { return mine == nil }
    guard let e = (exp as? NSNumber)?.doubleValue, let m = mine else { return false }
    return abs(r6(m) - e) < 1e-9
}
func usageText(_ v: Any?) -> String? {
    if v == nil || v is NSNull { return nil }
    if let s = v as? String { return s }
    return String(data: try! JSONSerialization.data(withJSONObject: v!), encoding: .utf8)
}
var diffs: [String] = []
func expect(_ ok: Bool, _ what: @autoclosure () -> String) { if !ok { diffs.append(what()) } }

func compareGroup(_ g: UsageGroup, _ e: [String: Any], _ path: String) {
    expect(g.key == e["key"] as? String, "\(path).key \(g.key) vs \(e["key"] ?? "nil")")
    if let el = e["label"] { expect(g.label == (el as? String), "\(path).label \(g.label ?? "nil") vs \(el)") }
    if let et = e["total"] { expect(g.total == i64(et), "\(path).total \(g.total) vs \(et)") }
    if let x = e["hitNum"] { expect(g.hitNum == i64(x), "\(path).hitNum \(g.hitNum) vs \(x)") }
    if let x = e["hitDen"] { expect(g.hitDen == i64(x), "\(path).hitDen \(g.hitDen) vs \(x)") }
    if e.keys.contains("hitRate") { expect(sameDouble(g.hitRate, e["hitRate"]), "\(path).hitRate \(String(describing: g.hitRate)) vs \(e["hitRate"]!)") }
    if let raw = e["rawIds"] as? [String] { expect(g.rawIds == raw, "\(path).rawIds \(g.rawIds ?? []) vs \(raw)") }
    let ec = e["children"] as? [[String: Any]] ?? []
    expect(g.children.count == ec.count, "\(path).children count \(g.children.count) vs \(ec.count)")
    for (i, (c, x)) in zip(g.children, ec).enumerated() { compareGroup(c, x, "\(path).children[\(i)]") }
}

var passed = 0, total = 0
var kinds: [String: (Int, Int)] = [:]
for c in cases {
    diffs = []
    let name = c["name"] as! String, kind = c["kind"] as! String
    let records = c["records"] as! [Any]
    let opts = c["options"] as? [String: Any] ?? [:]
    let e = c["expected"] as! [String: Any]
    switch kind {
    case "parse_provider":
        let proto = UsageWire.WireProtocol(rawValue: opts["protocol"] as! String)!
        var st = UsageMergeState()
        for r in records { st.merge(UsageWire.normalize(r as! [String: Any], protocol: proto)) }
        let f = st.final
        for (k, v) in [("input", f.input), ("cacheRead", f.cacheRead), ("cacheWrite", f.cacheWrite), ("output", f.output)] {
            expect(Int64(v) == i64(e[k]), "\(k) \(v) vs \(e[k]!)")
        }
        expect(f.reasoning.map(Int64.init) == i64(e["reasoning"]), "reasoning \(String(describing: f.reasoning)) vs \(e["reasoning"]!)")
        expect(st.cacheReported == (e["cacheReported"] as? Bool), "cacheReported \(st.cacheReported) vs \(e["cacheReported"]!)")
    case "parse_stored":
        let results = e["results"] as! [[String: Any]]
        expect(results.count == records.count, "result count")
        for (i, (r, x)) in zip(records, results).enumerated() {
            let p = UsageMetrics.parseStored(usageText(r))
            guard x["valid"] as? Bool == true else { expect(p == .invalid, "[\(i)] expected invalid, got \(p)"); continue }
            guard case .row(let u) = p else { expect(false, "[\(i)] expected a row, got \(p)"); continue }
            expect(Int64(u.input) == i64(x["input"]) && Int64(u.cacheRead) == i64(x["cacheRead"])
                   && Int64(u.cacheWrite) == i64(x["cacheWrite"]) && Int64(u.output) == i64(x["output"]),
                   "[\(i)] counts \(u)")
            expect(u.reasoning.map(Int64.init) == i64(x["reasoning"]), "[\(i)] reasoning \(String(describing: u.reasoning))")
            expect(u.cacheReported == (x["cacheReported"] as? Bool), "[\(i)] cacheReported \(String(describing: u.cacheReported))")
            expect(u.copied == (x["copied"] as? Bool), "[\(i)] copied \(u.copied)")
        }
    case "model_key":
        for k in e["keys"] as! [[String: String]] {
            let id = k["id"]!
            expect(UsageMetrics.modelKey(id) == k["key"], "modelKey(\(id)) = \(UsageMetrics.modelKey(id)) vs \(k["key"]!)")
            expect(UsageMetrics.exactModelKey(id) == k["exactKey"], "exactKey(\(id)) = \(UsageMetrics.exactModelKey(id))")
        }
    default:
        let rows = (records as! [[String: Any]]).map { r in
            UsageRow(atMs: msOf(r["at"] as! String), sessionId: r["session"] as? String ?? "",
                     modelId: r["modelId"] as? String, sessionModelId: r["sessionModelId"] as? String,
                     modelDisplayName: r["modelDisplayName"] as? String, providerType: r["providerType"] as? String,
                     providerInstanceId: r["providerInstanceId"] as? String, usageText: usageText(r["usage"]))
        }
        let ranges: [String: UsageRange] = ["TODAY": .today, "LAST_7_DAYS": .last7Days, "LAST_30_DAYS": .last30Days, "ALL": .all]
        var q = UsageQuery(range: ranges[opts["range"] as! String]!, timeZone: TimeZone(identifier: opts["timezone"] as! String)!,
                           now: date(opts["now"] as! String))
        q.groupBy = (opts["groupBy"] as? String) == "model" ? .model : .provider
        q.exactModelId = opts["exactModelId"] as? Bool ?? false
        for i in opts["liveInstances"] as? [[String: String]] ?? [] { q.liveInstances[i["id"]!] = (i["providerType"]!, i["name"]!) }
        q.liveModels = (opts["liveModels"] as? [[String: String]] ?? []).map { ($0["id"]!, $0["providerType"]!) }
        let days = ["sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6, "saturday": 7]
        q.firstWeekday = days[(opts["firstWeekday"] as? String) ?? "monday"] ?? 2
        let rep = UsageAggregator.report(rows: rows, query: q)

        if let er = e["range"] as? [String: String] {
            expect(rep.range.map { msOf($0.start) } == msOf(er["start"]!) && rep.range.map { msOf($0.end) } == msOf(er["end"]!),
                   "range \(String(describing: rep.range)) vs \(er)")
        } else { expect(rep.range == nil, "range should be nil") }
        expect(rep.granularity == e["granularity"] as? String, "granularity \(rep.granularity ?? "nil") vs \(e["granularity"]!)")
        let sk = e["skipped"] as! [String: Any]
        expect(rep.skipped == .init(copied: Int(i64(sk["copied"])!), invalid: Int(i64(sk["invalid"])!), noUsage: Int(i64(sk["noUsage"])!)),
               "skipped \(rep.skipped) vs \(sk)")
        let t = e["totals"] as! [String: Any], m = rep.totals
        for (k, v) in [("input", m.input), ("cacheRead", m.cacheRead), ("cacheWrite", m.cacheWrite), ("output", m.output),
                       ("total", m.total), ("nonCached", m.nonCached), ("hitNum", m.hitNum), ("hitDen", m.hitDen)] {
            expect(v == i64(t[k]), "totals.\(k) \(v) vs \(t[k]!)")
        }
        expect(m.reasoning == i64(t["reasoning"]), "totals.reasoning \(String(describing: m.reasoning)) vs \(t["reasoning"]!)")
        expect(m.reasoningComplete == t["reasoningComplete"] as? Bool, "totals.reasoningComplete \(m.reasoningComplete)")
        expect(sameDouble(m.hitRate, t["hitRate"]), "totals.hitRate \(String(describing: m.hitRate)) vs \(t["hitRate"]!)")
        expect(sameDouble(m.cacheBasis, t["cacheBasis"]), "totals.cacheBasis \(String(describing: m.cacheBasis)) vs \(t["cacheBasis"]!)")
        expect(Int64(rep.activeDays) == i64(e["activeDays"]), "activeDays \(rep.activeDays) vs \(e["activeDays"]!)")
        expect(Int64(rep.sessions) == i64(e["sessions"]), "sessions \(rep.sessions) vs \(e["sessions"]!)")
        expect(Int64(rep.calendarDays) == i64(e["calendarDays"]), "calendarDays \(rep.calendarDays) vs \(e["calendarDays"]!)")
        expect(sameDouble(rep.dailyAvg, e["dailyAvg"]), "dailyAvg \(String(describing: rep.dailyAvg)) vs \(e["dailyAvg"]!)")
        let es = e["series"] as! [[String: Any]]
        expect(rep.series.count == es.count, "series count \(rep.series.count) vs \(es.count)")
        for (i, (b, x)) in zip(rep.series, es).enumerated() {
            expect(msOf(b.start) == msOf(x["start"] as! String) && b.total == i64(x["total"]),
                   "series[\(i)] \(iso.string(from: b.start))=\(b.total) vs \(x["start"]!)=\(x["total"]!)")
        }
        if let se = e["seriesEnd"] as? String { expect(rep.seriesEnd.map(msOf) == msOf(se), "seriesEnd") }
        else { expect(rep.seriesEnd == nil, "seriesEnd should be nil") }
        let eg = e["groups"] as! [[String: Any]]
        expect(rep.groups.count == eg.count, "group count \(rep.groups.count) vs \(eg.count): \(rep.groups.map(\.key))")
        for (i, (g, x)) in zip(rep.groups, eg).enumerated() { compareGroup(g, x, "groups[\(i)]") }
    }
    total += 1
    var k = kinds[kind] ?? (0, 0); k.1 += 1
    if diffs.isEmpty { passed += 1; k.0 += 1; print("PASS \(name)") }
    else { print("FAIL \(name)"); for d in diffs.prefix(8) { print("     \(d)") } }
    kinds[kind] = k
}
for (k, v) in kinds.sorted(by: { $0.key < $1.key }) { print("KIND \(k) \(v.0)/\(v.1)") }
// [FIX-261029-07] GH #504: Azure Responses reports the cache write inside
// input_tokens. Kept out of the shared vectors file (not in git yet).
func responses(_ u: [String: Any]) -> UsageChunk { UsageWire.normalize(u, protocol: .openAIResponses) }
let azureWrite = responses(["input_tokens": 2963, "output_tokens": 5,
                            "input_tokens_details": ["cached_tokens": 0, "cache_write_tokens": 2960]])
print("EXTRA \(azureWrite.input == 3 && azureWrite.cacheRead == 0 && azureWrite.cacheWrite == 2960 && azureWrite.cacheReported ? "ok" : "fail") Azure write request: 3 fresh, 0 read, 2960 written")
let azureHit = responses(["input_tokens": 2963, "output_tokens": 5,
                          "input_tokens_details": ["cached_tokens": 2948, "cache_write_tokens": 12]])
print("EXTRA \(azureHit.input == 3 && azureHit.cacheRead == 2948 && azureHit.cacheWrite == 12 ? "ok" : "fail") Azure hit request: 3 fresh, 2948 read, 12 written")
let officialOpenAI = responses(["input_tokens": 1000, "input_tokens_details": ["cached_tokens": 600]])
print("EXTRA \(officialOpenAI.input == 400 && officialOpenAI.cacheRead == 600 && officialOpenAI.cacheWrite == nil ? "ok" : "fail") no write field: unchanged (400 fresh, no write)")
let writeOnly = responses(["input_tokens": 100, "input_tokens_details": ["cache_write_tokens": 100]])
print("EXTRA \(writeOnly.input == 0 && writeOnly.cacheWrite == 100 && writeOnly.cacheReported ? "ok" : "fail") a write alone marks the cache reported")
print("RESULT \(passed)/\(total)")
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("usagevec_\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { if ProcessInfo.processInfo.environment["KEEP_HARNESS"] == nil { try? FileManager.default.removeItem(at: tmp) } }
let mainFile = tmp.appendingPathComponent("main.swift")
try? harness.write(to: mainFile, atomically: true, encoding: .utf8)
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", mainFile.path, vectorsPath]
let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
try? p.run()
let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
p.waitUntilExit()
guard p.terminationStatus == 0, let resultLine = output.split(separator: "\n").last(where: { $0.hasPrefix("RESULT ") }) else {
    print("❌ harness failed\n\(output)"); exit(1)
}

print("1. Shared vectors (src/shared/usage/usage_test_vectors.json)")
for line in output.split(separator: "\n") {
    if line.hasPrefix("FAIL ") || line.hasPrefix("     ") { print("    \(line)") }
}
for line in output.split(separator: "\n") where line.hasPrefix("KIND ") {
    let parts = line.split(separator: " ")
    let nums = parts[2].split(separator: "/")
    check("\(parts[1]): \(parts[2]) vectors pass", nums[0] == nums[1])
}
for line in output.split(separator: "\n") where line.hasPrefix("EXTRA ") {
    let rest = line.dropFirst(6)
    check(String(rest.drop(while: { $0 != " " }).dropFirst()), rest.hasPrefix("ok"))
}
let counts = resultLine.dropFirst(7).split(separator: "/")
check("all \(counts[1]) vectors pass (\(counts[0]) passed)", counts[0] == counts[1] && counts[1] == "44")

print("\n2. Wiring in the app sources")
let loop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")
let persistence = source("Agent/Chat/AIChatViewModel+Persistence.swift")
let chatModels = source("Agent/Chat/ChatModels.swift")
let storeModels = source("Agent/Chat/ChatStoreModels.swift")
let fork = source("Agent/Session/SessionForkManager.swift")
check("every tool-loop request row carries its own usage (not only the final reply)",
      loop.contains("let deferredAssistantRaw = await buildRawMessage(assistantMessage,\n                                                             tokenUsage: turnUsage.usageReceived ? turnUsage : nil,"))
check("the final reply row still carries the last request's usage",
      loop.contains("persistAgentMessage(assistantMessage, tokenUsage: turnUsage,"))
check("TokenUsage.add merges field by field through UsageMergeState",
      chatModels.contains("wire.merge(chunk)") && chatModels.contains("latestContextTokens = f.input + f.cacheRead + f.cacheWrite")
      && !chatModels.contains("cacheCreationTokens = (u.cacheCreationInputTokens ?? 0)"))
check("Anthropic keeps absent fields absent (a delta with only output cannot clear the cache)",
      source("Providers/Anthropic/AnthropicProvider.swift").contains("input: inputTokens, cacheRead: cacheReadInputTokens,"))
let agent = source("Providers/OpenAI/OpenAIAgentProvider.swift"), openai = source("Providers/OpenAI/OpenAIProvider.swift")
check("OpenAI Chat (agent + plain) parse through UsageWire (DeepSeek max, OpenRouter cache write)",
      agent.contains("UsageWire.normalize(usage, protocol: .openAIChat)") && openai.contains("UsageWire.normalize(usage, protocol: .openAIChat)"))
check("OpenAI Responses (agent + plain) parse through UsageWire",
      agent.contains("UsageWire.normalize(usage, protocol: .openAIResponses)") && openai.contains("UsageWire.normalize(usage, protocol: .openAIResponses)"))
check("Gemini parses through UsageWire",
      source("Providers/Gemini/GeminiProvider.swift").contains("LLMUsage(UsageWire.normalize(usage, protocol: .gemini))"))
check("new rows are written with scope \"request\", cacheReported and reasoningTokens",
      persistence.contains("scope: \"request\"") && persistence.contains("cacheReported: $0.cacheReported")
      && persistence.contains("reasoningTokens: $0.reasoningTokens"))
check("StoredTokenUsage carries the four append-only keys",
      ["var reasoningTokens: Int? = nil", "var cacheReported: Bool? = nil", "var scope: String? = nil", "var copied: Bool? = nil"]
        .allSatisfy(storeModels.contains))
check("both session-copy paths mark copied usage",
      fork.components(separatedBy: "tokenUsage: msg.tokenUsage.map(StoredTokenUsage.markedCopied),").count == 3
      && !fork.contains("tokenUsage: msg.tokenUsage,"))
check("the existing usage page parses leniently and skips copied rows",
      usageStats.contains("guard case .row(let parsed) = UsageMetrics.parseStored(usageStr), !parsed.copied else {")
      && !usageStats.contains("try? JSONDecoder().decode(StoredTokenUsage.self, from: usageData)"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
