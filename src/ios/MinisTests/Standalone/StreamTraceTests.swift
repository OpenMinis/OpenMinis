#!/usr/bin/env swift
// [FEAT-261031-01] Stream tracing: one [StreamTrace] line per stream, for
// telling apart "the model is thinking and nothing reaches the device" from
// "the connection is dead". Record only - nothing here changes a limit, a
// retry, a cancel or an eviction.
//
//   [1] StreamTraceState (compiled as shipped, fake clock in ms):
//       thinking that streams, a long silence after the meta event, a tool
//       call that lands in one burst, pings that keep the bytes alive, text
//       that goes silent mid-way, ping-only fake life, an open gap at the
//       end; shadow 60 s / 90 s verdicts; the summary line and its privacy
//   [2] source guards: every instrumentation point records only, and the
//       watchdog's limits are untouched
//
// Run: swift StreamTraceTests.swift   (needs swiftc)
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

let traceSrc = source("Agent/Network/StreamTrace.swift")
guard let block = between(traceSrc, "// BEGIN StreamTraceState", "// END StreamTraceState") else {
    print("❌ StreamTraceState block not found"); exit(1)
}

print("[1] the state machine, fake clock (ms)")
let harness = """
import Foundation
\(block)
typealias S = StreamTraceState
let ctx = S.Context(id: "ab12cd34", prov: "openai-responses", ep: "official", tag: "prov:x", host: "oai",
                    stallFirst: 120, stallIdle: 120)
func line(_ s: S) -> String { s.summary(extra: []) }
func field(_ l: String, _ k: String) -> String {
    for part in l.split(separator: " ") where part.hasPrefix(k + "=") { return String(part.dropFirst(k.count + 1)) }
    return "<missing>"
}
func p(_ k: String, _ v: Any) { print("\\(k)=\\(v)") }

// A: thinking streams for 30 s, then text: no shadow verdicts
var a = S(context: ctx, t0: 0)
a.head(at: 100, status: 200)
a.bytes(at: 400, count: 50, ping: false); a.raw(at: 400, .meta("response.created")); a.mark("response.created", at: 400)
for t in stride(from: 1000.0, through: 30000, by: 1000) { a.bytes(at: t, count: 80, ping: false); a.raw(at: t, .think) }
a.bytes(at: 31000, count: 80, ping: false); a.raw(at: 31000, .text)
a.end(at: 32000, reason: .finished)
let la = line(a)
p("A.ttfb", field(la, "ttfb")); p("A.head", field(la, "head")); p("A.first_think", field(la, "first_think"))
p("A.first_text", field(la, "first_text")); p("A.meta", field(la, "meta")); p("A.think_gap", field(la, "think_gap"))
p("A.meta_to_content", field(la, "meta_to_content")); p("A.created_to_first_output", field(la, "created_to_first_output"))
p("A.would60", field(la, "would60")); p("A.phase_end", field(la, "phase_end")); p("A.reasoning_events", field(la, "reasoning_events"))
p("A.byte_gap_max", field(la, "byte_gap_max")); p("A.end", field(la, "end")); p("A.total", field(la, "total"))

// B: meta, then 100 s of nothing, then text (the encrypted-thinking silence)
var b = S(context: ctx, t0: 0)
b.head(at: 200, status: 200)
b.bytes(at: 500, count: 40, ping: false); b.raw(at: 500, .meta("response.created")); b.mark("response.created", at: 500)
b.bytes(at: 100_500, count: 90, ping: false); b.raw(at: 100_500, .text)
b.end(at: 101_000, reason: .finished)
let lb = line(b)
p("B.silent_after_meta_max", field(lb, "silent_after_meta_max")); p("B.meta_to_content", field(lb, "meta_to_content"))
p("B.created_to_first_output", field(lb, "created_to_first_output")); p("B.would60", field(lb, "would60"))
p("B.first_think", field(lb, "first_think")); p("B.byte_gap_max", field(lb, "byte_gap_max"))

// C: a tool call that lands at once (Gemini), after 40 s of silence
var c = S(context: ctx, t0: 0)
c.head(at: 300, status: 200)
c.bytes(at: 600, count: 30, ping: false); c.raw(at: 600, .meta("usage"))
c.bytes(at: 40_600, count: 900, ping: false); c.raw(at: 40_600, .toolStart); c.raw(at: 40_600, .toolArg(chars: 812))
c.end(at: 40_700, reason: .finished)
let lc = line(c)
p("C.first_tool", field(lc, "first_tool")); p("C.first_tool_arg", field(lc, "first_tool_arg"))
p("C.tool_arg_chars", field(lc, "tool_arg_chars")); p("C.meta_to_content", field(lc, "meta_to_content"))
p("C.phase_end", field(lc, "phase_end"))

// D: thinking, then pings every 15 s for 200 s, then text: bytes alive, events not
var d = S(context: ctx, t0: 0)
d.head(at: 100, status: 200)
d.bytes(at: 500, count: 40, ping: false); d.raw(at: 500, .meta("message_start")); d.consumerEvent(at: 500)
d.bytes(at: 1000, count: 60, ping: false); d.raw(at: 1000, .think); d.consumerEvent(at: 1000)
var t = 1000.0
for _ in 0..<13 { t += 15000; d.bytes(at: t, count: 20, ping: true) }
d.bytes(at: t + 5000, count: 80, ping: false); d.raw(at: t + 5000, .text); d.consumerEvent(at: t + 5000)
d.end(at: t + 6000, reason: .finished)
let ld = line(d)
p("D.pings", field(ld, "pings")); p("D.byte_gap_max", field(ld, "byte_gap_max")); p("D.event_gap_max", field(ld, "event_gap_max"))
p("D.would60", field(ld, "would60")); p("D.events", field(ld, "events")); p("D.first_event", field(ld, "first_event"))

// E: text goes silent for 70 s mid-way
var e = S(context: ctx, t0: 0)
e.head(at: 100, status: 200)
e.bytes(at: 1000, count: 80, ping: false); e.raw(at: 1000, .text)
e.bytes(at: 71_000, count: 80, ping: false); e.raw(at: 71_000, .text)
e.end(at: 72_000, reason: .finished)
let le = line(e)
p("E.would60", field(le, "would60")); p("E.would60_at", field(le, "would60_at"))
p("E.would90", field(le, "would90")); p("E.would90_at", field(le, "would90_at"))

// F: only pings after the meta event, then the watchdog gives up
var f = S(context: ctx, t0: 0)
f.head(at: 100, status: 200)
f.bytes(at: 400, count: 40, ping: false); f.raw(at: 400, .meta("message_start"))
var tf = 400.0
for _ in 0..<20 { tf += 15000; f.bytes(at: tf, count: 20, ping: true) }
f.end(at: tf + 12000, reason: .stall)
let lf = line(f)
p("F.pings", field(lf, "pings")); p("F.silent_after_meta_max", field(lf, "silent_after_meta_max"))
p("F.phase_end", field(lf, "phase_end")); p("F.end", field(lf, "end")); p("F.would60", field(lf, "would60"))
p("F.first_text", field(lf, "first_text")); p("F.meta_to_content", field(lf, "meta_to_content"))

// G: the gap still open when the stream ends counts too
var g = S(context: ctx, t0: 0)
g.head(at: 100, status: 200)
g.bytes(at: 1000, count: 80, ping: false); g.raw(at: 1000, .text)
g.end(at: 125_000, reason: .stall)
let lg = line(g)
p("G.byte_gap_max", field(lg, "byte_gap_max")); p("G.would60_at", field(lg, "would60_at")); p("G.would90_at", field(lg, "would90_at"))

// H: nothing at all (pre-event stall), body sent, stall limits shown
var h = S(context: S.Context(id: "ffff0000", prov: "anthropic", ep: "oauth", tag: "default", host: "ant",
                             stallFirst: 300, stallIdle: 120), t0: 0)
h.bodySent(at: 50)
h.end(at: 300_000, reason: .stall)
let lh = line(h)
p("H.phase_end", field(lh, "phase_end")); p("H.ttfb", field(lh, "ttfb")); p("H.body_sent", field(lh, "body_sent"))
p("H.stall_limit", field(lh, "stall_limit")); p("H.would60", field(lh, "would60")); p("H.byte_gap_max", field(lh, "byte_gap_max"))

// I: the phase as it stands (for the STALL line), notes and marks
var i = S(context: ctx, t0: 0)
p("I.phase0", i.phase.rawValue)
i.bytes(at: 10, count: 1, ping: false); i.raw(at: 10, .meta("response.created")); p("I.phase1", i.phase.rawValue)
i.raw(at: 20, .think); p("I.phase2", i.phase.rawValue)
i.raw(at: 30, .toolStart); p("I.phase3", i.phase.rawValue)
i.note("enc", "1"); i.note("reasoning_tokens", "1840"); i.count("activity"); i.count("activity")
i.mark("response.created", at: 10); i.mark("response.created", at: 99)
i.end(at: 40, reason: .userstop)
let li = line(i)
p("I.enc", field(li, "enc")); p("I.reasoning_tokens", field(li, "reasoning_tokens")); p("I.activity", field(li, "activity"))
p("I.mark_first_kept", i.marks["response.created"].map { String(Int($0)) } ?? "nil"); p("I.end", field(li, "end"))
p("I.lastByteMs", i.lastByteMs.map { String(Int($0)) } ?? "nil")

// J: privacy - extra fields with anything but plain tokens are dropped to "?"
let lj = a.summary(extra: [("reuse", "1"), ("h", "h2"), ("leak", "https://api.example.com/v1/chat?key=sk-123"),
                           ("hdr", "Authorization: Bearer abc"), ("body", "{\\"messages\\": []}")])
p("J.reuse", field(lj, "reuse")); p("J.h", field(lj, "h")); p("J.leak", field(lj, "leak"))
p("J.clean", !lj.contains("http") && !lj.contains("sk-") && !lj.contains("Bearer") && !lj.contains("messages") && !lj.contains("/v1"))
p("J.prefix", lj.hasPrefix("[StreamTrace] id=ab12cd34 prov=openai-responses ep=official tag=prov:x host=oai "))
p("J.oneLine", !lj.contains("\\n"))
"""
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("streamtrace-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try! harness.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-o", exe, file.path])
check("the shipped block compiles", cc == 0, ccOut)
if cc != 0 { exit(1) }
var o: [String: String] = [:]
for l in run(exe, []).1.split(separator: "\n") {
    let parts = l.split(separator: "=", maxSplits: 1).map(String.init)
    if parts.count == 2 { o[parts[0]] = parts[1] }
}
func is_(_ label: String, _ k: String, _ want: String) { check(label, o[k] == want, "got \(o[k] ?? "<missing>") want \(want)") }

print("A: thinking streams")
is_("ttfb = first byte - T0", "A.ttfb", "400")
is_("head = response head - T0", "A.head", "100")
is_("meta event and its time", "A.meta", "response.created@400")
is_("first thinking", "A.first_think", "1000")
is_("first text", "A.first_text", "31000")
is_("think_gap = first thinking - meta", "A.think_gap", "600")
is_("meta_to_content = first text/tool - meta", "A.meta_to_content", "30600")
is_("created_to_first_output = first thinking/text/tool - response.created", "A.created_to_first_output", "600")
is_("no shadow verdict while thinking streams", "A.would60", "0")
is_("ended in text", "A.phase_end", "text")
is_("30 reasoning events", "A.reasoning_events", "30")
is_("byte gaps per phase {pre,meta,think,text,tool}", "A.byte_gap_max", "300,600,1000,0,0")
is_("end reason", "A.end", "finished")
is_("total", "A.total", "32000")
print("B: silence after the meta event")
is_("silent_after_meta_max = the 100 s with no byte", "B.silent_after_meta_max", "100000")
is_("meta_to_content = 100 s", "B.meta_to_content", "100000")
is_("created_to_first_output = 100 s", "B.created_to_first_output", "100000")
is_("not a content-phase silence: no shadow verdict", "B.would60", "0")
is_("no thinking seen", "B.first_think", "none")
is_("…the gap is the meta phase's", "B.byte_gap_max", "300,100000,0,0,0")
print("C: a tool call in one burst")
is_("first tool", "C.first_tool", "40600")
is_("first tool argument, same ms", "C.first_tool_arg", "40600")
is_("argument chars", "C.tool_arg_chars", "812")
is_("meta_to_content = the 40 s silence before it", "C.meta_to_content", "40000")
is_("ended in tool", "C.phase_end", "tool")
print("D: pings keep the bytes alive")
is_("13 pings", "D.pings", "13")
is_("thinking byte gap stays at the ping interval", "D.byte_gap_max", "400,500,15000,0,0")
is_("events: the gap is the whole ping period", "D.event_gap_max", "200000")
is_("no shadow verdict (bytes kept coming)", "D.would60", "0")
is_("3 consumer events", "D.events", "3")
is_("first consumer event", "D.first_event", "500")
print("E: text silent for 70 s")
is_("would fire at 60 s", "E.would60", "1")
is_("…at 61 s (last byte 1 s + 60 s)", "E.would60_at", "61000")
is_("not at 90 s", "E.would90", "0")
is_("…no time", "E.would90_at", "none")
print("F: ping-only fake life after the meta event")
is_("20 pings", "F.pings", "20")
is_("silent_after_meta_max is byte-based: the ping interval", "F.silent_after_meta_max", "15000")
is_("ended meta-only", "F.phase_end", "meta-only")
is_("stall", "F.end", "stall")
is_("meta phase is not a content phase: no shadow verdict", "F.would60", "0")
is_("no text", "F.first_text", "none")
is_("no content: meta_to_content none", "F.meta_to_content", "none")
print("G: the gap still open at the end")
is_("the open gap counts (first gap from the head)", "G.byte_gap_max", "900,0,0,124000,0")
is_("would60 at 61 s", "G.would60_at", "61000")
is_("would90 at 91 s", "G.would90_at", "91000")
print("H: nothing at all")
is_("pre-event", "H.phase_end", "pre-event")
is_("no byte: ttfb none", "H.ttfb", "none")
is_("request body sent at 50 ms", "H.body_sent", "50")
is_("both stall limits shown (first answer / idle)", "H.stall_limit", "300/120s")
is_("no shadow verdict before content", "H.would60", "0")
is_("the whole wait is a pre-event gap", "H.byte_gap_max", "300000,0,0,0,0")
print("I: phase, notes, marks")
is_("starts pre-event", "I.phase0", "pre-event")
is_("meta -> meta-only", "I.phase1", "meta-only")
is_("thinking", "I.phase2", "thinking")
is_("tool", "I.phase3", "tool")
is_("note enc", "I.enc", "1")
is_("note reasoning_tokens", "I.reasoning_tokens", "1840")
is_("counters", "I.activity", "2")
is_("a mark keeps its first time", "I.mark_first_kept", "10")
is_("user stop", "I.end", "userstop")
is_("last byte time (for the STALL line)", "I.lastByteMs", "10")
print("J: privacy")
is_("plain extras kept", "J.reuse", "1")
is_("…h2", "J.h", "h2")
is_("anything else becomes ?", "J.leak", "?")
is_("no URL, path, key, header or body in the line", "J.clean", "true")
is_("fixed prefix", "J.prefix", "true")
is_("one line", "J.oneLine", "true")

print("[2] wiring: record only")
let sse = source("Agent/Chat/AIChatViewModel+SSEStream.swift")
let fallback = source("Agent/Chat/AIChatViewModel+Fallback.swift")
let oai = source("Providers/OpenAI/OpenAIProvider.swift")
let oaiAgent = source("Providers/OpenAI/OpenAIAgentProvider.swift")
let ant = source("Providers/Anthropic/AnthropicAgentProvider.swift")
let antHTTP = source("Providers/Anthropic/OAuthHTTPClient.swift")
let gem = source("Providers/Gemini/GeminiProvider.swift")
let gemAgent = source("Providers/Gemini/GeminiAgentProvider.swift")
let pool = source("Agent/Network/LLMStreamingSessionPool.swift")
let monitor = source("Shared/NetworkMonitor.swift")
check("the watchdog's limits are untouched",
      sse.contains("let limit = started ? stallTimeoutSeconds : firstAnswerSeconds")
      && sse.contains("let stallTimeoutSeconds: TimeInterval = provider.responseIdleTimeout"))
check("the stream is created inside its trace (task-local), both Fallback sites",
      fallback.components(separatedBy: "StreamTraceRecorder.$current.withValue(trace)").count - 1 == 2)
check("the consumer picks the stream's trace up and records events and the end",
      sse.contains("let trace = StreamTraceRecorder.claim(owner: ObjectIdentifier(self)")
      && sse.contains("trace.consumerEvent()") && sse.contains("trace.finish(") )
check("the STALL line gains phase, last byte, bytes, body sent and the message id",
      sse.contains("\\(trace.stallFields())"))
check("OpenAI pumps record bytes; pings are SSE comment lines",
      oai.components(separatedBy: "StreamTraceRecorder.current?.bytes(line)").count - 1 == 0
      && oai.components(separatedBy: "streamTrace?.bytes(line)").count - 1 == 2)
// [FIX-261031-03] No pool: the stream trace records the request (new session) only.
check("OpenAI: endpoint and request recorded in openStream",
      oai.contains("streamTrace?.request(attempt: 1)") && oai.contains("streamTrace?.configure(prov: usesChatCompletionsAPI"))
check("LLMRequestTrace hands head, body sent and metrics to the stream trace",
      pool.contains("streamTrace?.head(status: status)") && pool.contains("streamTrace?.bodySent()")
      && pool.contains("streamTrace?.metrics(m)"))
check("no prev_end any more (no pool to remember a route's last end)",
      !traceSrc.contains("prev_end") && !pool.contains("func lastEnd("))
check("Chat and Responses loops classify raw events",
      oaiAgent.contains("trace.raw(.meta(\"response.created\"))") && oaiAgent.contains("trace.mark(type)")
      && oaiAgent.contains("trace?.raw(.text)") && oaiAgent.contains("trace?.raw(.think)"))
check("Anthropic loop classifies events and counts pings",
      ant.contains("trace?.raw(.meta(\"message_start\"))") && ant.contains("trace?.count(\"pings_sdk\")"))
check("Anthropic URLProtocols only record timestamps (wire trace)",
      antHTTP.components(separatedBy: "wire.didReceiveData(").count - 1 == 2
      && antHTTP.components(separatedBy: "wire.didComplete(").count - 1 == 2)
check("Gemini pump records bytes; agent loop classifies", gem.contains("trace?.bytes(line)") && gemAgent.contains("trace?.raw(.toolStart)"))
check("path changes are logged with the streams in flight", monitor.contains("StreamTraceRegistry.shared.notePathChange("))
check("the summary goes to the log and the always-on diagnostic log",
      traceSrc.contains("logger.info(line)") && traceSrc.contains("ISHDiagLog.shared.note(line)"))
let forbidden = [".absoluteString", ".path", ".query", "allHTTPHeaderFields", "httpBody"]
check("privacy: the trace file reads no URL, path, query, header or body",
      forbidden.allSatisfy { !traceSrc.contains($0) })

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
