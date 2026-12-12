import Foundation

// [FEAT-261107-03] INV-261107-03: the app's side of the crash handler's
// diagnostics (CrashSignalHandler.m DiagCore). The handler can only read
// memory, so the state it writes into the crash context - the last network
// teardowns, the network environment, a few gauges - is kept current here,
// where it changes, and the canaries are checked at a few cheap moments so a
// wipe gets a time in the always-on log instead of surfacing later as an
// unrelated crash. Nothing here runs on a request's hot path except a relaxed
// atomic store; nothing changes when or how anything is cancelled.
enum CrashDiagState {
    private static let logger = AppLogger(category: "DiagCore")

    /// Canary checks from network teardowns: at most one every this many ms.
    static let netCheckIntervalMs: Int64 = 10_000

    /// A network teardown / cancel / failure line (NetCancelLog), into the
    /// handler's ring of the last 32; then a canary check, at most every 10 s.
    static func noteNetEvent(_ line: String) {
        line.withCString { minis_diag_net_event($0) }
        minis_diag_gauge_set(.teardownMs, unixMs())   // [FEAT-261107-06]
        checkCanaries(reason: "net", minIntervalMs: netCheckIntervalMs)
    }

    // MARK: [FEAT-261107-06] Timing for the crash context (INV-261107-05)
    //
    // The handler turns these into "[net-timing] path_ago_ms=... gate_run_ago_ms=...
    // teardown_ago_ms=..." against the crash time: 11-07 14:18 had to be pieced
    // together from three logs to find the gate run 5 ms before the abort.

    /// The cancel gate ran an operation.
    static func noteGateRun() {
        minis_diag_gauge_set(.gateRunMs, unixMs())
    }

    /// A network path update (every one, not only those whose summary changed).
    static func notePathUpdate(flipsLastMinute: Int) {
        minis_diag_gauge_set(.pathChangeMs, unixMs())
        minis_diag_gauge_set(.pathFlips60, Int64(flipsLastMinute))
    }

    private static func unixMs() -> Int64 {
        Int64((Date().timeIntervalSince1970 * 1000).rounded())
    }

    /// The app moved between active / inactive / background.
    static func noteAppState(_ state: String) {
        minis_diag_gauge_set(.appState, appStateCode(state))
        checkCanaries(reason: "app.\(state)", minIntervalMs: 0)
    }

    /// The network environment changed (NetTrail's path monitor, its queue).
    static func noteNetEnvironment(_ line: String) {
        line.withCString { minis_diag_set_net_env($0) }
        ISHDiagLog.shared.note("[NetEnv] \(line)")
    }

    /// Checks the canaries and TLV descriptors; logs only when what is
    /// damaged changed since the last report.
    static func checkCanaries(reason: String, minIntervalMs: Int64) {
        guard let report = minis_canary_check_report(minIntervalMs) else { return }
        let text = report.trimmingCharacters(in: .newlines)
        logger.error("⚠️ canary report (\(reason)):\n\(text)")
        for line in text.split(separator: "\n") {
            ISHDiagLog.shared.note("\(line) why=\(reason)")
        }
        CrashBreadcrumbs.record("canary", detail: "\(reason) \(text.prefix(100))")
    }

    // BEGIN CrashDiagStateFormat (PC0DiagTests compiles this block)
    /// The gauge value of an app state name (NetCancelLog.appState).
    static func appStateCode(_ state: String) -> Int64 {
        switch state {
        case "active": return 1
        case "inactive": return 2
        case "background": return 3
        default: return 0
        }
    }

    /// The cancel gate's queue depth from one of its breadcrumb lines
    /// ("[CancelGate] run #3 src=... depth=2 held=..."), or nil.
    static func gateDepth(fromBreadcrumb line: String) -> Int64? {
        guard let r = line.range(of: " depth=") else { return nil }
        let digits = line[r.upperBound...].prefix { $0.isNumber }
        return Int64(digits)
    }

    /// [FEAT-261107-06] "run" / "hold" / "defer" / "trigger" for the cancel gate lines
    /// that go into the crash breadcrumbs; nil for the rest (enqueue).
    static func gateBreadcrumbKind(_ line: String) -> String? {
        guard line.hasPrefix("[CancelGate] ") else { return nil }
        let rest = line.dropFirst("[CancelGate] ".count)
        for kind in ["run", "hold", "defer", "trigger"] where rest.hasPrefix(kind + " ") { return kind }
        return nil
    }

    /// The environment summary for the crash context: NetTrail's path line
    /// plus what no API tells (iCloud Private Relay), at most 127 bytes.
    static func environmentLine(pathLine: String) -> String {
        String("\(pathLine) relay=unknown".utf8.prefix(127)) ?? pathLine
    }
    // END CrashDiagStateFormat
}
