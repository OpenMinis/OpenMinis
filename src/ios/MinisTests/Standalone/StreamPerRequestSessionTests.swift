#!/usr/bin/env swift
// [FIX-261031-03] The OpenAI-compatible SSE streams are back on one fresh
// URLSession per stream, invalidated on every exit - the shape before the
// streaming session pool (b038b7bf2^, since e42a32d37). The pool reused a
// just-finished HTTP/1.1 connection for the next agent step, and a user's
// device hung ~300 s on it 20 times in two days; it never showed any effect
// on the BoringSSL crash it was meant to mitigate (first seen 20 days
// before the pool).
//
//   [1] LLMPoolLogFormat (compiled as shipped): the request line has no
//       pool fields any more (sess=new, no pooled= / h1_no_reuse=)
//   [2] source guards: makeStreamingSession (600 s, one connection per
//       host, not registered), every exit of both stream paths invalidates
//       the session, no pool symbol left in src/ios, the request trace and
//       the stream trace keep working, privacy
//
// Run: swift StreamPerRequestSessionTests.swift   (needs swiftc)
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
/// Code only: comment lines dropped.
func code(_ s: String) -> String {
    s.split(separator: "\n", omittingEmptySubsequences: false)
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}
func count(_ s: String, _ needle: String) -> Int { s.components(separatedBy: needle).count - 1 }

let poolFile = source("Agent/Network/LLMStreamingSessionPool.swift")
let provider = source("Providers/OpenAI/OpenAIProvider.swift")
let trace = source("Agent/Network/StreamTrace.swift")

print("[1] the request line, compiled as shipped")
if let block = between(poolFile, "// BEGIN LLMPoolLogFormat", "// END LLMPoolLogFormat") {
    let harness = """
    import Foundation
    \(block)
    typealias F = LLMPoolLogFormat
    let lost = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
    print("err=" + F.errorCode(lost))
    print("errNone=" + F.errorCode(nil))
    print("posix=" + F.errorCode(NSError(domain: NSPOSIXErrorDomain, code: 54)))
    print("secs=" + F.secs(1.234) + "," + F.secs(nil) + "," + F.secs(-1))
    print("outcome=" + [F.outcome(error: nil), F.outcome(error: lost), F.outcome(error: URLError(.cancelled))].map(\\.rawValue).joined(separator: ","))
    let m = F.Metrics(dns: 0.01, connect: 0.2, tls: 0.3, reusedConnection: false, proto: "http/1.1", proxy: true, cellular: false, expensive: false, constrained: false)
    print("metrics=" + F.metricsFields(m))
    print("ok=" + F.requestLine(id: "3fa2", attempt: 1, tag: "openai", host: "oai", outcome: .ok, error: nil,
                                status: 200, head: 0.41, first: 1.2, total: 12.5, metrics: nil))
    print("bad=" + F.requestLine(id: "3fa2", attempt: 1, tag: "openai", host: "oai", outcome: .fail, error: lost,
                                 status: nil, head: nil, first: nil, total: 0.8, metrics: m))
    """
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("perreq-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("main.swift")
    try! harness.write(to: file, atomically: true, encoding: .utf8)
    let exe = dir.appendingPathComponent("t").path
    let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", "-o", exe, file.path])
    check("the LLMPoolLogFormat block compiles alone", cc == 0, ccOut)
    var o: [String: String] = [:]
    if cc == 0 {
        for line in run(exe, []).1.split(separator: "\n") {
            let p = line.split(separator: "=", maxSplits: 1).map(String.init)
            if p.count == 2 { o[p[0]] = p[1] }
        }
    }
    check("error codes: domain + code", o["err"] == "url-1005" && o["errNone"] == "none" && o["posix"] == "posix54", "\(o)")
    check("seconds", o["secs"] == "1.23,-,-", o["secs"] ?? "")
    check("outcomes", o["outcome"] == "ok,fail,cancel", o["outcome"] ?? "")
    check("metrics fields", o["metrics"] == "dns=0.01 conn=0.20 tls=0.30 conn_reused=0 proto=http/1.1 proxy=1 cell=0 exp=0 lowdata=0",
          o["metrics"] ?? "")
    check("success line: one fresh session, no pool fields",
          o["ok"] == "[LLMPool] req=3fa2 end=ok try=1 tag=openai host=oai sess=new status=200 head=0.41 first=1.20 total=12.50 metrics=none",
          o["ok"] ?? "")
    let bad = o["bad"] ?? ""
    check("failure line: error code, no pooled= / h1_no_reuse=",
          bad.contains(" end=fail ") && bad.contains(" err=url-1005 ") && !bad.contains("pooled=") && !bad.contains("h1_no_reuse=")
          && bad.contains(" conn_reused=0 proto=http/1.1 "), bad)
} else {
    check("the LLMPoolLogFormat block exists (BEGIN/END LLMPoolLogFormat)", false)
}

print("[2] one fresh session per stream")
let makeFn = between(provider, "private func makeStreamingSession(tag: String) -> URLSession {", "\n}\n") ?? ""
check("makeStreamingSession: 600 s, one connection per host, routed by the network tag",
      makeFn.contains("config.timeoutIntervalForRequest = 600") && makeFn.contains("config.httpMaximumConnectionsPerHost = 1")
      && makeFn.contains("NetworkSessionFactory.makeSession(tag: tag, config: config)"))
check("…and never registered (nothing outlives one stream)", !makeFn.isEmpty && !makeFn.contains("LLMSessionRegistry"))
let openFn = between(provider, "private func openStream(_ request: URLRequest)", "\n    }\n") ?? ""
check("openStream: a new session for this request, the request trace as task delegate",
      openFn.contains("let session = makeStreamingSession(tag: networkTag)")
      && openFn.contains("session.bytes(for: request, delegate: trace)"))
check("openStream: a request that fails before the head tears its session down",
      // [FIX-261103-11] Through LLMCancelGate.
      count(openFn, "LLMCancelGate.shared.finishAndInvalidate(session, source: \"openai.open.fail\")") == 1
      && openFn.contains("trace.finish(error: error)"))
let streamFn = between(provider, "    func streamMessage(", "    // MARK: - Streaming session") ?? ""
let rawFn = between(provider, "    func streamRaw(", "\n        return (lineStream, statusCode)") ?? ""
/// [FIX-261103-11] A teardown is now handed to LLMCancelGate: either the
/// gate's helper or the invalidate inside a gated step.
func teardowns(_ s: String) -> Int {
    count(s, "LLMCancelGate.shared.finishAndInvalidate(session,") + count(s, "session.finishTasksAndInvalidate()")
}
for (name, body) in [("streamMessage", streamFn), ("streamRaw (agent loop)", rawFn)] {
    check("\(name): opens through openStream", body.contains("try await openStream(request)"))
    check("\(name): 3 exits tear the session down (broken error body, error body read, termination)",
          teardowns(code(body)) == 3, "found \(teardowns(code(body)))")
    check("\(name): onTermination cancels the data task and invalidates",
          // [FIX-261103-11] Both steps, as one LLMCancelGate operation.
          // [FIX-261106-01] The URLSession data task, never the pump's Task.
          // [FIX-261107-01] A consumer cancel is logged first (diagnostics only).
          body.contains("continuation.onTermination = { termination in\n")
          && body.contains("if case .cancelled = termination { NetCancelLog.note(.streamCancelled, site: \"OpenAIProvider.")
          && body.contains(") }\n                LLMCancelGate.shared.enqueue(\"")
          && body.contains("let dataTask = byteStream.task\n")
          // [FIX-261106-02] Held until the data task is past its TLS handshake.
          && body.contains("\", afterHandshakeOf: dataTask) {\n                    dataTask.cancel()\n                    session.finishTasksAndInvalidate()\n                }\n            }")
          && !body.contains("task.cancel()\n                    session") && !body.contains("let task = Task {"))
    check("\(name): the pump still marks the first line and feeds the stream trace",
          body.contains("trace.markFirstLine()") && body.contains("streamTrace?.bytes(line)"))
}
check("every stream exit in the provider invalidates (7 = 3 + 3 + openStream's)",
      teardowns(code(provider)) == 7, "found \(teardowns(code(provider)))")

print("[3] no pool left")
let pool = ["LLMStreamingSessionPool", "LLMSessionLease", "LLMStaleConnection", "LLMStreamEnd", "LLMHTTP1Policy",
            "openPooledStream", "LLMStreamEndProbe", "h1NoReuse", "noteEnd(", "lastEnd(", "isPooled("]
var hits: [String] = []
let fm = FileManager.default
if let e = fm.enumerator(at: iosRoot, includingPropertiesForKeys: nil) {
    for case let url as URL in e where url.pathExtension == "swift" || url.pathExtension == "m" || url.pathExtension == "h" {
        if url.path.contains("/MinisTests/") { continue }
        let text = code((try? String(contentsOf: url, encoding: .utf8)) ?? "")
        for sym in pool where text.contains(sym) { hits.append("\(url.lastPathComponent):\(sym)") }
    }
}
check("no pool symbol in src/ios code (comments and tests aside)", hits.isEmpty, hits.joined(separator: " "))
check("the 15 s retry on a reused session is gone (nothing is reused)",
      !code(provider).contains("minis_netpool_add(.retries") && !code(provider).contains("retryLine("))

print("[4] kept")
let traceClass = between(poolFile, "final class LLMRequestTrace", "\n}\n") ?? ""
check("the request trace: one info line per request, failures to the diagnostic log and the crash ring",
      traceClass.contains("logger.info(line)") && traceClass.contains("ISHDiagLog.shared.note(line)")
      && traceClass.contains("minis_netpool_note_fail(") && traceClass.contains("NetTrailTagged"))
check("…and it still feeds the stream trace (head, body sent, metrics, transport end)",
      traceClass.contains("streamTrace?.head(status: status)") && traceClass.contains("streamTrace?.bodySent()")
      && traceClass.contains("streamTrace?.metrics(m)") && traceClass.contains("streamTrace?.transportEnded(error: error)"))
check("the stream trace: request(attempt:), no pool fields, wire kind=openai",
      trace.contains("func request(attempt: Int)") && !trace.contains("prevEnd") && !trace.contains("\"since_prev\"")
      && trace.contains("kind=openai") && !trace.contains("kind=pool"))
check("the shared non-streaming session and its network-change eviction are unchanged",
      provider.contains("NetworkSessionFactory.session(\"openai-shared\", tag: tag, make: {")
      && provider.contains("LLMSessionRegistry.shared.register(session)"))
let forbidden = [".path", ".query", "absoluteString", "allHTTPHeaderFields", "value(forHTTPHeaderField", "httpBody",
                 "Authorization", "url?.description", "request.url!", "lastPathComponent"]
check("privacy: no URL path / query / header / body in the request logging", forbidden.allSatisfy { !poolFile.contains($0) })

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
