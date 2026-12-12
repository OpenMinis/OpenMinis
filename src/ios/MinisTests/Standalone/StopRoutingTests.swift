#!/usr/bin/env swift
// [FIX-261031-04] A user Stop ends the run: no fallback to the next group
// member, no auto-retry, no new request.
//
// Device log 2026-10-31 15:34:13: the user stopped a request that had sat 10
// minutes with no response (Anthropic OAuth); the router read "Request was
// cancelled" as an error and walked the group - always-strategy, immediate
// fallback to B695C0FA, then ADD330ED, then 37D5CC24, each failing at once
// with "streamMessage failed: cancelled".
//
//   [1] StopRouting.decide (compiled as shipped): user stop / cancelled run
//       -> stop, under the always and the limited strategy; the stall
//       watchdog's give-up (an LLMError, the run is not cancelled) and real
//       errors keep their path
//   [2] source guards: every catch that can fall back or retry asks first
//
// Run: swift StopRoutingTests.swift   (needs swiftc)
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

let fallback = source("Agent/Chat/AIChatViewModel+Fallback.swift")
let loop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")

print("[1] the decision, compiled as shipped")
if let block = between(fallback, "// BEGIN StopRouting", "// END StopRouting") {
    let harness = """
    import Foundation
    \(block)
    typealias R = StopRouting
    func d(_ c: Bool, _ u: Bool, _ s: R.Strategy, _ f: Bool) -> String {
        R.decide(taskCancelled: c, userStopped: u, strategy: s, fallbackable: f).rawValue
    }
    // user Stop: VM.cancel() sets userDidCancel and cancels the run's task
    print("stop.always=" + d(true, true, .always, false))
    print("stop.limited=" + d(true, true, .limited, false))
    print("stop.fallbackable=" + d(true, true, .limited, true))
    // only one of the two signals seen (e.g. the flag lands a turn later)
    print("flagOnly=" + d(false, true, .always, true))
    print("taskOnly=" + d(true, false, .always, true))
    // the stall watchdog gives up: an LLMError thrown into a run that is NOT cancelled
    print("watchdog.always=" + d(false, false, .always, false))
    print("watchdog.limited=" + d(false, false, .limited, false))
    // a real error (401 / 429 / 5xx ...)
    print("real.fallbackable.limited=" + d(false, false, .limited, true))
    print("real.other.limited=" + d(false, false, .limited, false))
    print("real.other.always=" + d(false, false, .always, false))
    """
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("stoprouting-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("main.swift")
    try! harness.write(to: file, atomically: true, encoding: .utf8)
    let exe = dir.appendingPathComponent("t").path
    let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-o", exe, file.path])
    check("the StopRouting block compiles alone", cc == 0, ccOut)
    var o: [String: String] = [:]
    if cc == 0 {
        for line in run(exe, []).1.split(separator: "\n") {
            let p = line.split(separator: "=", maxSplits: 1).map(String.init)
            if p.count == 2 { o[p[0]] = p[1] }
        }
    }
    func is_(_ label: String, _ k: String, _ want: String) { check(label, o[k] == want, "got \(o[k] ?? "<missing>") want \(want)") }
    is_("user Stop, always strategy: the run ends (no fallback)", "stop.always", "stop")
    is_("user Stop, limited strategy: the run ends (no retry)", "stop.limited", "stop")
    is_("user Stop on a fallbackable error: still ends", "stop.fallbackable", "stop")
    is_("the Stop flag alone is enough", "flagOnly", "stop")
    is_("a cancelled run alone is enough", "taskOnly", "stop")
    is_("stall watchdog give-up, always: still falls back", "watchdog.always", "fallback")
    is_("stall watchdog give-up, limited: still retries", "watchdog.limited", "retry")
    is_("real fallbackable error: still falls back", "real.fallbackable.limited", "fallback")
    is_("real other error, limited: still retries", "real.other.limited", "retry")
    is_("real other error, always: still falls back", "real.other.always", "fallback")
} else {
    check("the StopRouting block exists in AIChatViewModel+Fallback.swift", false)
}

print("[2] every catch that can fall back or retry asks first")
let guardCall = "if StopRouting.endsRun(taskCancelled: Task.isCancelled, userStopped: userDidCancel) {"
let groupFn = between(fallback, "func streamWithGroupFallback(", "\n    }\n") ?? ""
let retryFn = between(fallback, "func streamWithAutoRetry(", "\n    }\n") ?? ""
check("streamWithGroupFallback: the fallbackable-error catch (right after naming the 429's cause)",
      groupFn.contains("let error = rawError.withRateLimitCause(carriedCause)\n                " + guardCall))
check("streamWithGroupFallback: the other-errors catch (always strategy / auto-retry)",
      groupFn.contains("            } catch {\n                " + guardCall))
check("streamWithAutoRetry: a stopped run's retryable error is caught before the retry",
      retryFn.contains("} catch let error as LLMError where error.isRetryable\n                        && StopRouting.endsRun(taskCancelled: Task.isCancelled, userStopped: userDidCancel) {")
      && retryFn.contains("throw CancellationError()\n            } catch let error as LLMError where error.isRetryable {\n                lastError = error\n                continue"))
check("agent loop: the mid-stream retry / fallback catch",
      loop.contains("} catch let streamError as LLMError where streamError.isRetryable || streamError.isFallbackable {\n                " + guardCall))
check("a suppressed fallback is logged ([StreamTrace] user_stop ... fallback=suppressed)",
      fallback.contains("StreamTraceRegistry.shared.noteUserStop(fallback: \"suppressed\", at: \"route\")"))
check("the stop ends as a cancellation (the loop's Stop cleanup runs, no error shown)",
      count(fallback, "throw CancellationError()") >= 3)
func count(_ s: String, _ n: String) -> Int { s.components(separatedBy: n).count - 1 }

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
