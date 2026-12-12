// [FIX-261106-02] (INV-261106-01) LLMCancelGate can hold a teardown until
// the request's TLS connection is past its handshake, at most maxHold.
//
// The BoringSSL double free behind the NO_CRASH_STACK and PC-0 crashes is
// always in ~SSL_HANDSHAKE, which only exists while a handshake is still
// running, so a request is not cancelled in the middle of one.
//
// 1. The gate block, compiled and run with the real clock: a held operation
//    waits for its condition, gives up at maxHold, and does not block the
//    operations behind it.
// 2. pastHandshake against real URLSession tasks and local sockets: a TLS
//    connection that never gets a ServerHello is "not past", a plain-HTTP
//    request whose body has gone out is "past".
// 3. Source guards: the URLSession-task cancel goes through the hold.
//
// Run: swift LLMCancelGateHoldTests.swift   (needs swiftc; ~5 s)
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
let past = between(gateSrc, "// BEGIN pastHandshake (LLMCancelGateHoldTests compiles this)", "// END pastHandshake") ?? ""
check("the gate block and pastHandshake were found", block.contains("final class LLMCancelGate") && past.contains("static func pastHandshake"))

let program = """
import Foundation
\(block)
extension LLMCancelGate {
    static func defaultBreadcrumb(_ line: String) {}
\(past)
}
func up() -> TimeInterval { ProcessInfo.processInfo.systemUptime }
let lock = NSLock()
var crumbs: [String] = []
var ran: [String: TimeInterval] = [:]
var order: [String] = []
func mark(_ s: String) { lock.lock(); ran[s] = up(); order.append(s); lock.unlock() }
let gate = LLMCancelGate(spacing: 0.1, maxHold: 0.8, pollInterval: 0.05, label: "hold-gate",
                         breadcrumb: { l in lock.lock(); crumbs.append(l); lock.unlock() })

// --- 1. the hold
let t0 = up()
var flag = false
gate.enqueue("held", holdingUntil: { lock.lock(); defer { lock.unlock() }; return flag }) { mark("held") }
gate.enqueue("never", holdingUntil: { false }) { mark("never") }
gate.enqueue("ready", holdingUntil: { true }) { mark("ready") }
gate.enqueue("plain") { mark("plain") }
DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { lock.lock(); flag = true; lock.unlock() }
let done = DispatchSemaphore(value: 0)
DispatchQueue.global().asyncAfter(deadline: .now() + 1.6) { done.signal() }
done.wait()
lock.lock()
func at(_ s: String) -> Double { ran[s].map { $0 - t0 } ?? -1 }
print("held=\\(at("held"))")
print("never=\\(at("never"))")
print("ready=\\(at("ready"))")
print("plain=\\(at("plain"))")
print("order=\\(order.joined(separator: " "))")
print("holdcrumbs=\\(crumbs.filter { $0.contains("] hold src=") }.count)")
print("heldcrumb=\\(crumbs.first { $0.contains("src=held ") && $0.contains("] run #") } ?? "")")
print("nevercrumb=\\(crumbs.first { $0.contains("src=never ") && $0.contains("] run #") } ?? "")")
print("readycrumb=\\(crumbs.first { $0.contains("src=ready ") && $0.contains("] run #") } ?? "")")
lock.unlock()

// --- 2. pastHandshake on real tasks
func listener() -> (Int32, UInt16) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
    listen(fd, 4)
    _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
    return (fd, UInt16(bigEndian: addr.sin_port))
}
// A server that accepts and reads forever, never answering anything.
func silent(_ fd: Int32) {
    Thread.detachNewThread {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 { return }
            Thread.detachNewThread { var b = [UInt8](repeating: 0, count: 4096); while read(c, &b, b.count) > 0 {} }
        }
    }
}
let cfg = URLSessionConfiguration.ephemeral
cfg.connectionProxyDictionary = [:]
let session = URLSession(configuration: cfg)
let (tlsFd, tlsPort) = listener(); silent(tlsFd)
let (httpFd, httpPort) = listener(); silent(httpFd)
func post(_ url: String) -> URLSessionTask {
    var r = URLRequest(url: URL(string: url)!)
    r.httpMethod = "POST"
    return session.uploadTask(with: r, from: Data(repeating: 0x41, count: 2048))
}
let notResumed = post("https://127.0.0.1:\\(tlsPort)/v1/messages")
print("notresumed=\\(LLMCancelGate.pastHandshake(notResumed))")
let tls = post("https://127.0.0.1:\\(tlsPort)/v1/messages"); tls.resume()
let http = post("http://127.0.0.1:\\(httpPort)/v1/messages"); http.resume()
Thread.sleep(forTimeInterval: 1.0)
print("tls=\\(LLMCancelGate.pastHandshake(tls)) sent=\\(tls.countOfBytesSent)")
print("http=\\(LLMCancelGate.pastHandshake(http)) sent=\\(http.countOfBytesSent)")
tls.cancel()
Thread.sleep(forTimeInterval: 0.3)
print("cancelled=\\(LLMCancelGate.pastHandshake(tls))")
print("nil=\\(LLMCancelGate.pastHandshake(nil))")
"""

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cancelgate-hold-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
let file = dir.appendingPathComponent("main.swift")
try? program.write(to: file, atomically: true, encoding: .utf8)
let exe = dir.appendingPathComponent("t").path
let (cc, ccOut) = run(["xcrun", "swiftc", "-suppress-warnings", "-o", exe, file.path])
check("the gate and pastHandshake compile on their own", cc == 0, ccOut)
if cc == 0 {
    let (_, out) = run([exe])
    var v: [String: String] = [:]
    for line in out.split(separator: "\n") {
        let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
        if parts.count == 2 { v[parts[0]] = parts[1] }
    }
    func d(_ k: String) -> Double { Double(v[k] ?? "") ?? -1 }
    print("▶️  the hold, run for real")
    check("an operation that is not held runs at once, past the held ones", d("ready") >= 0 && d("ready") < 0.1, "\(d("ready"))")
    check("operations behind a held one are not blocked", d("plain") >= 0 && d("plain") < 0.3, "\(d("plain"))")
    check("a held operation runs once its condition turns true", d("held") >= 0.39 && d("held") < 0.6, "\(d("held"))")
    check("a condition that never turns true gives up at maxHold", d("never") >= 0.79 && d("never") < 1.0, "\(d("never"))")
    check("order: ready, plain, held, never", v["order"] == "ready plain held never", v["order"] ?? "?")
    check("one hold breadcrumb per held operation", v["holdcrumbs"] == "2", v["holdcrumbs"] ?? "?")
    check("a released hold says how long it waited",
          (v["heldcrumb"] ?? "").range(of: #"src=held waited=\d+ms depth=\d+ held=\d+ms$"#, options: .regularExpression) != nil, v["heldcrumb"] ?? "")
    check("a hold that timed out says so", (v["nevercrumb"] ?? "").hasSuffix(" held=timeout"), v["nevercrumb"] ?? "")
    check("an operation never held keeps the old breadcrumb",
          (v["readycrumb"] ?? "").range(of: #"src=ready waited=\d+ms depth=\d+$"#, options: .regularExpression) != nil, v["readycrumb"] ?? "")
    print("▶️  pastHandshake on real URLSession tasks")
    check("a task not resumed yet has no connection to protect", v["notresumed"] == "true")
    check("a TLS connection still waiting for the ServerHello is not past it", (v["tls"] ?? "").hasPrefix("false sent=0"), v["tls"] ?? "?")
    check("a request whose body has gone out is past it", (v["http"] ?? "").hasPrefix("true"), v["http"] ?? "?")
    check("a cancelled task is past it", v["cancelled"] == "true")
    check("no task means nothing to wait for", v["nil"] == "true")
}
try? FileManager.default.removeItem(at: dir)

print("▶️  sources")
check("the URLSession-task cancel waits for the handshake",
      gateSrc.contains("enqueue(source, afterHandshakeOf: task) { task.cancel() }"))
check("the hold is at most 3 s", gateSrc.contains("maxHold: TimeInterval = 3.0,"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
