#!/usr/bin/env swift
// [#475] The v1ZoneDelete safeguard's cloud count.
//
// GitHub #475 (1.15 build 16, production iCloud): the migration stopped at
// v1ZoneDelete, Continue re-paused it in 0.13 s, 56 times. countCloudSessionsV2
// queried SessionV2 with TRUEPREDICATE, which CloudKit compiles against
// `recordName`; production does not index it, so every attempt failed with
// "Field 'recordName' is not marked queryable". Every failure was logged as
// "likely throttled" and deferred, the sheet said "no progress for 30 minutes",
// and the query only ever read its first page.
//
//   [1] The shipping logic (BEGIN/END CloudSessionCountLogic, plus the
//       MigrationError enum) compiled and driven without CloudKit: error
//       classes, paging, the page cap, and the safeguard's decision - a failed,
//       partial or low count never reaches the delete.
//   [2] Source guards for the wiring: the query uses updatedAt and follows the
//       cursor, each decision throws what it should, a terminal error stops at
//       once, the sheet's text follows the reason, the strings are translated.
//
// Run: swift CloudSessionCountTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}

let engine = source("Agent/Sync/V2/MigrationEngine.swift")
guard let logic = between(engine, "// BEGIN CloudSessionCountLogic", "// END CloudSessionCountLogic"),
      let errorEnum = between(engine, "\nenum MigrationError: Error, LocalizedError {", "\n}\n") else {
    print("❌ CloudSessionCountLogic block or MigrationError not found"); exit(1)
}

let harness = #"""
func out(_ k: String, _ v: Any) { print("R \(k)=\(v)") }
struct FakeError: Error { let code: Int; let text: String }
let describe: (Error) -> (code: Int, reason: String) = { e in
    guard let f = e as? FakeError else { return (CloudSessionCount.nonCloudKitCode, "\(e)") }
    return (f.code, f.text)
}
/// Serves `pages`; throws `error` when asked for page `failAt`.
func serve(_ pages: [Int], failAt: Int? = nil, error: FakeError? = nil, maxPages: Int = CloudSessionCount.maxPages,
           endless: Bool = false) async -> (CloudSessionCount.Outcome, Int) {
    var calls = 0
    let o = await CloudSessionCount.count(maxPages: maxPages, fetchPage: { i in
        calls += 1
        if let failAt, i == failAt, let error { throw error }
        if endless { return .init(count: 100, hasMore: true) }
        return .init(count: pages[i], hasMore: i < pages.count - 1)
    }, describe: describe)
    return (o, calls)
}

@main struct Main { static func main() async {
    // Error classes.
    for (name, code) in [("invalidArguments", 12), ("badContainer", 5), ("permissionFailure", 10),
                         ("notAuthenticated", 9), ("missingEntitlement", 8), ("badDatabase", 24),
                         ("requestRateLimited", 7), ("zoneBusy", 23), ("serviceUnavailable", 6),
                         ("networkUnavailable", 3), ("networkFailure", 4), ("internalError", 1),
                         ("zoneNotFound", 26), ("unknownItem", 11), ("nonCloudKit", -1), ("future99", 99)] {
        out("class.\(name)", CloudSessionCount.classify(code: code))
        out("name.\(name)", CloudSessionCount.codeName(code))
    }

    // Paging.
    var (o, calls) = await serve([37])
    out("one.page", o); out("one.calls", calls)
    (o, calls) = await serve([400, 400, 17])
    out("three.pages", o); out("three.calls", calls)
    (o, calls) = await serve([], maxPages: 5, endless: true)
    out("cap", o); out("cap.calls", calls)
    (o, calls) = await serve([400, 400], failAt: 0,
                             error: FakeError(code: 12, text: "Field 'recordName' is not marked queryable"))
    out("notQueryable", o); out("notQueryable.calls", calls)
    (o, _) = await serve([400, 400, 400], failAt: 1, error: FakeError(code: 7, text: "Request rate limited"))
    out("throttledPage2", o)
    (o, _) = await serve([400], failAt: 0, error: FakeError(code: 26, text: "Zone not found"))
    out("zoneGone", o)
    (o, _) = await serve([400], failAt: 0, error: FakeError(code: 10, text: String(repeating: "x", count: 400) + "\nsecond line"))
    if case .permanent(_, let r) = o { out("longReason.len", r.count); out("longReason.multiline", r.contains("\n")) }

    // Decisions.
    func d(_ local: Int, _ o: CloudSessionCount.Outcome) -> CloudSessionCount.Decision {
        CloudSessionCount.decide(localSessions: local, outcome: o)
    }
    out("d.full", d(12, .counted(12)))
    out("d.half", d(12, .counted(6)))
    out("d.low", d(12, .counted(5)))
    out("d.reporter", d(120, .counted(0)))
    out("d.oneLocal", d(1, .counted(0)))
    out("d.permanent", d(12, .permanent(code: 12, reason: "Field 'recordName' is not marked queryable")))
    out("d.transient", d(12, .transient(code: 7, reason: "rate limited")))
    out("d.incomplete", d(12, .incomplete(atLeast: 50_000, pages: 500)))
    var deletes = 0
    for local in [0, 1, 2, 10, 120, 100_000] {
        for oc in [CloudSessionCount.Outcome.transient(code: 7, reason: ""), .permanent(code: 12, reason: ""),
                   .permanent(code: 5, reason: ""), .incomplete(atLeast: 1_000_000, pages: 500)] {
            if d(local, oc) == .delete { deletes += 1 }
        }
    }
    out("d.nonCountDeletes", deletes)

    // Sheet text.
    out("kind.v1", CloudSessionCount.suspendKind(reason: "phase=v1ZoneDelete remaining=120"))
    out("kind.v2", CloudSessionCount.suspendKind(reason: "phase=v2InitialPush remaining=5000"))
    out("kind.nil", CloudSessionCount.suspendKind(reason: nil))

    // The error the phase throws.
    let stop = MigrationError.cloudCountFailed(code: "invalidArguments", reason: "Field 'recordName' is not marked queryable")
    let text = stop.errorDescription ?? ""
    out("err.terminal", stop.isTerminal)
    out("err.deferredTerminal", MigrationError.deferredUntilNextLaunch(remaining: 3).isTerminal)
    out("err.safeguardTerminal", MigrationError.v1FetchFailed(reason: "x").isTerminal)
    out("err.isCountFailure", CloudSessionCount.isCountFailure(text))
    out("err.otherIsCountFailure", CloudSessionCount.isCountFailure(MigrationError.v1FetchFailed(reason: "x").errorDescription))
    out("err.saysDeferred", text.contains("Deferred") || text.contains("Initial push did not drain"))
    out("err.namesCause", text.contains("invalidArguments") && text.contains("not marked queryable"))
}}
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cloudcount_\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let mainFile = tmp.appendingPathComponent("main.swift")
try? ("import Foundation\n" + logic + "\nenum MigrationError: Error, LocalizedError {" + errorEnum + "\n}\n" + harness)
    .write(to: mainFile, atomically: true, encoding: .utf8)
let exe = tmp.appendingPathComponent("t").path
let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", "-swift-version", "5", "-parse-as-library", mainFile.path, "-o", exe])
guard cs == 0 else { print("❌ compile failed\n\(cout)"); exit(1) }
let (_, rout) = run(exe, [])
var r: [String: String] = [:]
for line in rout.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}

print("1. Error classes")
check("invalidArguments ('not marked queryable') is permanent", r["class.invalidArguments"] == "permanent")
for n in ["badContainer", "permissionFailure", "notAuthenticated", "missingEntitlement", "badDatabase"] {
    check("\(n) is permanent", r["class.\(n)"] == "permanent")
}
for n in ["requestRateLimited", "zoneBusy", "serviceUnavailable", "networkUnavailable", "networkFailure", "internalError", "nonCloudKit"] {
    check("\(n) is temporary", r["class.\(n)"] == "transient")
}
check("zoneNotFound / unknownItem are a real zero", r["class.zoneNotFound"] == "absent" && r["class.unknownItem"] == "absent")
check("an unknown future code is permanent, so it cannot defer forever", r["class.future99"] == "permanent")
check("logs name the code", r["name.invalidArguments"] == "invalidArguments" && r["name.requestRateLimited"] == "requestRateLimited"
      && r["name.future99"] == "code99")

print("\n2. Paging")
check("one page: its count", r["one.page"] == "counted(37)" && r["one.calls"] == "1")
check("three pages are added up (the old query stopped at the first)", r["three.pages"] == "counted(817)" && r["three.calls"] == "3")
check("page cap: stops after maxPages and is NOT a full count",
      r["cap"] == "incomplete(atLeast: 500, pages: 5)" && r["cap.calls"] == "5")
check("#475's error: permanent, with its text, no further pages",
      r["notQueryable"] == "permanent(code: 12, reason: \"Field \\'recordName\\' is not marked queryable\")"
      && r["notQueryable.calls"] == "1")
check("rate limit on a later page: temporary, not a partial count",
      r["throttledPage2"] == "transient(code: 7, reason: \"Request rate limited\")")
check("zone gone: counted as 0", r["zoneGone"] == "counted(0)")
check("error text is one bounded line", r["longReason.len"] == "161" && r["longReason.multiline"] == "false")

print("\n3. The safeguard's decision")
check("full count >= half the local sessions: delete", r["d.full"] == "delete" && r["d.half"] == "delete")
check("C4 still trips below half", r["d.low"] == "safeguardTripped(cloud: 5, minimum: 6)")
check("the reporter's case once the query works (nothing uploaded): trips, v1 kept",
      r["d.reporter"] == "safeguardTripped(cloud: 0, minimum: 60)")
check("threshold unchanged for one local session (min 0)", r["d.oneLocal"] == "delete")
check("permanent error: stop with its cause",
      r["d.permanent"] == "stop(code: 12, reason: \"Field \\'recordName\\' is not marked queryable\")")
check("temporary error: suspend", r["d.transient"] == "suspend(code: 7, reason: \"rate limited\")")
check("page cap, however many counted: stop, not delete", (r["d.incomplete"] ?? "").hasPrefix("stop("))
check("no failed or partial count ever reaches the delete (24 combinations)", r["d.nonCountDeletes"] == "0")

print("\n4. Sheet text and the error")
check("v1ZoneDelete suspension is not called '30 minutes without progress'", r["kind.v1"] == "cloudCountUnconfirmed")
check("Phase 3 and older reasons keep the 30-minute text", r["kind.v2"] == "noProgress" && r["kind.nil"] == "noProgress")
check("the count failure is terminal; deferral and the C4 trip are not",
      r["err.terminal"] == "true" && r["err.deferredTerminal"] == "false" && r["err.safeguardTerminal"] == "false")
check("the sheet recognises it, and only it", r["err.isCountFailure"] == "true" && r["err.otherIsCountFailure"] == "false")
check("its text avoids 'Deferred' (legacy auto-recovery would un-fail it) and names the cause",
      r["err.saysDeferred"] == "false" && r["err.namesCause"] == "true")

print("\n5. Wiring")
let counter = between(engine, "private static func countCloudSessionsV2() async -> CloudSessionCount.Outcome {", "\n    }\n") ?? ""
check("the query names updatedAt, never TRUEPREDICATE",
      counter.contains("NSPredicate(format: \"updatedAt > %@\", epoch as NSDate)") && !engine.contains("NSPredicate(value: true))\n        do {"))
check("…and follows the cursor through CloudSessionCount.count",
      counter.contains("continuingMatchFrom: cur") && counter.contains("cursor = resp.queryCursor")
      && counter.contains("await CloudSessionCount.count("))
check("SessionV2 records carry updatedAt", source("Agent/Sync/V2/SyncedTypes.swift").contains("\\SyncedSession.updatedAt"))
let phase = between(engine, "private func phaseV1ZoneDelete(_ s: inout MigrationState) async throws {", "\n    }\n") ?? ""
let afterShortcut = phase.components(separatedBy: "switch CloudSessionCount.decide(localSessions: localSessions, outcome: outcome) {").last ?? ""
check("the phase decides through CloudSessionCount.decide", phase.contains("switch CloudSessionCount.decide("))
check("suspend -> deferral, stop -> cloudCountFailed, trip -> v1FetchFailed",
      afterShortcut.contains("case .suspend(let code, let reason):")
      && afterShortcut.contains("throw MigrationError.deferredUntilNextLaunch(remaining: localSessions)")
      && afterShortcut.contains("throw MigrationError.cloudCountFailed(")
      && afterShortcut.contains("throw MigrationError.v1FetchFailed(reason: \"v2 cloud count"))
check("one delete after the decision, reached only by falling out of `case .delete`",
      afterShortcut.components(separatedBy: "deleteOwnZone(").count - 1 == 1
      && (afterShortcut.range(of: "case .delete:")?.lowerBound ?? afterShortcut.endIndex)
         < (afterShortcut.range(of: "deleteOwnZone(")?.lowerBound ?? afterShortcut.startIndex))
check("no log claims 'likely throttled' any more", !engine.contains("— likely throttled)"))
check("a terminal error stops without the backoff attempts",
      engine.contains("if mErr.isTerminal { state.phaseFailureCount = max(state.phaseFailureCount, maxConsecutiveFailures) }"))
let view = source("Views/Sync/SyncMigrationDetailView.swift")
let pausedText = "Paused — iCloud is temporarily unavailable, so Minis could not confirm your conversations were uploaded. The old iCloud data is kept. Minis tries again when you come back to the app."
let failedText = "iCloud could not count the conversations already uploaded, so the old iCloud data was not deleted. Retrying will not help until this error is fixed."
check("the sheet picks its paused text by reason",
      view.contains("switch CloudSessionCount.suspendKind(reason: m.suspendedReason) {") && view.contains(pausedText)
      && view.contains("Text(\"Paused — no progress for 30 minutes."))
check("…and explains a stopped count above the raw error",
      view.contains("if CloudSessionCount.isCountFailure(err) {") && view.contains(failedText))
let catalog = source("Localizable.xcstrings")
for key in [pausedText, failedText] {
    let entry = between(catalog, "\"\(key)\" : {", "\n    },\n") ?? ""
    check("translated (zh-Hans, zh-Hant): \(key.prefix(40))…",
          entry.contains("\"zh-Hans\"") && entry.contains("\"zh-Hant\""))
}

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
