#!/usr/bin/env swift
// [FEAT-261031-02] Pre-head waits made visible, record only.
//
// Device log 2026-10-31 15:24:14: a request (Anthropic OAuth) got no
// response head, no byte, for 10 minutes; nothing in the log said whether
// its body had gone out, whether any byte came back, whether the app was in
// the background (it was, from 15:25:08), or what the network did. The
// watchdog counts only after the stream opens, so it never fired.
//
//   [1] StreamTraceState additions (compiled as shipped, fake clock):
//       a wait heartbeat every 15 s until the head (at most 40), the shadow
//       head timeouts (60 / 90 / 120 / 180 s, never enforced), would_head on
//       the summary, the wait line and its privacy, NetTrail's path line
//       parsed into path / if / vpn
//   [2] source guards: one registry timer (no per-stream timer), streams
//       registered from the moment their request goes out (and ended if the
//       request fails before a stream exists), app state changes, the
//       Anthropic wire line on a cancel, the shadow never reaches a cancel /
//       retry / fallback path
//
// Run: swift StreamWaitTraceTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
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
func count(_ s: String, _ n: String) -> Int { s.components(separatedBy: n).count - 1 }

let traceSrc = source("Agent/Network/StreamTrace.swift")

print("[1] the pure parts, fake clock (ms)")
if let block = between(traceSrc, "// BEGIN StreamTraceState", "// END StreamTraceState") {
    let harness = """
    import Foundation
    \(block)
    typealias S = StreamTraceState
    func p(_ k: String, _ v: Any) { print("\\(k)=\\(v)") }
    // heartbeat indexes: one per 15 s, from 15 s, at most 40 (10 minutes)
    p("beat.0", S.waitBeatIndex(waitedMs: 14_999).map(String.init) ?? "nil")
    p("beat.15", S.waitBeatIndex(waitedMs: 15_000).map(String.init) ?? "nil")
    p("beat.29", S.waitBeatIndex(waitedMs: 29_999).map(String.init) ?? "nil")
    p("beat.30", S.waitBeatIndex(waitedMs: 30_000).map(String.init) ?? "nil")
    p("beat.600", S.waitBeatIndex(waitedMs: 600_000).map(String.init) ?? "nil")
    p("beat.615", S.waitBeatIndex(waitedMs: 615_000).map(String.init) ?? "nil")
    // a stream driven by a 1 s tick: how many heartbeats over 12 minutes with no head
    var last = 0, beats = 0
    for sec in 0...720 { if let i = S.waitBeatIndex(waitedMs: Double(sec) * 1000), i > last { last = i; beats += 1 } }
    p("beats.12min", beats)
    // the shadow head timeouts: which limits a wait has passed
    p("shadow.limits", HeadTimeoutShadow.limitsSeconds.map { String(Int($0)) }.joined(separator: ","))
    p("shadow.enforced", HeadTimeoutShadow.enforced)
    p("shadow.59", HeadTimeoutShadow.fired(waitedMs: 59_999).map(String.init).joined(separator: ","))
    p("shadow.95", HeadTimeoutShadow.fired(waitedMs: 95_000).map(String.init).joined(separator: ","))
    p("shadow.600", HeadTimeoutShadow.fired(waitedMs: 600_000).map(String.init).joined(separator: ","))
    // on the summary: by the head's time, or by the end when no head came
    let ctx = S.Context(id: "ab12cd34", prov: "anthropic", ep: "oauth", tag: "default", host: "ant", stallFirst: 300, stallIdle: 120)
    var a = S(context: ctx, t0: 0)
    a.head(at: 95_000, status: 200); a.end(at: 100_000, reason: .finished)
    func field(_ l: String, _ k: String) -> String {
        for part in l.split(separator: " ") where part.hasPrefix(k + "=") { return String(part.dropFirst(k.count + 1)) }
        return "<missing>"
    }
    p("sum.headAt95", field(a.summary(extra: []), "would_head"))
    var b = S(context: ctx, t0: 0)
    b.bodySent(at: 800); b.end(at: 599_000, reason: .userstop)
    p("sum.noHead", field(b.summary(extra: []), "would_head"))
    var c = S(context: ctx, t0: 0)
    c.head(at: 2_000, status: 200); c.end(at: 9_000, reason: .finished)
    p("sum.fast", field(c.summary(extra: []), "would_head"))
    // the wait line
    let w = S.waitLine(id: "ab12cd34", prov: "anthropic", ep: "oauth", waitedMs: 45_400, bodySentMs: 812, bytesIn: 0,
                       app: "bg", path: "sat", iface: "wifi", vpn: "1", inflight: 2)
    p("wait", w)
    let w2 = S.waitLine(id: "ab12cd34", prov: "https://api.x/v1?key=sk-1", ep: "Authorization: Bearer x", waitedMs: 120_000,
                        bodySentMs: nil, bytesIn: 10, app: "fg", path: "unsat", iface: "cell", vpn: "0", inflight: 1)
    p("wait.clean", !w2.contains("http") && !w2.contains("sk-") && !w2.contains("Bearer"))
    p("wait.nobody", field(w2, "body_sent"))
    p("wait.would", field(w2, "would_head"))
    // NetTrail's path line -> path / if / vpn
    let pf = S.netFields("sat if=wifi,other vpn=1 px=http,pac exp")
    p("path.a", "\\(pf.status) \\(pf.iface) \\(pf.vpn)")
    let pf2 = S.netFields("unsat if=none vpn=0 px=none")
    p("path.b", "\\(pf2.status) \\(pf2.iface) \\(pf2.vpn)")
    let pf3 = S.netFields("")
    p("path.c", "\\(pf3.status) \\(pf3.iface) \\(pf3.vpn)")
    """
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("waittrace-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("main.swift")
    try! harness.write(to: file, atomically: true, encoding: .utf8)
    let exe = dir.appendingPathComponent("t").path
    let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-o", exe, file.path])
    check("the StreamTraceState block compiles with the additions", cc == 0, String(ccOut.prefix(600)))
    var o: [String: String] = [:]
    if cc == 0 {
        for line in run(exe, []).1.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if parts.count == 2 { o[parts[0]] = parts[1] }
        }
    }
    func is_(_ label: String, _ k: String, _ want: String) { check(label, o[k] == want, "got \(o[k] ?? "<missing>") want \(want)") }
    is_("no heartbeat before 15 s", "beat.0", "nil")
    is_("the first at 15 s", "beat.15", "1")
    is_("…the same beat until 30 s", "beat.29", "1")
    is_("the second at 30 s", "beat.30", "2")
    is_("the 40th at 10 minutes", "beat.600", "40")
    is_("none after 10 minutes", "beat.615", "nil")
    is_("12 minutes of waiting: 40 lines, no more", "beats.12min", "40")
    is_("shadow limits in one place", "shadow.limits", "60,90,120,180")
    is_("…never enforced", "shadow.enforced", "false")
    is_("none passed before 60 s", "shadow.59", "")
    is_("60 and 90 passed at 95 s", "shadow.95", "60,90")
    is_("all passed at 10 minutes", "shadow.600", "60,90,120,180")
    is_("summary: a head at 95 s would have been cut at 60 and 90", "sum.headAt95", "60,90")
    is_("summary: no head before the stop at 599 s", "sum.noHead", "60,90,120,180")
    is_("summary: a head at 2 s passes none", "sum.fast", "none")
    is_("the wait line",
        "wait", "[StreamTrace.wait] id=ab12cd34 prov=anthropic ep=oauth elapsed=45s body_sent=1@812 bytes_in=0 app=bg if=wifi vpn=1 path=sat inflight=2 would_head=none")
    is_("…cleaned: no URL, key or header", "wait.clean", "true")
    is_("…body not sent shows 0", "wait.nobody", "0")
    is_("…shadow limits passed so far", "wait.would", "60,90,120")
    is_("path line parsed", "path.a", "sat wifi 1")
    is_("…unsatisfied, no interface", "path.b", "unsat none 0")
    is_("…nothing seen yet", "path.c", "? ? ?")
} else {
    check("the StreamTraceState block exists", false)
}

print("[2] wiring: record only")
let fallback = source("Agent/Chat/AIChatViewModel+Fallback.swift")
let antHTTP = source("Providers/Anthropic/OAuthHTTPClient.swift")
let trail = source("Agent/Network/NetTrail.swift")
let registry = between(traceSrc, "final class StreamTraceRegistry", "\n}\n") ?? ""
check("one registry timer drives every stream's heartbeat (no per-stream timer)",
      count(traceSrc, "DispatchSource.makeTimerSource(") == 1 && registry.contains("DispatchSource.makeTimerSource(")
      && registry.contains("stop?.cancel()") && registry.contains("guard inflight.isEmpty, let t = timer"))
check("a stream counts as in flight from the moment its request goes out (Fallback's start)",
      between(traceSrc, "static func start(owner: ObjectIdentifier) -> StreamTraceRecorder {", "\n    }")?.contains("StreamTraceRegistry.shared.begin(trace)") == true)
check("a request that fails before any stream exists still ends its trace (both Fallback sites)",
      count(fallback, "trace.abandon(error: error, userStopped: userDidCancel || Task.isCancelled)") == 2)
check("app state changes are logged with the streams in flight",
      registry.contains("AppLifecycle.didEnterBackground") && registry.contains("AppLifecycle.willEnterForeground")
      && registry.contains("AppLifecycle.didBecomeActive") && traceSrc.contains("[StreamTrace] app_state"))
check("the heartbeat reads the path through NetTrail's accessor", trail.contains("static var currentPathLine: String"))
check("an Anthropic request stopped before it completed logs its wire at once (body sent, bytes, wait)",
      traceSrc.contains("func stopped() {") && traceSrc.contains("event=stop"))
check("the URLProtocols' cancel logic is untouched (only the record call)",
      antHTTP.contains("        wire.stopped()   // [FEAT-261031-01] record only\n        stateLock.lock()\n        isStopped = true"))
let callers = ["Agent/Chat/AIChatViewModel+SSEStream.swift", "Agent/Chat/AIChatViewModel+Fallback.swift",
               "Agent/Chat/AIChatViewModel+AgentLoop.swift", "Agent/Chat/AIChatViewModel+Cancel.swift",
               "Providers/OpenAI/OpenAIProvider.swift", "Providers/Anthropic/OAuthHTTPClient.swift"]
check("the shadow head timeout is read by no cancel / retry / fallback code",
      callers.allSatisfy { !source($0).contains("HeadTimeoutShadow") })
check("wait and app_state lines go to the log and the always-on diagnostic log",
      traceSrc.contains("ISHDiagLog.shared.note(line)"))
let forbidden = [".absoluteString", "url?.path", "url.path", ".query", "allHTTPHeaderFields", "httpBody"]
check("privacy: the trace file reads no URL, query, header or body", forbidden.allSatisfy { !traceSrc.contains($0) })

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
