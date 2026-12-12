#!/usr/bin/env swift
// [FIX-261107-01] Cancel-path diagnostics: the line format, the reason a
// cancel gate source stands for, which gate teardowns are logged, and the
// wiring at the call sites. Diagnostics only - nothing here may change when or
// how a request is cancelled, so the guards also check that every edited site
// still makes its original call.
//
// Compiles the shipping NetCancelLogFormat block.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'NetCancelLogFormat*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

let src = read("Agent/Network/NetCancelLog.swift")
guard let b = src.range(of: "// BEGIN NetCancelLogFormat\n"),
      let e = src.range(of: "// END NetCancelLogFormat", range: b.upperBound..<src.endIndex) else {
    print("❌ BEGIN/END NetCancelLogFormat block not found"); exit(1)
}
let block = String(src[b.upperBound..<e.lowerBound])

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

print("▶️  1. reason of a cancel gate source")
let cases: [(String, NetCancelReason)] = [
    ("openai.stream.end", .streamEnd), ("openai.raw.end", .streamEnd),
    ("gemini.streamMessage.end", .streamEnd), ("antigravity.streamWithTools.end", .streamEnd),
    ("anthropic.oauth.stopLoading", .streamEnd),
    ("openai.stream.http-error", .failure), ("openai.open.fail", .failure), ("openai.raw.http-error", .failure),
    ("netfactory.rebuild.llm", .superseded), ("registry.reset.network-change", .superseded),
    ("stop-button", .userStop), ("model-switch picker", .userStop),
    ("stall.watchdog", .timeout), ("app.background", .background), ("vm.deinit", .deinitCleanup),
    ("something.else", .other),
]
for (s, r) in cases { check("\(s) → \(r.rawValue)", NetCancelReason.from(source: s) == r) }

print("▶️  2. which gate teardowns get a line")
check("a running task cancelled at a normal stream end → logged (it was live)",
      NetCancelLogFormat.gateShouldLog(source: "openai.stream.end", taskRunning: true))
check("a completed task released at a normal stream end → not logged",
      !NetCancelLogFormat.gateShouldLog(source: "openai.stream.end", taskRunning: false))
check("a session released at a normal stream end → not logged",
      !NetCancelLogFormat.gateShouldLog(source: "openai.stream.end", taskRunning: nil))
check("a session torn down after an HTTP error → logged",
      NetCancelLogFormat.gateShouldLog(source: "openai.stream.http-error", taskRunning: nil))
check("a rebuilt session → logged", NetCancelLogFormat.gateShouldLog(source: "netfactory.rebuild.llm", taskRunning: nil))

print("▶️  3. the line")
let line = NetCancelLogFormat.line(reason: .userStop, site: "AIChatViewModel.cancel(scope:)", id: "t12 r0a3f/1 N1@0s s1a2b3c",
                                   host: "openai", alive: 12.345, main: true, app: "background", detail: "scope=everything")
check("tag, reason, site, id, host, alive, main, app, detail in order",
      line == "[NetCancel] reason=userStop site=AIChatViewModel.cancel(scope:) id=t12 r0a3f/1 N1@0s s1a2b3c host=openai alive=12.35s main=1 app=background scope=everything")
let bare = NetCancelLogFormat.line(reason: nil, site: "x", id: nil, host: nil, alive: nil, main: false, app: "active", detail: nil)
check("nil fields are left out", bare == "[NetCancel] site=x main=0 app=active")
let endLine = NetCancelLogFormat.line(tag: "NetEnd", reason: nil, site: "NetTrail.taskEnded", id: "t3", host: "h:1a2b3c4d",
                                      alive: .nan, main: false, app: "inactive", detail: "err=-999")
check("another tag; a non-finite age is left out", endLine == "[NetEnd] site=NetTrail.taskEnded id=t3 host=h:1a2b3c4d main=0 app=inactive err=-999")

print("▶️  4. error names")
check("-999 cancelled", NetCancelLogFormat.errorName(-999) == "cancelled")
check("-1005 connectionLost", NetCancelLogFormat.errorName(-1005) == "connectionLost")
check("-1001 timedOut", NetCancelLogFormat.errorName(-1001) == "timedOut")
check("-1009 offline", NetCancelLogFormat.errorName(-1009) == "offline")
check("-1200 tlsFailed", NetCancelLogFormat.errorName(-1200) == "tlsFailed")
check("other codes", NetCancelLogFormat.errorName(-1) == "other")
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("netcancel-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (block + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1 }

print("\n▶️  5. privacy: hosts are NetTrail labels, never URLs")
check("NetCancelLog never formats a URL, query, header or body",
      !src.contains("absoluteString") && !src.contains(".query") && !src.contains("allHTTPHeaderFields") && !src.contains("httpBody"))
let trail = read("Agent/Network/NetTrail.swift")
check("noteCancel names the host through hostLabel", trail.contains("host: open?.host ?? hostLabel(task.originalRequest?.url?.host)"))

print("\n▶️  6. wiring, and every original call kept")
check("NetTrail: a line for every cancelled / failed end (-999 included), with the handshake state",
      trail.contains("if code != 0 {\n            let hs = hsFromMetrics")
      && trail.contains("NetCancelLog.emit(tag: \"NetEnd\", site: \"NetTrail.taskEnded\""))
check("NetTrail: metrics record the TLS handshake state",
      trail.contains("let hs = handshakeState(start: t.secureConnectionStartDate, end: t.secureConnectionEndDate,"))
let gate = read("Agent/Network/LLMCancelGate.swift")
check("gate: a task teardown is noted at the caller, then queued as before",
      gate.contains("Self.noteTaskTeardown(task, source: source)\n        enqueue(source, holdingUntil: { LLMCancelGate.pastHandshake(task) }, op)"))
check("gate: session teardowns noted, then the same operation",
      gate.contains("Self.noteSessionTeardown(session, source: source, how: \"finishTasksAndInvalidate\")\n        enqueue(source) { session.finishTasksAndInvalidate() }")
      && gate.contains("Self.noteSessionTeardown(session, source: source, how: \"invalidateAndCancel\")\n        enqueue(source) { session.invalidateAndCancel() }"))
for (path, site) in [("Providers/OpenAI/OpenAIAgentProvider.swift", "OpenAIAgentProvider.stream#1"),
                     ("Providers/Gemini/GeminiAgentProvider.swift", "GeminiAgentProvider.stream"),
                     ("Providers/Anthropic/AnthropicProvider.swift", "AnthropicProvider.stream"),
                     ("Providers/Antigravity/AntigravityAgentProvider.swift", "AntigravityAgentProvider.stream"),
                     ("Providers/Anthropic/AnthropicAgentProvider.swift", "AnthropicAgentProvider.stream")] {
    let s = read(path)
    check("\(site): a consumer cancel is noted, and the pump is still cancelled",
          s.contains("if case .cancelled = termination { NetCancelLog.note(.streamCancelled, site: \"\(site)\") }\n")
          && s.contains("NetCancelLog.note(.streamCancelled, site: \"\(site)\") }\n") && s.contains("    task.cancel()\n"))
}
check("chat Stop noted", read("Agent/Chat/AIChatViewModel+Cancel.swift").contains("NetCancelLog.note(.userStop, site: \"AIChatViewModel.cancel(scope:)\""))
check("sub agent end noted (not for done)", read("Agent/Jobs/AgentJobRegistry.swift").contains("if final != .done, task != nil {"))
check("background suspend noted", read("Agent/Chat/AIChatViewModel+BackgroundTask.swift").contains("NetCancelLog.note(.background, site: \"AIChatViewModel.bgTaskExpiry\""))
check("stall watchdog noted", read("Agent/Chat/AIChatViewModel+SSEStream.swift").contains("NetCancelLog.note(.timeout, site: \"AIChatViewModel.stallWatchdog\""))
check("app state cache started at launch", read("MinisApp.swift").contains("NetTrail.start()\n        // [FIX-261107-01]") && read("MinisApp.swift").contains("NetCancelLog.start()"))

print("\n▶️  7. ISHDiagLog.append uses the throwing FileHandle API")
let sampler = read("Diagnostics/ResourceSampler.swift")
check("seekToEnd + write(contentsOf:) inside do/catch",
      sampler.contains("try handle.seekToEnd()\n                try handle.write(contentsOf: data)\n            } catch {}"))
check("no ObjC-exception FileHandle calls left in it", !sampler.contains("handle.seekToEndOfFile()") && !sampler.contains("handle.write(data)"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
