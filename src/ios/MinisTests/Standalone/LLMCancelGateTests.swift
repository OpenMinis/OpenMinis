// [FIX-261103-11] LLMCancelGate: every LLM request teardown runs one at a
// time, in order, at least 500 ms apart, and enqueueing never blocks.
//
// 1. The gate itself (Agent/Network/LLMCancelGate.swift, block between
//    "BEGIN/END LLMCancelGate"), compiled and run here with the real clock.
// 2. Source guards: the teardown sites go through it.
//
// Run: swift LLMCancelGateTests.swift   (needs swiftc; ~6 s)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    if !cond { failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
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
    p.waitUntilExit()
    return (p.terminationStatus, String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "")
}

let gateSrc = source("Agent/Network/LLMCancelGate.swift")
let block = between(gateSrc, "// BEGIN LLMCancelGate (LLMCancelGateTests compiles this block)", "// END LLMCancelGate") ?? ""

print("▶️  the gate, run for real")
check("the gate block was found", block.contains("final class LLMCancelGate"))
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cancelgate-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let program = """
import Foundation
\(block)
extension LLMCancelGate { static func defaultBreadcrumb(_ line: String) {} }   // the app's goes to AppLogger
func up() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
let lock = NSLock()
var crumbs: [String] = []
var ran: [(String, TimeInterval, String)] = []   // (source, time, thread)
let gate = LLMCancelGate(label: "test-gate", breadcrumb: { line in lock.lock(); crumbs.append(line); lock.unlock() })

// A. Five from one thread: order, spacing, non-blocking enqueue.
let t0 = up()
var enqueueCost: TimeInterval = 0
for i in 0..<5 {
    let a = up()
    gate.enqueue("a\\(i)") {
        lock.lock(); ran.append(("a\\(i)", up(), Thread.isMainThread ? "main" : "bg")); lock.unlock()
        Thread.sleep(forTimeInterval: 0.02)   // an operation that takes a while
    }
    enqueueCost = max(enqueueCost, up() - a)
}
// B. Eight more from eight threads at once.
let group = DispatchGroup()
for i in 0..<8 {
    DispatchQueue.global().async(group: group) {
        gate.enqueue("b\\(i)") { lock.lock(); ran.append(("b\\(i)", up(), Thread.isMainThread ? "main" : "bg")); lock.unlock() }
    }
}
group.wait()
let depthAfterEnqueue = gate.depth
// Wait for all 13 (12 gaps x 0.5 s = 6 s).
let done = DispatchSemaphore(value: 0)
gate.afterQueued { done.signal() }
_ = done.wait(timeout: .now() + 15)
lock.lock()
let times = ran.map { $0.1 }
let gaps = zip(times.dropFirst(), times).map { $0 - $1 }
let firstDelay = times.first.map { $0 - t0 } ?? -1
let order = ran.prefix(5).map { $0.0 }.joined(separator: " ")
let bSet = Set(ran.dropFirst(5).map { $0.0 })
let onMain = ran.contains { $0.2 == "main" }
let runCrumbs = crumbs.filter { $0.contains("] run #") }
let enqCrumbs = crumbs.filter { $0.contains("] enqueue src=") }
lock.unlock()
print("count=\\(ran.count)")
print("order=\\(order)")
print("bset=\\(bSet.count)")
print("mingap=\\(gaps.min() ?? -1)")
print("firstdelay=\\(firstDelay)")
print("enqueuecost=\\(enqueueCost)")
print("depth=\\(depthAfterEnqueue)")
print("onmain=\\(onMain)")
print("runcrumbs=\\(runCrumbs.count)")
print("enqcrumbs=\\(enqCrumbs.count)")
print("crumb=\\(runCrumbs.dropFirst().first ?? "")")
"""
let file = dir.appendingPathComponent("main.swift")
try? program.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run(["xcrun", "swiftc", "-suppress-warnings", "-o", exe, file.path])
check("the gate compiles on its own", cc == 0, ccOut)
if cc == 0 {
    let (_, out) = run([exe])
    var v: [String: String] = [:]
    for line in out.split(separator: "\n") {
        let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
        if parts.count == 2 { v[parts[0]] = parts[1] }
    }
    let minGap = Double(v["mingap"] ?? "") ?? -1
    let first = Double(v["firstdelay"] ?? "") ?? -1
    let cost = Double(v["enqueuecost"] ?? "") ?? 1
    check("all 13 operations ran (+ the barrier)", v["count"] == "13", v["count"] ?? "?")
    check("one thread's operations run in enqueue order", v["order"] == "a0 a1 a2 a3 a4", v["order"] ?? "?")
    check("every concurrent enqueue ran exactly once", v["bset"] == "8", v["bset"] ?? "?")
    check("consecutive operations are at least 500 ms apart", minGap >= 0.499, String(format: "min gap %.3f s", minGap))
    check("and not much more (the queue does not stall)", minGap < 0.65, String(format: "min gap %.3f s", minGap))
    check("the first operation runs at once on an idle gate", first >= 0 && first < 0.1, String(format: "%.3f s", first))
    check("enqueue returns at once (does not wait for the gate)", cost < 0.01, String(format: "%.4f s", cost))
    check("enqueue leaves the work queued, not done", (Int(v["depth"] ?? "") ?? 0) >= 10, v["depth"] ?? "?")
    check("nothing runs on the main thread", v["onmain"] == "false")
    check("a breadcrumb per enqueue and per run", v["enqcrumbs"] == "14" && v["runcrumbs"] == "14",
          "enqueue \(v["enqcrumbs"] ?? "?"), run \(v["runcrumbs"] ?? "?")")
    let crumb = v["crumb"] ?? ""
    check("a run breadcrumb names source, wait and depth",
          crumb.range(of: #"^\[CancelGate\] run #2 src=a1 waited=\d+ms depth=\d+$"#, options: .regularExpression) != nil, crumb)
}
try? FileManager.default.removeItem(at: dir)

print("▶️  teardown sites go through the gate")
let openai = source("Providers/OpenAI/OpenAIProvider.swift")
check("OpenAI: no session is invalidated in place",
      openai.components(separatedBy: "session.finishTasksAndInvalidate()").count - 1 == 2   // inside the two gate closures
      && openai.components(separatedBy: "LLMCancelGate.shared.finishAndInvalidate(session, source:").count - 1 == 5)
check("OpenAI: both stream ends (data-task cancel + invalidate) are one gated step",
      openai.contains("LLMCancelGate.shared.enqueue(\"openai.stream.end\", afterHandshakeOf: dataTask) {\n                    dataTask.cancel()\n                    session.finishTasksAndInvalidate()")
      && openai.contains("LLMCancelGate.shared.enqueue(\"openai.raw.end\", afterHandshakeOf: dataTask) {\n                    dataTask.cancel()\n                    session.finishTasksAndInvalidate()"))
let anthropic = source("Providers/Anthropic/OAuthHTTPClient.swift")
// [FEAT-261107-08] The three URLProtocols end through AnthropicSessionPool: a
// running task is cancelled with the same handshake hold, a session is torn
// down only through the gate (pooled: graceful once idle; reuse off: the old
// cancel + invalidate under the source anthropic.<kind>.stopLoading).
let anthPool = source("Agent/Network/AnthropicSessionPool.swift")
check("Anthropic: all three URLProtocols tear down through the gate",
      ["anthropic.oauth.stopLoading", "anthropic.apikey.stopLoading", "anthropic.dualauth.stopLoading"].allSatisfy { anthropic.contains("source: \"\($0)\")") }
      && anthPool.contains("LLMCancelGate.shared.enqueue(source, afterHandshakeOf: task) { task.cancel() }")
      && anthPool.contains("LLMCancelGate.shared.enqueue(source, afterHandshakeOf: task) {\n                        task?.cancel()\n                        session.invalidateAndCancel()")
      && anthropic.components(separatedBy: "innerSession.invalidateAndCancel()").count - 1 == 0)
check("Anthropic: a stopped protocol tells the client nothing more",
      anthropic.components(separatedBy: "if stoppedNow { completionHandler(.allow); return }").count - 1 == 3
      && anthropic.components(separatedBy: "if stoppedNow { return }   // [FIX-261103-11]").count - 1 == 6)
for (name, path) in [("Gemini", "Providers/Gemini/GeminiProvider.swift"), ("Antigravity", "Providers/Antigravity/AntigravityProvider.swift")] {
    let s = source(path)
    // [FIX-261106-01] The data task is cancelled, never the pump's Swift Task
    // (Task.cancel() races AsyncBytes' cancellation handler on iOS 16).
    check("\(name): the request's data task is cancelled through the gate",
          !s.contains("continuation.onTermination = { _ in task.cancel() }")
          && !s.contains("LLMCancelGate.shared.cancel(task, source:")
          // [FIX-261107-01] Each closure logs a consumer cancel first (diagnostics only).
          && s.components(separatedBy: "\n                LLMCancelGate.shared.cancel(bytes.task, source:").count - 1 == 2
          && s.components(separatedBy: "if case .cancelled = termination { NetCancelLog.note(.streamCancelled, site:").count - 1 == 2)
}
check("connection-pool resets queue too", source("Shared/LLMSessionRegistry.swift").contains("LLMCancelGate.shared.enqueue(\"registry.reset.\\(reason)\") { session.reset { } }"))
check("a rebuilt long-lived session is invalidated through the gate",
      source("Agent/Network/NetworkSessionFactory.swift").contains("LLMCancelGate.shared.finishAndInvalidate(old, source: \"netfactory.rebuild.\\(purpose)\")"))
let cancel = source("Agent/Chat/AIChatViewModel+Cancel.swift")
check("Stop leaves a breadcrumb and still stops the loop at once",
      cancel.contains("LLMCancelGate.shared.trigger(\"cancel.\\(scope.rawValue)") && cancel.contains("        currentTask?.cancel()\n"))
check("the gate's spacing is 500 ms", gateSrc.contains("init(spacing: TimeInterval = 0.5,"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
