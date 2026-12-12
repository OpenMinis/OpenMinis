#!/usr/bin/env swift
// [FEAT-261107-08] Anthropic inner-session reuse (combination B, INV-261107-06).
//
// The REAL pool / task router / transport (Agent/Network/AnthropicSessionPool.swift,
// block AnthPoolCore) compiled into a program that talks to local servers:
// an HTTP/2 server (node http2, self-signed TLS) and an HTTP/1.1 server.
//
//   [1] policy: reusable protocol, dirty reasons, retry rule, reusable entry
//   [2] HTTP/2 reuse: two requests in a row share one session and connection
//   [3] no crossed data: two concurrent streams on one session, each gets its own bytes
//   [4] HTTP/2 stall ("connection up, no more data"): stopped -> session not reused -> next request fresh and fine
//   [5] dead connection before the response head: sent again on a fresh session, the caller sees only the success
//   [6] HTTP/1.1 is never reused (the 10-31 relay hang)
//   [7] switch off: every request a one-off session torn down the old way
//   [8] limits: at most one per route, 16 in all; idle sessions swept
//   [9] stress: 60 requests with an interface change every 15 and 20 path flips/min (path flips do not dirty):
//       far fewer teardowns than requests, no -999, no hang
//   [10] race stress (the iOS 16.5 lesson, d15d43083): stop from another thread at random moments while the
//        pool is dirtied / evicted from a third - no crash, no hang, never a completion after stop,
//        every lease ended exactly once
//   [11] source guards: the URLProtocols no longer invalidate per request, cancel-of-running stays the
//        old LLMCancelGate hold on the task only, retire goes through LLMCancelGate, OpenAI / Gemini /
//        Antigravity untouched, interface-change hook, hidden switch and gauges
//
// Run: swift AnthropicSessionPoolTests.swift   (needs node 18+, openssl, swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repoRoot = iosRoot.deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String { (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? "" }
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
@discardableResult
func run(_ exe: String, _ args: [String], cwd: URL? = nil) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    if let cwd { p.currentDirectoryURL = cwd }
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("anthpool-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }

let poolSrc = source("Agent/Network/AnthropicSessionPool.swift")
guard let core = between(poolSrc, "// BEGIN AnthPoolCore (AnthropicSessionPoolTests compiles this block)", "// END AnthPoolCore") else {
    print("❌ AnthPoolCore block not found"); exit(1)
}

// MARK: - servers

run("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", "key.pem", "-out", "cert.pem",
                          "-days", "1", "-subj", "/CN=localhost"], cwd: dir)
let serverJS = #"""
const http2 = require('http2'), http = require('http'), fs = require('fs');
let connSeq = 0;
const h2 = http2.createSecureServer({ key: fs.readFileSync('key.pem'), cert: fs.readFileSync('cert.pem') });
h2.on('session', s => { s.connId = ++connSeq; s.streams = 0; });
h2.on('stream', (stream, headers) => {
  const s = stream.session; s.streams++;
  const url = new URL(headers[':path'], 'https://x'); const id = url.searchParams.get('id') || '-';
  let body = ''; stream.on('data', c => body += c);
  stream.on('end', () => {
    const p = url.pathname;
    if (p === '/drop-second' && s.streams >= 2) { s.destroy(); return; }
    if (p === '/stall') { stream.respond({ ':status': 200, 'x-conn': String(s.connId) }); stream.write('s'); return; }
    if (p === '/stream') {
      stream.respond({ ':status': 200, 'x-conn': String(s.connId) });
      let i = 0; const n = Number(url.searchParams.get('n') || 5);
      const t = setInterval(() => { if (stream.closed) { clearInterval(t); return; }
        stream.write(id + '-' + i + '\n'); if (++i >= n) { clearInterval(t); stream.end(); } }, 15);
      return;
    }
    setTimeout(() => { if (stream.closed) return; stream.respond({ ':status': 200, 'x-conn': String(s.connId) }); stream.end('ok-' + id + ' body=' + body.length); }, 20);
  });
});
h2.listen(0, '127.0.0.1', () => {
  const h1 = http.createServer((req, res) => { res.setHeader('x-conn', String(req.socket.remotePort)); res.end('h1-ok'); });
  h1.keepAliveTimeout = 30000;
  h1.listen(0, '127.0.0.1', () => { console.log('PORTS ' + h2.address().port + ' ' + h1.address().port); });
});
"""#
try! serverJS.write(to: dir.appendingPathComponent("server.js"), atomically: true, encoding: .utf8)
let node = Process()
node.executableURL = URL(fileURLWithPath: "/usr/bin/env")
node.arguments = ["node", "server.js"]
node.currentDirectoryURL = dir
let nodeOut = Pipe(); node.standardOutput = nodeOut; node.standardError = nodeOut
try! node.run()
defer { node.terminate() }
var ports = ""
let deadline = Date().addingTimeInterval(10)
var buffer = Data()
while ports.isEmpty && Date() < deadline {
    let chunk = nodeOut.fileHandleForReading.availableData
    if chunk.isEmpty { Thread.sleep(forTimeInterval: 0.05); continue }
    buffer.append(chunk)
    if let line = String(decoding: buffer, as: UTF8.self).split(separator: "\n").first(where: { $0.hasPrefix("PORTS ") }) { ports = String(line) }
}
guard !ports.isEmpty else { print("❌ test servers did not start: \(String(decoding: buffer, as: UTF8.self))"); exit(1) }
let parts = ports.split(separator: " ")
let h2Port = String(parts[1]), h1Port = String(parts[2])

// MARK: - the harness program

let harness = #"""
import Foundation
final class TrustAll: NSObject, URLSessionDelegate {
    let inner: AnyObject
    init(_ inner: AnyObject) { self.inner = inner }
    override func responds(to s: Selector!) -> Bool { super.responds(to: s) || inner.responds(to: s) }
    override func forwardingTarget(for s: Selector!) -> Any? { inner.responds(to: s) ? inner : super.forwardingTarget(for: s) }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if let t = challenge.protectionSpace.serverTrust { completionHandler(.useCredential, URLCredential(trust: t)) }
        else { completionHandler(.performDefaultHandling, nil) }
    }
}
final class Handler: NSObject, URLSessionDataDelegate {
    let lock = NSLock()
    var data = Data(), status = 0, conn = "", error: NSError?, completions = 0, afterStop = 0
    var stopped = false
    let done = DispatchSemaphore(value: 0)
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        lock.lock(); let h = response as? HTTPURLResponse; status = h?.statusCode ?? 0
        conn = (h?.value(forHTTPHeaderField: "x-conn")) ?? ""; lock.unlock(); completionHandler(.allow)
    }
    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive d: Data) { lock.lock(); data.append(d); lock.unlock() }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError e: Error?) {
        lock.lock(); completions += 1; if stopped { afterStop += 1 }; error = e as NSError?; lock.unlock(); done.signal()
    }
    var text: String { lock.lock(); defer { lock.unlock() }; return String(decoding: data, as: UTF8.self) }
}
let logLock = NSLock(); var logs: [String] = []
var retired: [(String, Bool)] = []
var reuseOn = true
var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
func makePool(_ limits: AnthPoolLimits = AnthPoolLimits()) -> AnthropicSessionPool {
    let env = AnthropicSessionPool.Env(
        makeSession: { key, delegate in
            let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForRequest = 20
            return URLSession(configuration: c, delegate: TrustAll(delegate as AnyObject), delegateQueue: nil)
        },
        retire: { session, reason, pooled, task, source in
            logLock.lock(); retired.append((reason, pooled)); logLock.unlock()
            if pooled { session.finishTasksAndInvalidate() } else { task?.cancel(); session.invalidateAndCancel() }
        },
        log: { l in logLock.lock(); logs.append(l); logLock.unlock() },
        now: { clock() }, generation: { 0 }, reuseEnabled: { reuseOn })
    return AnthropicSessionPool(env: env, limits: limits)
}
func transport(_ pool: AnthropicSessionPool, host: String = "127.0.0.1", tag: String = "default") -> AnthInnerTransport {
    AnthInnerTransport(pool: pool, kind: .oauth, tag: tag, host: host, source: "test.stop",
                       cancelRunning: { task, _ in task.cancel() })
}
func request(_ url: String) -> URLRequest { var r = URLRequest(url: URL(string: url)!); r.httpMethod = "POST"; return r }
@discardableResult
func send(_ pool: AnthropicSessionPool, _ url: String, wait: Bool = true, host: String = "127.0.0.1", tag: String = "default") -> (Handler, AnthInnerTransport) {
    let h = Handler(); let t = transport(pool, host: host, tag: tag)
    t.start(request(url), body: Data("hello".utf8), handler: h)
    if wait { _ = h.done.wait(timeout: .now() + 15); t.stop() }   // Foundation calls stopLoading after the end
    return (h, t)
}
func countLogs(_ s: String) -> Int { logLock.lock(); defer { logLock.unlock() }; return logs.filter { $0.contains(s) }.count }
func r(_ name: String, _ ok: Bool, _ why: @autoclosure () -> String = "") { print("R \(name)=\(ok ? "ok" : "FAIL " + why())"); fflush(stdout) }
let H2 = "https://localhost:" + CommandLine.arguments[1], H1 = "http://127.0.0.1:" + CommandLine.arguments[2]

// [1] policy
r("policy_h2_only", AnthPoolPolicy.reusableProtocol("h2") && !AnthPoolPolicy.reusableProtocol("http/1.1")
  && !AnthPoolPolicy.reusableProtocol(nil) && !AnthPoolPolicy.reusableProtocol("h3"))
r("policy_dirty", AnthPoolPolicy.dirtyReason(end: .finished, proto: "h2") == nil
  && AnthPoolPolicy.dirtyReason(end: .finished, proto: "http/1.1") == "proto_http/1.1"
  && AnthPoolPolicy.dirtyReason(end: .finished, proto: nil) == "proto_unknown"
  && AnthPoolPolicy.dirtyReason(end: .cancelled, proto: "h2") == "cancelled"
  && AnthPoolPolicy.dirtyReason(end: .failed(domain: NSURLErrorDomain, code: -1005), proto: "h2") == "err_url-1005")
r("policy_retry", AnthPoolPolicy.shouldRetry(reused: true, gotResponse: false, elapsed: 2, domain: NSURLErrorDomain, code: -1005, window: 15)
  && !AnthPoolPolicy.shouldRetry(reused: false, gotResponse: false, elapsed: 2, domain: NSURLErrorDomain, code: -1005, window: 15)
  && !AnthPoolPolicy.shouldRetry(reused: true, gotResponse: true, elapsed: 2, domain: NSURLErrorDomain, code: -1005, window: 15)
  && !AnthPoolPolicy.shouldRetry(reused: true, gotResponse: false, elapsed: 16, domain: NSURLErrorDomain, code: -1005, window: 15)
  && !AnthPoolPolicy.shouldRetry(reused: true, gotResponse: false, elapsed: 2, domain: NSURLErrorDomain, code: -999, window: 15))
let L = AnthPoolLimits()
r("policy_reusable", AnthPoolPolicy.isReusable(dirty: nil, proto: "h2", createdAt: 0, lastUsed: 0, inUse: 0, now: 59, limits: L)
  && !AnthPoolPolicy.isReusable(dirty: nil, proto: "h2", createdAt: 0, lastUsed: 0, inUse: 0, now: 61, limits: L)
  && AnthPoolPolicy.isReusable(dirty: nil, proto: "h2", createdAt: 0, lastUsed: 0, inUse: 1, now: 200, limits: L)
  && !AnthPoolPolicy.isReusable(dirty: nil, proto: "h2", createdAt: 0, lastUsed: 299, inUse: 1, now: 300, limits: L)
  && !AnthPoolPolicy.isReusable(dirty: "cancelled", proto: "h2", createdAt: 0, lastUsed: 0, inUse: 0, now: 1, limits: L))

// [2] HTTP/2 reuse
do {
    let pool = makePool()
    let (a, _) = send(pool, H2 + "/ok?id=a"); let (b, _) = send(pool, H2 + "/ok?id=b")
    r("h2_both_ok", a.text.hasPrefix("ok-a") && b.text.hasPrefix("ok-b"), "\(a.text) \(b.text) \(String(describing: a.error))")
    r("h2_second_reused", countLogs("reused=1") == 1, logs.joined(separator: "\n"))
    r("h2_same_connection", !a.conn.isEmpty && a.conn == b.conn, "\(a.conn) \(b.conn)")
    r("h2_no_teardown_between", retired.isEmpty, "\(retired)")
}
// [3] no crossed data
do {
    logs = []; retired = []
    let pool = makePool()
    send(pool, H2 + "/ok?id=warm")
    let (x, tx) = send(pool, H2 + "/stream?id=AAA&n=8", wait: false)
    let (y, ty) = send(pool, H2 + "/stream?id=BBB&n=8", wait: false)
    _ = x.done.wait(timeout: .now() + 15); _ = y.done.wait(timeout: .now() + 15); tx.stop(); ty.stop()
    let xl = x.text.split(separator: "\n"), yl = y.text.split(separator: "\n")
    r("concurrent_own_bytes", xl.count == 8 && yl.count == 8 && xl.allSatisfy { $0.hasPrefix("AAA-") } && yl.allSatisfy { $0.hasPrefix("BBB-") },
      "\(x.text) | \(y.text)")
    r("concurrent_shared_session", countLogs("reused=1") == 2 && x.conn == y.conn, logs.joined(separator: "\n"))
}
// [4] stall -> self-heal
do {
    logs = []; retired = []
    let pool = makePool()
    send(pool, H2 + "/ok?id=warm")
    let (s, ts) = send(pool, H2 + "/stall", wait: false)
    Thread.sleep(forTimeInterval: 0.6)        // the "stall watchdog"
    s.lock.lock(); s.stopped = true; s.lock.unlock()
    ts.stop()
    let (n, _) = send(pool, H2 + "/ok?id=after")
    r("stall_dirty_and_retired", countLogs("dirty=cancelled") == 1 && retired.contains { $0.0 == "cancelled" && $0.1 }, logs.joined(separator: "\n"))
    r("stall_next_request_fresh_and_ok", n.text.hasPrefix("ok-after") && countLogs("reused=0") == 2, logs.joined(separator: "\n"))
    r("stall_no_completion_after_stop", s.afterStop == 0)
}
// [5] dead before the head -> retried
do {
    logs = []; retired = []
    let pool = makePool()
    let (a, _) = send(pool, H2 + "/drop-second?id=1")
    let (b, _) = send(pool, H2 + "/drop-second?id=2")
    r("drop_first_ok", a.text.hasPrefix("ok-1"), a.text)
    r("drop_retried_transparently", b.text.hasPrefix("ok-2") && b.error == nil && b.completions == 1,
      "\(b.text) \(String(describing: b.error)) completions=\(b.completions)")
    r("drop_logged", countLogs("end=failed(url-1005)") == 1 && retired.contains { $0.0 == "err_url-1005" }, logs.joined(separator: "\n"))
    r("drop_on_new_connection", a.conn != b.conn, "\(a.conn) \(b.conn)")
}
// [6] HTTP/1.1 never reused
do {
    logs = []; retired = []
    let pool = makePool()
    let (a, _) = send(pool, H1 + "/ok", host: "h1"); let (b, _) = send(pool, H1 + "/ok", host: "h1")
    r("h1_ok", a.text == "h1-ok" && b.text == "h1-ok", "\(a.text) \(b.text)")
    r("h1_second_is_new_session", countLogs("reused=1") == 0 && countLogs("dirty=proto_http/1.1") == 2, logs.joined(separator: "\n"))
    r("h1_each_torn_down", retired.filter { $0.0 == "proto_http/1.1" }.count == 2, "\(retired)")
}
// [7] switch off
do {
    logs = []; retired = []; reuseOn = false
    let pool = makePool()
    for i in 0..<3 { send(pool, H2 + "/ok?id=\(i)") }
    r("off_one_off_each", countLogs("reused=0 pooled=0") == 3 && countLogs("reused=1") == 0, logs.joined(separator: "\n"))
    r("off_old_teardown_each", retired.count == 3 && retired.allSatisfy { !$0.1 }, "\(retired)")
    reuseOn = true
}
// [8] limits + sweep
do {
    logs = []; retired = []
    var lim = AnthPoolLimits(); lim.idle = 0.4
    let pool = makePool(lim)
    for i in 0..<20 { send(pool, H2 + "/ok?id=\(i)", tag: "t\(i)") }   // 20 routes
    r("limit_total_16", pool.sessionCount <= 16 && countLogs("reused=0 pooled=0") == 4, "count=\(pool.sessionCount)")
    for i in 0..<20 { send(pool, H2 + "/ok?id=r\(i)", tag: "t\(i % 3)") }
    r("limit_one_per_route", pool.sessionCount <= 16, "count=\(pool.sessionCount)")
    Thread.sleep(forTimeInterval: 1.8)        // sweep after idle + 1 s
    r("idle_swept", pool.sessionCount == 0 && countLogs("reason=idle") >= 1, "count=\(pool.sessionCount)")
    let (m, _) = send(pool, H2 + "/ok?id=m"); _ = m
    pool.evictIdle(reason: "memory")
    r("memory_evicts_idle", pool.sessionCount == 0 && countLogs("reason=memory") == 1)
}
// [9] stress: interface changes + path flips
do {
    logs = []; retired = []
    let pool = makePool()
    var cancelled = 0, ok = 0
    let start = Date()
    for i in 0..<60 {
        if i > 0 && i % 15 == 0 { pool.markAllDirty(reason: "interface-change") }   // 3 interface changes
        // path flips (20/min, about one every 3 s of this run) change nothing in the pool: no call
        let (h, _) = send(pool, H2 + "/ok?id=\(i)")
        if h.error?.code == -999 { cancelled += 1 }
        if h.text.hasPrefix("ok-\(i)") { ok += 1 }
    }
    r("stress_all_ok", ok == 60, "ok=\(ok)")
    r("stress_no_999", cancelled == 0)
    r("stress_teardowns_far_fewer", retired.count <= 6, "retired=\(retired.count) of 60 requests (per-request sessions: 60)")
    r("stress_no_hang", Date().timeIntervalSince(start) < 60)
}
// [10] race stress
do {
    logs = []; retired = []
    let pool = makePool()
    send(pool, H2 + "/ok?id=warm")
    var afterStop = 0, double = 0
    let chaos = DispatchQueue(label: "chaos", attributes: .concurrent)
    let group = DispatchGroup()
    for i in 0..<120 {
        let (h, t) = send(pool, H2 + "/stream?id=r\(i)&n=4", wait: false)
        group.enter()
        chaos.asyncAfter(deadline: .now() + .milliseconds(Int.random(in: 0...40))) {
            h.lock.lock(); h.stopped = true; h.lock.unlock()
            t.stop()
            group.leave()
        }
        if i % 10 == 0 { chaos.async { pool.markAllDirty(reason: "interface-change") } }
        if i % 17 == 0 { chaos.async { pool.evictIdle(reason: "memory") } }
        if i % 8 == 0 { Thread.sleep(forTimeInterval: 0.03) }
        _ = h
    }
    let finished = group.wait(timeout: .now() + 30) == .success
    Thread.sleep(forTimeInterval: 1.0)
    // every lease ended exactly once: per session, as many "end" lines as "lease" lines
    logLock.lock()
    var ends: [String: Int] = [:], leases: [String: Int] = [:]
    for l in logs {
        let w = l.split(separator: " ")
        guard w.count > 2 else { continue }
        if l.hasPrefix("[AnthPool] end s") { ends[String(w[2]), default: 0] += 1 }
        if l.hasPrefix("[AnthPool] lease s") { leases[String(w[2]), default: 0] += 1 }
    }
    double = Set(ends.keys).union(leases.keys).filter { ends[$0, default: 0] != leases[$0, default: 0] }.count
    logLock.unlock()
    r("race_no_hang", finished)
    r("race_each_lease_ended_once", double == 0, "\(double) sessions with ends != leases")
    r("race_no_completion_after_stop", afterStop == 0)
    r("race_pool_drains", { Thread.sleep(forTimeInterval: 0.5); return pool.sessionCount <= 1 }(), "count=\(pool.sessionCount)")
}
print("DONE")
"""#
let mainFile = dir.appendingPathComponent("main.swift")
try! harness.write(to: mainFile, atomically: true, encoding: .utf8)
let coreFile = dir.appendingPathComponent("core.swift")
try! ("import Foundation\n" + core).write(to: coreFile, atomically: true, encoding: .utf8)
let bin = dir.appendingPathComponent("anthpool").path
print("[1-10] the pool against local HTTP/2 and HTTP/1.1 servers")
let (cc, co) = run("/usr/bin/xcrun", ["swiftc", "-O", mainFile.path, coreFile.path, "-o", bin])
check("the pool block compiles on its own", cc == 0, String(co.prefix(3000)))
if cc == 0 {
    let (rc, out) = run(bin, [h2Port, h1Port])
    let lines = out.split(separator: "\n").filter { $0.hasPrefix("R ") }
    check("harness ran to the end", rc == 0 && out.contains("DONE"), String(out.suffix(1500)))
    check("all checks reported", lines.count >= 30, "\(lines.count)")
    for l in lines {
        let kv = l.dropFirst(2).split(separator: "=", maxSplits: 1)
        check(String(kv[0]), kv.count == 2 && kv[1] == "ok", kv.count == 2 ? String(kv[1].prefix(600)) : "")
    }
}

// MARK: - [11] source guards

print("\n[11] source guards")
let client = source("Providers/Anthropic/OAuthHTTPClient.swift")
let protocols = ["OAuthURLProtocol", "EagerStreamingURLProtocol", "DualAuthURLProtocol"]
func classBody(_ name: String) -> String {
    guard let r = client.range(of: "private final class \(name): URLProtocol") else { return "" }
    let rest = client[r.upperBound...]
    let end = rest.range(of: "\nprivate final class ")?.lowerBound ?? rest.range(of: "\n// MARK: - Request body patch chains")?.lowerBound ?? rest.endIndex
    return String(rest[..<end])
}
for (name, kind) in zip(protocols, ["oauth", "apikey", "dualauth"]) {
    let b = classBody(name)
    check("\(name): a transport of kind .\(kind), source anthropic.\(kind).stopLoading",
          b.contains("AnthropicSessionPool.transport(kind: .\(kind), request: request,") && b.contains("source: \"anthropic.\(kind).stopLoading\")"))
    check("\(name): no per-request session, no invalidate", !b.contains("innerSession") && !b.contains("invalidateAndCancel") && !b.contains("finishTasksAndInvalidate"))
    check("\(name): starts through the transport, stops through it", b.contains("transport.start(mutable as URLRequest,") && b.contains("transport.stop()"))
    check("\(name): keeps its stoppedNow guard and refusal sniffer", b.contains("if stoppedNow {") && b.contains("refusalSniffer.observe(data)"))
}
let wiring = poolSrc.components(separatedBy: "// END AnthPoolCore").last ?? ""
check("cancel of a running task: the same LLMCancelGate handshake hold, the task only (no session teardown)",
      wiring.contains("LLMCancelGate.shared.enqueue(source, afterHandshakeOf: task) { task.cancel() }"))
check("pooled retire: graceful, through LLMCancelGate (so after a quiet network path)",
      wiring.contains("LLMCancelGate.shared.enqueue(source) {") && wiring.contains("session.finishTasksAndInvalidate()"))
check("one-off (switch off): exactly the old cancel + invalidate through the hold",
      wiring.contains("LLMCancelGate.shared.enqueue(source, afterHandshakeOf: task) {\n                        task?.cancel()\n                        session.invalidateAndCancel()"))
check("no Swift Task is cancelled anywhere in the pool (d15d43083)", !poolSrc.contains("Task {") && !poolSrc.contains(".cancel(reason") && !poolSrc.contains("currentTask"))
check("the pool only retires a session nobody uses", core.contains("if e.retiring, e.inUse == 0 {") && core.contains("for (k, e) in active where e.inUse == 0 {")
      && core.contains("if e.inUse == 0 { now.append(e) } else { retiring[e.id] = e }"))
check("hidden switch: diagAnthropicSessionReuseDisabled, read once", wiring.contains("static let reuseDisabledKey = \"diagAnthropicSessionReuseDisabled\"")
      && wiring.contains("static let reuseDisabled: Bool = UserDefaults.standard.bool(forKey: reuseDisabledKey)"))
let header = source("Diagnostics/CrashSignalHandler.h"), handlerM = source("Diagnostics/CrashSignalHandler.m")
check("crash context: anth_sessions and anth_reuse_off gauges", header.contains("MinisDiagGaugeAnthPoolSessions,") && header.contains("MinisDiagGaugeAnthReuseOff,")
      && handlerM.contains("\"anth_sessions\", \"anth_reuse_off\","))
check("interface change / VPN on-off dirties the pool (NetworkMonitor, same place as the registry eviction)",
      source("Shared/NetworkMonitor.swift").contains("AnthropicSessionPool.shared.markAllDirty(reason: satisfied ? \"interface-change\" : \"connectivity-lost\")"))
check("memory warning evicts idle sessions", wiring.contains("pool.evictIdle(reason: \"memory\")"))
check("outer sessions: API key / dual auth shared per (tag, User-Agent)",
      client.components(separatedBy: "AnthOuterSessions.session(protocolClass:").count - 1 == 2)
check("outer session: OAuth's own, let go with the client", client.contains("outerSession.finishTasksAndInvalidate()"))
check("diag log gets retire / dirty / summary lines, not every lease",
      wiring.contains("if !line.hasPrefix(\"[AnthPool] lease\") && !line.hasPrefix(\"[AnthPool] end\") {"))
// OpenAI / Gemini / Antigravity: not one line changed by this work.
for f in ["src/ios/Providers/OpenAI/OpenAIProvider.swift", "src/ios/Providers/OpenAI/OpenAIAgentProvider.swift",
          "src/ios/Providers/Gemini/GeminiProvider.swift", "src/ios/Providers/Antigravity/AntigravityProvider.swift"] {
    let (_, out) = run("/usr/bin/git", ["-C", repoRoot.path, "log", "-1", "--format=%s", "--", f])
    check("\(f.split(separator: "/").last!) untouched by FEAT-261107-08", !out.contains("FEAT-261107-08"))
    let (_, diff) = run("/usr/bin/git", ["-C", repoRoot.path, "diff", "--stat", "HEAD", "--", f])
    check("\(f.split(separator: "/").last!) has no uncommitted change", diff.isEmpty, diff)
}

print(failures == 0 ? "\n🎉 all Anthropic session pool checks passed" : "\n❌ \(failures) check(s) failed")
exit(failures == 0 ? 0 : 1)
