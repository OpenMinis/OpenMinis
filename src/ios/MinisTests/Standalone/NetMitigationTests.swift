// [FEAT-261107-06] (INV-261107-05) The BoringSSL teardown mitigations and
// their logs.
//
// 1. LLMCancelGate's path-quiet rule (block "BEGIN LLMCancelGate"), compiled
//    and run with the real clock and a fake path monitor: a teardown waits
//    while the path changed in the last `pathQuiet`, runs once it is quiet,
//    always runs at `pathDeferCap` even while the path keeps flapping; the
//    breadcrumbs say why. It is always on (no switch).
// 2. NetPathFlips (NetTrail.swift): the 60 s window and the "unstable" rule.
// 3. WarmupPausePolicy (CacheKeepAliveManager.swift): a warm-up is paused in
//    the background or on an unstable path, and given up before the cache
//    would expire.
// 4. Log formats: connection extras, the primary interface label, which gate
//    lines become breadcrumbs.
// 5. CrashReportDedup (CrashReporter.swift): a MetricKit crash diagnostic is
//    merged into the report the launch-marker path already wrote for the
//    same pid; the stale-marker report is classified by its signal.
// 6. Source guards: the wiring that the blocks above cannot see.
//
// Run: swift NetMitigationTests.swift   (needs swiftc; ~6 s)
// MINIS_IOS_ROOT=<dir> points it at another copy of src/ios (fail-before runs).
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    if !cond { failures += 1 }
}

let iosRoot = ProcessInfo.processInfo.environment["MINIS_IOS_ROOT"].map { URL(fileURLWithPath: $0) }
    ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ path: String) -> String { (try? String(contentsOf: iosRoot.appendingPathComponent(path), encoding: .utf8)) ?? "" }
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r1 = s.range(of: a), let r2 = s.range(of: b, range: r1.upperBound..<s.endIndex) else { return nil }
    return String(s[r1.upperBound..<r2.lowerBound])
}
func run(_ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try? p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
}

let gateSrc = source("Agent/Network/LLMCancelGate.swift")
let trailSrc = source("Agent/Network/NetTrail.swift")
let diagSrc = source("Agent/Network/CrashDiagState.swift")
let keepSrc = source("Agent/Background/CacheKeepAliveManager.swift")
let reporterSrc = source("Diagnostics/CrashReporter.swift")

let gateBlock = between(gateSrc, "// BEGIN LLMCancelGate (LLMCancelGateTests compiles this block)", "// END LLMCancelGate") ?? ""
let flipsBlock = between(trailSrc, "// BEGIN NetPathFlips (NetMitigationTests compiles this block)", "// END NetPathFlips") ?? ""
let pathBlock = between(trailSrc, "    // BEGIN pathSummary\n", "    // END pathSummary") ?? ""
let taskBlock = between(trailSrc, "    // BEGIN taskSummary\n", "    // END taskSummary") ?? ""
let diagBlock = between(diagSrc, "    // BEGIN CrashDiagStateFormat (PC0DiagTests compiles this block)", "    // END CrashDiagStateFormat") ?? ""
let warmBlock = between(keepSrc, "// BEGIN WarmupPausePolicy (NetMitigationTests compiles this block)", "// END WarmupPausePolicy") ?? ""
let ishBlock = between(source("Diagnostics/ResourceSampler.swift"), "// BEGIN ISHDiagFormat", "// END ISHDiagFormat") ?? ""
let dedupBlock = between(reporterSrc, "// BEGIN CrashReportDedup (NetMitigationTests compiles this block)", "// END CrashReportDedup") ?? ""

print("▶️  blocks")
check("the gate has the path-quiet rule", gateBlock.contains("static func pathDeferDecision("))
check("NetPathFlips block found", flipsBlock.contains("struct NetPathFlips"))
check("WarmupPausePolicy block found", warmBlock.contains("enum WarmupPausePolicy"))
check("CrashReportDedup block found", dedupBlock.contains("enum CrashReportDedup"))
check("ISHDiagFormat has the crash tail helpers", ishBlock.contains("static func crashTail(") && ishBlock.contains("[net-timing]"))
check("connectionExtras / primaryLabel / gateBreadcrumbKind found",
      taskBlock.contains("static func connectionExtras(") && pathBlock.contains("static func primaryLabel(")
      && diagBlock.contains("static func gateBreadcrumbKind("))

let allBlocksFound = failures == 0
let program = """
import Foundation
import Network
\(gateBlock)
extension LLMCancelGate { static func defaultBreadcrumb(_ line: String) {} }
enum CrashBreadcrumbs { static func hash8(_ value: String) -> String { "00000000" } }
enum NetTrail {
\(pathBlock)
\(taskBlock)
}
enum CrashDiagState {
\(diagBlock)
}
\(flipsBlock)
\(warmBlock)
\(dedupBlock)
\(ishBlock)
""" + #"""
func up() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
let lock = NSLock()
var crumbs: [String] = []
var ran: [String: TimeInterval] = [:]
var pathAt: TimeInterval? = nil
func mark(_ s: String) { lock.lock(); ran[s] = up(); lock.unlock() }
func setPath(_ t: TimeInterval?) { lock.lock(); pathAt = t; lock.unlock() }
func pause(_ s: Double) { Thread.sleep(forTimeInterval: s) }
let gate = LLMCancelGate(spacing: 0.05, maxHold: 3.0, pollInterval: 0.02, pathQuiet: 0.3, pathDeferCap: 0.8,
                         label: "mitigation-gate",
                         lastPathChange: { lock.lock(); defer { lock.unlock() }; return pathAt },
                         breadcrumb: { l in lock.lock(); crumbs.append(l); lock.unlock() })
func crumb(_ src: String, _ kind: String) -> String {
    lock.lock(); defer { lock.unlock() }
    return crumbs.first { $0.contains("] \(kind) ") && $0.contains("src=\(src) ") } ?? ""
}

// A. A path update just now: deferred, runs once the path has been quiet 0.3 s.
var t0 = up()
setPath(t0)
gate.enqueue("quiet") { mark("quiet") }
pause(0.7)
print("quiet=\(ran["quiet"].map { $0 - t0 } ?? -1)")
print("quietdefer=\(crumb("quiet", "defer"))")
print("quietrun=\(crumb("quiet", "run"))")

// B. The path keeps changing every 0.1 s: runs at the 0.8 s cap anyway.
t0 = up()
var flapping = true
Thread.detachNewThread { while (lock.withLock { flapping }) { setPath(up()); pause(0.1) } }
pause(0.05)
gate.enqueue("cap") { mark("cap") }
pause(1.3)
lock.withLock { flapping = false }
print("cap=\(ran["cap"].map { $0 - t0 } ?? -1)")
print("caprun=\(crumb("cap", "run"))")

// C. No path update ever: the old behaviour, no defer line.
setPath(nil)
t0 = up()
gate.enqueue("none") { mark("none") }
pause(0.2)
print("none=\(ran["none"].map { $0 - t0 } ?? -1)")
print("nonerun=\(crumb("none", "run"))")
let stats = gate.pathDeferStats
print("stats=\(stats.defers)/\(stats.caps)")

// The pure decision.
typealias D = LLMCancelGate.PathDefer
func dec(_ now: Double, _ at: Double, _ last: Double?) -> D {
    LLMCancelGate.pathDeferDecision(now: now, enqueuedAt: at, lastPathChange: last, quiet: 1.5, cap: 5)
}
print("dec1=\(dec(10, 9, 9.0) == .wait)")         // 1.0 s since the path changed: wait
print("dec2=\(dec(10, 9, 8.4) == .go)")           // 1.6 s: quiet
print("dec3=\(dec(14, 9, 13.9) == .cap)")         // waited 5 s, still flapping: cap
print("dec4=\(dec(100, 0, 99.9) == .cap)")        // never past the cap however long
print("dec6=\(dec(10, 9, nil) == .go)")           // no path monitor yet

// NetPathFlips.
var f = NetPathFlips()
var n = 0
for i in 0..<5 { n = f.note(Double(i) * 10) }      // 0, 10, 20, 30, 40
print("flips5=\(n)")
print("flipsAt65=\(f.count(at: 65))")              // 10..40 left; 0 is 65 s old
print("flipsAt200=\(f.count(at: 200))")
var g = NetPathFlips()
print("calm=\(g.unstableReason(at: 100) ?? "nil")")
_ = g.note(100)
print("settling=\(g.unstableReason(at: 102) ?? "nil")")
print("settled=\(g.unstableReason(at: 106) ?? "nil")")
_ = g.note(110); _ = g.note(130)
print("flap=\(g.unstableReason(at: 150) ?? "nil")")
var h = NetPathFlips(maxKept: 8)
for i in 0..<100 { _ = h.note(Double(i) * 0.01) }
print("bounded=\(h.times.count)")

// WarmupPausePolicy.
typealias W = WarmupPausePolicy
print("w1=\(W.decide(appState: "active", pathUnstable: nil, sinceCacheRefresh: 240, wasPaused: false) == .send)")
print("w2=\(W.decide(appState: "background", pathUnstable: nil, sinceCacheRefresh: 240, wasPaused: false) == .pause("background"))")
print("w3=\(W.decide(appState: "active", pathUnstable: "flap", sinceCacheRefresh: 240, wasPaused: false) == .pause("path-flap"))")
print("w4=\(W.decide(appState: "background", pathUnstable: nil, sinceCacheRefresh: 270, wasPaused: true) == .giveUp("background"))")
print("w6=\(W.decide(appState: "inactive", pathUnstable: nil, sinceCacheRefresh: 290, wasPaused: true) == .giveUp("expired"))")
print("w7=\(W.decide(appState: "active", pathUnstable: nil, sinceCacheRefresh: 260, wasPaused: true) == .send)")
print("w8=\(W.decide(appState: "active", pathUnstable: nil, sinceCacheRefresh: 290, wasPaused: false) == .send)")
// From the first due time (240 s), at most this many 20 s looks before it gives up.
var looks = 0
var since = 240.0
while case .pause = W.decide(appState: "background", pathUnstable: nil, sinceCacheRefresh: since, wasPaused: looks > 0) {
    looks += 1; since += W.recheckInterval
    if looks > 50 { break }
}
print("looks=\(looks)")

// Log formats.
let fs = Date(timeIntervalSince1970: 1000)
print("x1=\(NetTrail.connectionExtras(cellular: true, fetchStart: fs, hsStart: fs.addingTimeInterval(0.035), hsEnd: fs.addingTimeInterval(0.155), localPort: 51234, transactions: 1))")
print("x2=\(NetTrail.connectionExtras(cellular: false, fetchStart: fs, hsStart: fs.addingTimeInterval(0.01), hsEnd: nil, localPort: nil, transactions: 2))")
print("x3=\(NetTrail.connectionExtras(cellular: false, fetchStart: nil, hsStart: nil, hsEnd: nil, localPort: 0, transactions: 1))")
print("p1=\(NetTrail.primaryLabel(type: "other", name: "utun3"))")
print("p2=\(NetTrail.primaryLabel(type: "cell", name: ""))")
print("p3=\(NetTrail.primaryLabel(type: "wifi", name: "en0 x/y.z-very-long-name-here"))")
print("k1=\(CrashDiagState.gateBreadcrumbKind("[CancelGate] run #3 src=a waited=1ms depth=0") ?? "nil")")
print("k2=\(CrashDiagState.gateBreadcrumbKind("[CancelGate] defer src=a depth=1 path_age=5ms defers=1") ?? "nil")")
print("k3=\(CrashDiagState.gateBreadcrumbKind("[CancelGate] enqueue src=a depth=1") ?? "nil")")
print("k4=\(CrashDiagState.gateBreadcrumbKind("[CancelGate] trigger src=stop depth=0") ?? "nil")")
print("k5=\(CrashDiagState.gateBreadcrumbKind("[NetCancel] run x") ?? "nil")")

// CrashReportDedup.
typealias R = CrashReportDedup
let crashAt = 1_794_032_301.0
let entries = [R.Entry(pid: 1200, crashAt: crashAt, file: "crash-20261107-141819.log"),
               R.Entry(pid: 325, crashAt: crashAt - 43_000, file: "crash-20261107-021900.log")]
print("d1=\(R.match(pid: 1200, payloadEnd: crashAt + 150, entries: entries)?.file ?? "nil")")
print("d2=\(R.match(pid: 1201, payloadEnd: crashAt + 150, entries: entries)?.file ?? "nil")")
print("d3=\(R.match(pid: 1200, payloadEnd: crashAt + 3 * 86_400, entries: entries)?.file ?? "nil")")
print("d4=\(R.match(pid: nil, payloadEnd: crashAt, entries: entries)?.file ?? "nil")")
print("d5=\(R.match(pid: 1200, payloadEnd: crashAt - 7200, entries: entries)?.file ?? "nil")")
var kept = entries
for i in 0..<20 { kept = R.adding(R.Entry(pid: Int32(2000 + i), crashAt: crashAt + Double(i), file: "f\(i)"), to: kept) }
print("dkept=\(kept.count) newest=\(kept.last?.pid ?? 0)")
let replaced = R.adding(R.Entry(pid: 1200, crashAt: crashAt + 1, file: "again"), to: entries)
print("dreplace=\(replaced.filter { $0.pid == 1200 }.count) \(replaced.last?.file ?? "")")
let roundTrip = (try? JSONDecoder().decode([R.Entry].self, from: JSONEncoder().encode(entries))) ?? []
print("dcodable=\(roundTrip == entries)")
let ctx = "signal=SIGABRT sig=6 si_code=0 si_addr=0x253f59fd8 sync_fault=0 pc=0x253f59fd8 thread=390040 main=0 time=1794032301.320 via=app\n[ish-diag] thread=\"\""
print("s1=\(R.signalType(context: ctx, crashStack: "", phase: "background") ?? "nil")")
print("s2=\(R.signalType(context: "", crashStack: "", phase: "background") ?? "nil")")
print("s3=\(R.signalType(context: "", crashStack: "Thread 0 Crashed:\n0 Minis 0x1", phase: "active") ?? "nil")")
print("s4=\(R.signalType(context: "[net-pool] acq=0", crashStack: "", phase: "background") ?? "nil")")
// The crashed run's diag-probes tail.
let rot = Data("a1\na2\na3\n".utf8), cur = Data("b1\nb2\n".utf8)
print("t1=\(String(decoding: ISHDiagFormat.crashTail(rotated: rot, current: cur, maxBytes: 100), as: UTF8.self).replacingOccurrences(of: "\n", with: "|"))")
print("t2=\(String(decoding: ISHDiagFormat.crashTail(rotated: rot, current: cur, maxBytes: 7), as: UTF8.self).replacingOccurrences(of: "\n", with: "|"))")
print("t3=\(ISHDiagFormat.crashTail(rotated: Data(), current: Data()).count)")
print("t4=\(ISHDiagFormat.crashTailsToDelete(["diag-probes.crash-20261101-000000.log", "diag-probes.crash-20261107-141821.log", "diag-probes.log", "diag-probes.crash-20261105-120000.log", "diag-probes.crash-20261103-090000.log"]).joined(separator: ","))")
print("t5=\(ISHDiagFormat.previousCrashLines(context: "[net-timing] path_ago_ms=5 path_f60=21 gate_run_ago_ms=5 teardown_ago_ms=812").first ?? "")")
print("s5=\(R.signalTime(context: ctx).map { String(format: "%.3f", $0) } ?? "nil")")
"""#

var v: [String: String] = [:]
if allBlocksFound {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("netmitigation-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("main.swift")
    try? program.write(to: file, atomically: true, encoding: .utf8)
    let exe = dir.appendingPathComponent("t").path
    let (cc, ccOut) = run(["xcrun", "swiftc", "-suppress-warnings", "-o", exe, file.path])
    check("the blocks compile", cc == 0, String(ccOut.prefix(1500)))
    if cc == 0 {
        let out = run([exe]).1
        for line in out.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "=") else { continue }
            v[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
    }
    try? FileManager.default.removeItem(at: dir)
}
func d(_ k: String) -> Double { Double(v[k] ?? "") ?? -1 }

print("▶️  1. the cancel gate's path-quiet rule (real clock, fake path monitor)")
check("a path update just now defers the teardown", d("quiet") >= 0.29, "\(d("quiet"))")
check("...and it runs once the path has been quiet for pathQuiet", d("quiet") >= 0 && d("quiet") < 0.5, "\(d("quiet"))")
check("the defer is logged once with the path age",
      (v["quietdefer"] ?? "").range(of: #"^\[CancelGate\] defer src=quiet depth=\d+ path_age=\d+ms defers=1$"#, options: .regularExpression) != nil,
      v["quietdefer"] ?? "")
check("the run line says how long and why it was released",
      (v["quietrun"] ?? "").range(of: #"src=quiet waited=\d+ms depth=\d+ deferred=\d+ms why=quiet defers=1 caps=0$"#, options: .regularExpression) != nil,
      v["quietrun"] ?? "")
check("a path that never settles still gets its teardown at the cap", d("cap") >= 0.75 && d("cap") < 1.0, "\(d("cap"))")
check("...logged as why=cap", (v["caprun"] ?? "").contains(" why=cap defers=2 caps=1"), v["caprun"] ?? "")
check("no path update ever: runs at once, old run line",
      d("none") >= 0 && d("none") < 0.1
      && (v["nonerun"] ?? "").range(of: #"src=none waited=\d+ms depth=\d+$"#, options: .regularExpression) != nil,
      "\(d("none")) \(v["nonerun"] ?? "")")
check("counters: 2 deferred, 1 at the cap", v["stats"] == "2/1", v["stats"] ?? "?")
check("decision: wait inside the quiet window", v["dec1"] == "true")
check("decision: go once quiet", v["dec2"] == "true")
check("decision: cap at 5 s", v["dec3"] == "true" && v["dec4"] == "true")
check("decision: no path monitor yet -> go", v["dec6"] == "true")

print("▶️  2. NetPathFlips")
check("five updates in 40 s are five in the minute", v["flips5"] == "5", v["flips5"] ?? "?")
check("an update older than 60 s leaves the window", v["flipsAt65"] == "4", v["flipsAt65"] ?? "?")
check("all gone after a quiet minute", v["flipsAt200"] == "0", v["flipsAt200"] ?? "?")
check("no update: calm", v["calm"] == "nil", v["calm"] ?? "?")
check("an update 2 s ago: settling; 6 s ago: calm", v["settling"] == "settling" && v["settled"] == "nil",
      "\(v["settling"] ?? "?") \(v["settled"] ?? "?")")
check("3 updates in a minute: flap", v["flap"] == "flap", v["flap"] ?? "?")
check("a storm keeps at most maxKept times", v["bounded"] == "8", v["bounded"] ?? "?")

print("▶️  3. WarmupPausePolicy")
check("foreground, calm path: sent", v["w1"] == "true")
check("background: paused", v["w2"] == "true")
check("flapping path: paused", v["w3"] == "true")
check("background too close to the cache expiry: given up", v["w4"] == "true")
check("calm again but the cache is about to expire: given up", v["w6"] == "true")
check("calm again in time: sent", v["w7"] == "true")
check("never paused: the old timing is untouched", v["w8"] == "true")
check("from the 4-minute due time, at most 2 rechecks before giving up", v["looks"] == "2", v["looks"] ?? "?")

print("▶️  4. log formats")
check("cellular, handshake 35 ms after fetch start for 120 ms, local port", v["x1"] == "c1 hs=35+120ms lp=51234", v["x1"] ?? "?")
check("a handshake that never finished, two transactions", v["x2"] == "c0 hs=10+open tx=2", v["x2"] ?? "?")
check("no TLS, no port", v["x3"] == "c0 hs=-", v["x3"] ?? "?")
check("primary interface: type and BSD name", v["p1"] == "other:utun3", v["p1"] ?? "?")
check("no name: type only", v["p2"] == "cell", v["p2"] ?? "?")
check("odd characters dropped, name cut to 16", v["p3"] == "wifi:en0xyzveryl", v["p3"] ?? "?")
check("gate lines kept as breadcrumbs: run, defer, trigger; not enqueue",
      v["k1"] == "run" && v["k2"] == "defer" && v["k4"] == "trigger" && v["k3"] == "nil" && v["k5"] == "nil",
      "\(v["k1"] ?? "") \(v["k2"] ?? "") \(v["k3"] ?? "") \(v["k4"] ?? "") \(v["k5"] ?? "")")

print("▶️  5. crash report de-duplication and classification")
check("a MetricKit diagnostic for a pid already reported is matched to that report", v["d1"] == "crash-20261107-141819.log", v["d1"] ?? "?")
check("another pid: no match", v["d2"] == "nil", v["d2"] ?? "?")
check("the same pid days later (reuse after a reboot): no match", v["d3"] == "nil", v["d3"] ?? "?")
check("no pid in the payload: no match", v["d4"] == "nil", v["d4"] ?? "?")
check("a payload that ended 2 h before the crash: no match", v["d5"] == "nil", v["d5"] ?? "?")
check("the index keeps the newest 16", v["dkept"] == "16 newest=2019", v["dkept"] ?? "?")
check("one entry per pid", v["dreplace"] == "1 again", v["dreplace"] ?? "?")
check("entries round-trip through JSON", v["dcodable"] == "true")
check("a signal context makes it a signal crash, not 'cause undetermined'",
      (v["s1"] ?? "").hasPrefix("SIGABRT in the background") && !(v["s1"] ?? "").contains("undetermined"), v["s1"] ?? "?")
check("no context, no stack: left to the old classifier", v["s2"] == "nil", v["s2"] ?? "?")
check("a recorded crash stack alone also counts", (v["s3"] ?? "").hasPrefix("Signal crash in the foreground"), v["s3"] ?? "?")
check("a context without a signal line does not", v["s4"] == "nil", v["s4"] ?? "?")
check("the signal time is read from the context", v["s5"] == "1794032301.320", v["s5"] ?? "?")

print("▶️  5b. diag-probes crash tail")
check("both files, oldest first, when they fit", v["t1"] == "a1|a2|a3|b1|b2|", v["t1"] ?? "?")
check("cut to maxBytes at a line boundary", v["t2"] == "b1|b2|", v["t2"] ?? "?")
check("nothing to save when both are empty", v["t3"] == "0", v["t3"] ?? "?")
check("only the newest 3 crash tails are kept, the live log is never touched",
      v["t4"] == "diag-probes.crash-20261101-000000.log", v["t4"] ?? "?")
check("the crash context's [net-timing] line reaches diag-probes.log at the next launch",
      v["t5"] == "prev_crash [net-timing] path_ago_ms=5 path_f60=21 gate_run_ago_ms=5 teardown_ago_ms=812", v["t5"] ?? "?")

print("▶️  6. sources")
check("the shared gate is wired to the path monitor",
      gateSrc.contains("static let shared = LLMCancelGate(lastPathChange: { NetPathActivity.lastChangeUptime })"))
check("defaults: 1.5 s quiet, 5 s cap",
      gateSrc.contains("pathQuiet: TimeInterval = 1.5,") && gateSrc.contains("pathDeferCap: TimeInterval = 5.0,"))
check("every path update is counted before the summary de-dup",
      (between(trailSrc, "m.pathUpdateHandler = { path in", "guard line != lastPathLine") ?? "").contains("NetPathActivity.noteUpdate()"))
check("the path breadcrumb carries the minute's update count", trailSrc.contains("CrashBreadcrumbs.record(\"net.path\", detail: \"\\(line) f60=\\(flips)\")"))
let fire = between(keepSrc, "private func fireKeepAlive(sessionId: String) {", "// MARK: - [FEAT-261107-06]") ?? ""
check("a warm-up asks the pause policy before it counts and sends",
      fire.range(of: "guard applyPausePolicy(&state, sessionId: sessionId) else { return }")
          .map { fire[$0.upperBound...].contains("state.keepAliveCount += 1") } ?? false)
check("the pause policy reads the app state and the path",
      keepSrc.contains("WarmupPausePolicy.decide(appState: NetCancelLog.appState,")
      && keepSrc.contains("pathUnstable: NetPathActivity.unstableReason(),"))
check("pause / resume / skip lines go to the always-on log too",
      keepSrc.contains("[WarmupPause] pause ") && keepSrc.contains("[WarmupPause] resume ") && keepSrc.contains("[WarmupPause] skip ")
      && keepSrc.contains("ISHDiagLog.shared.note(line)"))
check("a normal stream end is logged as a teardown too (normal=1)",
      gateSrc.contains("NetTrail.noteCancel(task, reason: .streamEnd, site: \"LLMCancelGate\", detail: \"src=\\(source) normal=1\")"))
check("gate run / hold / defer lines become net.gate breadcrumbs",
      gateSrc.contains("CrashBreadcrumbs.record(\"net.gate\","))
// The owner's decision (FEAT-261107-06 follow-up): no switches, always on.
let viewSrc = source("Views/Settings/CrashDiagnosticsView.swift")
let noSwitch = [gateSrc, trailSrc, keepSrc, viewSrc].allSatisfy {
    !$0.contains("diagPathDeferDisabled") && !$0.contains("diagWarmupPauseDisabled") && !$0.contains("NetMitigation.")
        && !$0.contains("pathDeferEnabled") && !$0.contains("why=off")
}
check("no mitigation switch is left (keys, settings rows, why=off)", noSwitch)
check("no orphaned catalog strings for the removed rows",
      !source("Localizable.xcstrings").contains("Wait for a Stable Network Before Closing Connections")
      && !source("Localizable.xcstrings").contains("Pause Cache Warm-up in the Background"))

let handler = source("Diagnostics/CrashSignalHandler.m")
check("the crash handler writes [net-timing] in its early (memory-only) part",
      (between(handler, "static void write_diag_early(", "\n}") ?? "").contains("out_net_timing(&o);"))
check("the timing gauges are named in the gauges line",
      handler.contains("\"path_ms\", \"path_f60\", \"gate_run_ms\", \"teardown_ms\","))
check("teardowns, gate runs and path updates set them",
      diagSrc.contains("minis_diag_gauge_set(.teardownMs, unixMs())") && diagSrc.contains("minis_diag_gauge_set(.gateRunMs, unixMs())")
      && diagSrc.contains("minis_diag_gauge_set(.pathChangeMs, unixMs())"))
let stale = between(reporterSrc, "private func checkStaleMarker() -> Bool {", "// MARK: - [FEAT-261107-06] One report per crash") ?? ""
check("the stale-marker report takes the signal type and the crashed run's breadcrumbs",
      stale.contains("type: signalType ?? crashType,") && stale.contains("breadcrumbsSource: markerPid.map { \"pid \\($0)\" },")
      && stale.contains("Self.indexReport("))
check("a MetricKit crash already reported is merged, not written again",
      reporterSrc.contains("if mergeIntoExistingReport(pid: Self.diagnosticPid(diagJSON), payloadEnd: payload.timeStampEnd,"))
check("the crash tail is saved before this run writes, only after an abnormal exit",
      source("Diagnostics/ResourceSampler.swift").contains("if previousRunAbnormal { self.saveCrashTail() }\n            self.append(line)"))
check("crash tails are in the diagnostics export",
      source("Diagnostics/CrashDiagnostics.swift").contains("prefix: ISHDiagFormat.crashTailPrefix"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
