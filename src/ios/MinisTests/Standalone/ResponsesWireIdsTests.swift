#!/usr/bin/env swift
// [FIX-261102-09] Tool ids replayed to the OpenAI Responses API are legal.
//
// A long session that ran on a Chat Completions upstream stores that
// upstream's call ids verbatim, and some carry a colon (shell_execute:3). When
// the session moved to GPT over Responses, the function_call item id was built
// as "fc_syn_" + the last 24 characters of the call id with no character
// check, and the request was refused on every retry:
//   400 Invalid 'input[11].id': 'fc_syn_shell_execute:3'
// Same gap as Windows dabfb2b6e (FIX-261102-04).
//
//   [1] ResponsesWireIds (compiled as shipped): legal ids unchanged, illegal
//       ones rewritten, call and output agree, no collision, stable
//   [2] the shipping convertMessagesResponsesAPI + sanitizeResponsesToolPairing
//       (compiled by name from the current sources): the request body POSTed
//       to a local mock server that applies the id rule; what it received is
//       what is asserted on. No real endpoint, no key.
//   [3] source guards
//
// Run: swift ResponsesWireIdsTests.swift   (needs swiftc; the SwiftAnthropic
// checkout under build/DerivedData-sim-feat04 or build/DerivedData)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repoRoot = iosRoot.deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
func run(_ args: [String], timeout: TimeInterval = 900) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = args
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("rwi-\(UUID().uuidString).out")
    FileManager.default.createFile(atPath: file.path, contents: nil)
    guard let h = try? FileHandle(forWritingTo: file) else { return (-1, "") }
    p.standardOutput = h; p.standardError = h
    do { try p.run() } catch { return (-1, "\(error)") }
    let deadline = Date().addingTimeInterval(timeout)
    while p.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
    if p.isRunning { p.terminate() }
    p.waitUntilExit(); try? h.close()
    defer { try? FileManager.default.removeItem(at: file) }
    return (p.terminationStatus, (try? String(contentsOf: file, encoding: .utf8)) ?? "")
}
func fnv(_ s: String) -> String { var h: UInt64 = 0xcbf29ce484222325; for b in s.utf8 { h ^= UInt64(b); h = h &* 0x100000001b3 }; return String(h, radix: 16) }

let OAI = "Providers/OpenAI/OpenAIAgentProvider.swift"
let oai = source(OAI), agentProvider = source("Providers/AgentProvider.swift")

// MARK: [1] pure
print("[1] ResponsesWireIds, compiled as shipped")
if let block = between(agentProvider, "// BEGIN WireToolId", "// END WireToolId"), block.contains("struct ResponsesWireIds") {
    let harness = """
    import Foundation
    import CryptoKit
    \(block)
    func p(_ k: String, _ v: Any) { print("\\(k)=\\(v)") }
    let long = "shell_execute:" + String(repeating: "a", count: 30)
    var ids = ResponsesWireIds(calls: [
        (callId: "call_legal-1", fcId: "fc_abc_DEF-9"),   // both legal
        (callId: "shell_execute:3", fcId: nil),           // the reported id
        (callId: "shell_execute-3", fcId: nil),           // legal: owns the name, though it comes second
        (callId: "shell_execute:4", fcId: "fc_bad:id"),   // illegal captured item id
        (callId: "call_x", fcId: "item_123"),             // no fc_ prefix
        (callId: ":::", fcId: nil),                       // nothing readable left
        (callId: "工具:1", fcId: nil),
        (callId: "aaaaaaaaaaaaaaaaaaaaaaaaaaaa:1", fcId: nil),
        (callId: "bbbbbbbbbbbbbbbbbbbbbbbbbbbb:1", fcId: nil),   // shares its last 24 once rewritten
        (callId: long, fcId: nil),
    ])
    p("legal.call", ids.call("call_legal-1"))
    p("legal.item", ids.item(callId: "call_legal-1", fcId: "fc_abc_DEF-9"))
    p("legal.owner", ids.call("shell_execute-3"))
    p("colon.call", ids.call("shell_execute:3"))
    p("colon.item", ids.item(callId: "shell_execute:3", fcId: nil))
    p("legalsyn.item", ids.item(callId: "shell_execute-3", fcId: nil))
    p("badfc.call", ids.call("shell_execute:4"))
    p("badfc.item", ids.item(callId: "shell_execute:4", fcId: "fc_bad:id"))
    p("nofc.item", ids.item(callId: "call_x", fcId: "item_123"))
    p("blank.call", ids.call(":::"))
    p("cjk.call", ids.call("工具:1"))
    p("tail.a", ids.item(callId: "aaaaaaaaaaaaaaaaaaaaaaaaaaaa:1", fcId: nil))
    p("tail.b", ids.item(callId: "bbbbbbbbbbbbbbbbbbbbbbbbbbbb:1", fcId: nil))
    p("rewritten", ids.rewrittenCount)
    let order2 = ResponsesWireIds(calls: [(callId: "shell_execute-3", fcId: nil), (callId: "shell_execute:3", fcId: nil)])
    p("order.same", order2.call("shell_execute:3") == ids.call("shell_execute:3"))
    let all = ["call_legal-1", "shell_execute:3", "shell_execute-3", "shell_execute:4", "call_x", ":::", "工具:1",
               "aaaaaaaaaaaaaaaaaaaaaaaaaaaa:1", "bbbbbbbbbbbbbbbbbbbbbbbbbbbb:1", long].map { ids.call($0) }
    p("distinct", Set(all).count == all.count)
    p("alllegal", all.allSatisfy { $0.count <= ResponsesWireIds.maxLength && $0.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil })
    """
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rwi-pure-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("main.swift")
    try! harness.write(to: file, atomically: true, encoding: .utf8)
    let exe = dir.appendingPathComponent("t").path
    let (cc, ccOut) = run(["xcrun", "swiftc", "-o", exe, file.path])
    check("the WireToolId block compiles alone", cc == 0, String(ccOut.suffix(800)))
    var o: [String: String] = [:]
    if cc == 0 {
        for line in run([exe]).1.split(separator: "\n") {
            let kv = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            if kv.count == 2 { o[kv[0]] = kv[1] }
        }
    }
    func is_(_ label: String, _ k: String, _ want: String) { check(label, o[k] == want, "got \(o[k] ?? "<missing>") want \(want)") }
    func ok(_ label: String, _ k: String, _ pattern: String) {
        check(label, o[k]?.range(of: pattern, options: .regularExpression) != nil, "got \(o[k] ?? "<missing>")")
    }
    is_("a legal call_id stays byte for byte", "legal.call", "call_legal-1")
    is_("a legal captured fc_ id stays byte for byte", "legal.item", "fc_abc_DEF-9")
    is_("a legal id keeps its name though an illegal one rewrites to it first", "legal.owner", "shell_execute-3")
    ok("the reported call id is rewritten, not to the taken name", "colon.call", "^call_[0-9a-f]{35}$")
    ok("…its item id is legal", "colon.item", "^fc_syn_[A-Za-z0-9_-]+$")
    is_("a legal call id keeps the fc_syn_ form unchanged", "legalsyn.item", "fc_syn_shell_execute-3")
    is_("an illegal call id: bad characters become dashes", "badfc.call", "shell_execute-4")
    is_("an illegal captured item id is replaced", "badfc.item", "fc_syn_shell_execute-4")
    is_("a non-fc_ captured item id is replaced, as before", "nofc.item", "fc_syn_call_x")
    ok("nothing readable left: the hash form", "blank.call", "^call_[0-9a-f]{35}$")
    ok("non-ASCII: only legal characters", "cjk.call", "^[A-Za-z0-9_-]+$")
    check("item ids sharing their last 24 characters stay distinct", o["tail.a"] != nil && o["tail.a"] != o["tail.b"], "\(o["tail.a"] ?? "") \(o["tail.b"] ?? "")")
    is_("the rewritten count (for the log) counts ids, not occurrences", "rewritten", "7")
    is_("the result does not depend on who comes first", "order.same", "true")
    is_("all wire call ids are distinct", "distinct", "true")
    is_("all wire call ids are legal and within 64", "alllegal", "true")
} else {
    check("struct ResponsesWireIds exists in the WireToolId block of AgentProvider.swift", false)
}

// MARK: [2] the shipping conversion, through a mock server
print("[2] the shipping conversion, request body received by a mock server")
func decl(_ text: String, _ name: String) -> String? {
    guard let r = text.range(of: name) else { return nil }
    let lineStart = text[..<r.lowerBound].lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
    let chars = Array(text[lineStart...])
    let first = String(chars.prefix { $0 != "\n" })
    if !first.contains("func "), !first.trimmingCharacters(in: .whitespaces).hasSuffix("{") { return first }
    var depth = 0, i = 0, inStr = false, esc = false
    while i < chars.count {
        let c = chars[i]
        if inStr {
            if esc { esc = false } else if c == "\\" { esc = true } else if c == "\"" { inStr = false }
        } else if c == "/", i + 1 < chars.count, chars[i + 1] == "/" {
            while i < chars.count, chars[i] != "\n" { i += 1 }
            continue
        } else if c == "\"" { inStr = true }
        else if c == "{" { depth += 1 }
        else if c == "}" { depth -= 1; if depth == 0 { return String(chars[0...i]) } }
        i += 1
    }
    return nil
}
let names = ["static let encryptedReasoningMarker", "static let responsesAPIProviderKind", "var reasoningUpstreamIdentity: String {",
             "func convertMessagesResponsesAPI(_ messages: [AgentMessage]) -> [[String: Any]] {",
             "static func sanitizeResponsesToolPairing(", "private static func splitResponsesAPIIds(",
             "private static func capResponsesId(", "private static let maxResponsesAPIIdLength"]
var slices: [String] = [], missing: [String] = []
for n in names { if let d = decl(oai, n) { slices.append(d) } else { missing.append(n) } }
check("the conversion's declarations are found by name", missing.isEmpty, missing.joined(separator: ", "))

let harnessMain = """
// GENERATED by ResponsesWireIdsTests.swift from the current sources.
import Foundation
import Network
import SwiftAnthropic

struct AppLogger {
    init(category: String = "") {}
    func info(_ s: @autoclosure () -> String) {}
    func warning(_ s: @autoclosure () -> String) {}
    func error(_ s: @autoclosure () -> String) {}
}
let logger = AppLogger()
func AppLocalized(_ key: String.LocalizationValue, comment: StaticString? = nil) -> String { String(localized: key) }
enum ModelsDevAPI { static func enrichModel(_ m: LLMModel) -> LLMModel { m } }
enum XAIModelsAPI { static var allModels: [LLMModel] { [] } }
enum KimiModelsAPI { static var allModels: [LLMModel] { [] } }
enum VisionGroupResolver { static func visionImagePathNote(linuxPath: String?) -> String? { nil } }
final class OpenAIAgentProvider {
    struct ProviderShim { var customBaseURL: String? = nil; var isMistral = false; var isCerebras = false }
    let model: LLMModel
    let provider = ProviderShim()
    init(model: LLMModel) { self.model = model }
\(slices.joined(separator: "\n"))
}

/// The id rule of the real endpoint, as its 400 words it.
func refusal(_ input: [[String: Any]]) -> String? {
    for (i, item) in input.enumerated() where (item["type"] as? String) == "function_call" {
        let id = item["id"] as? String ?? ""
        if id.range(of: "^fc_[A-Za-z0-9_-]+$", options: .regularExpression) == nil {
            return "Invalid 'input[\\(i)].id': '\\(id)'"
        }
    }
    return nil
}

/// A local HTTP/1.1 server: reads one POST, answers 200 or the 400, keeps the body.
final class Mock {
    let listener = try! NWListener(using: .tcp, on: .any)
    var received = Data()
    func start() -> UInt16 {
        let up = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { up.signal() } }
        listener.newConnectionHandler = { c in
            c.start(queue: .global())
            self.read(c, Data())
        }
        listener.start(queue: .global())
        up.wait()
        return listener.port!.rawValue
    }
    func read(_ c: NWConnection, _ soFar: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, done, _ in
            var buf = soFar
            if let data { buf.append(data) }
            if let sep = buf.range(of: Data("\\r\\n\\r\\n".utf8)),
               let head = String(data: buf[..<sep.lowerBound], encoding: .utf8),
               let lenLine = head.lowercased().split(separator: "\\r\\n").first(where: { $0.hasPrefix("content-length:") }),
               let len = Int(lenLine.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)),
               buf.count - sep.upperBound >= len {
                let body = Data(buf[sep.upperBound...])
                self.received = body
                let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
                let bad = refusal(obj?["input"] as? [[String: Any]] ?? [])
                let payload = bad ?? "ok"
                let line = bad == nil ? "200 OK" : "400 Bad Request"
                let resp = "HTTP/1.1 \\(line)\\r\\nContent-Length: \\(payload.utf8.count)\\r\\nConnection: close\\r\\n\\r\\n\\(payload)"
                c.send(content: Data(resp.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
                return
            }
            if !done { self.read(c, buf) }
        }
    }
}

func post(port: UInt16, input: [[String: Any]]) -> (Int, String) {
    var req = URLRequest(url: URL(string: "http://127.0.0.1:\\(port)/v1/responses")!)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try! JSONSerialization.data(withJSONObject: ["model": "gpt-test", "store": false, "input": input])
    let done = DispatchSemaphore(value: 0)
    var out = (0, "")
    URLSession.shared.dataTask(with: req) { d, r, _ in
        out = ((r as? HTTPURLResponse)?.statusCode ?? 0, d.flatMap { String(data: $0, encoding: .utf8) } ?? "")
        done.signal()
    }.resume()
    done.wait()
    return out
}

func use(_ id: String) -> AgentContentPart { .toolUse(id: id, name: "shell_execute", input: ["command": "ls"]) }
func res(_ id: String, _ c: String) -> AgentContentPart { .toolResult(id: id, name: "shell_execute", content: c, isError: false) }
func turn(_ parts: [AgentContentPart], _ role: AgentMessage.Role) -> AgentMessage { AgentMessage(role: role, parts: parts) }

/// Long session: legal Responses ids first, then a Kimi-shaped upstream.
let history: [AgentMessage] = [
    turn([.text("start")], .user),
    turn([use("call_Ab3dE5fG7hI9jK1lM3nO5pQ7|fc_0123456789abcdef")], .assistant),
    turn([res("call_Ab3dE5fG7hI9jK1lM3nO5pQ7|fc_0123456789abcdef", "one")], .user),
    turn([use("plain_call_2")], .assistant),
    turn([res("plain_call_2", "two")], .user),
    turn([use("shell_execute:3"), use("functions.shell_execute:4")], .assistant),
    turn([res("shell_execute:3", "three"), res("functions.shell_execute:4", "four")], .user),
    turn([use("shell_execute:5|fc_bad:id")], .assistant),
    turn([res("shell_execute:5|fc_bad:id", "five")], .user),
    turn([res("orphan:9", "no call")], .user),
    turn([use("trailing:6")], .assistant),
]
let model = LLMModel(id: "gpt-test", displayName: "gpt", provider: "OpenAI")
let provider = OpenAIAgentProvider(model: model)
let input = provider.convertMessagesResponsesAPI(history)
let mock = Mock()
let port = mock.start()
let (status, text) = post(port: port, input: input)
let got = ((try? JSONSerialization.jsonObject(with: mock.received)) as? [String: Any])?["input"] as? [[String: Any]] ?? []
func emit(_ k: String, _ v: Any) {
    let d = try! JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed])
    print("R \\(k)=" + String(data: d, encoding: .utf8)!)
}
emit("status", status); emit("reply", text)
emit("calls", got.filter { $0["type"] as? String == "function_call" }.map { ["id": $0["id"] as? String ?? "", "call_id": $0["call_id"] as? String ?? ""] })
emit("outputs", got.filter { $0["type"] as? String == "function_call_output" }.map { ["call_id": $0["call_id"] as? String ?? "", "output": $0["output"] as? String ?? ""] })
emit("again", provider.convertMessagesResponsesAPI(history).map { ($0["id"] as? String ?? "") + "/" + ($0["call_id"] as? String ?? "") })
emit("first", input.map { ($0["id"] as? String ?? "") + "/" + ($0["call_id"] as? String ?? "") })
"""

func harnessFiles() -> (whole: [String], sdk: String, anthropic: URL?) {
    let whole = ["Providers/AgentProvider.swift", "Agent/Chat/ChatStoreModels.swift", "Providers/LLMTypes.swift", "Providers/ProviderTypes.swift",
                 "Providers/ThinkingLevelCatalog.swift", "Providers/Gemini/GeminiWireFormat.swift"].map { iosRoot.appendingPathComponent($0).path }
    let sdk = run(["xcrun", "--sdk", "macosx", "--show-sdk-path"]).1.trimmingCharacters(in: .whitespacesAndNewlines)
    let found = ["build/DerivedData-sim-feat04", "build/DerivedData", "build/DerivedData-dev-feat03"]
        .map { repoRoot.appendingPathComponent($0 + "/SourcePackages/checkouts/SwiftAnthropic/Sources/Anthropic") }
        .first { FileManager.default.fileExists(atPath: $0.path) }
    return (whole, sdk, found)
}
var R: [String: Any] = [:]
let hf = harnessFiles()
if missing.isEmpty, let anthropic = hf.anthropic {
    let catalyst = ["-target", "arm64-apple-ios17.0-macabi", "-sdk", hf.sdk, "-Fsystem", "\(hf.sdk)/System/iOSSupport/System/Library/Frameworks",
                    "-L", "\(hf.sdk)/System/iOSSupport/usr/lib"]
    let key = fnv(harnessMain + hf.whole.map { (try? String(contentsOfFile: $0, encoding: .utf8)) ?? $0 }.joined())
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rwi-\(key)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let mainFile = dir.appendingPathComponent("main.swift")
    try! harnessMain.write(to: mainFile, atomically: true, encoding: .utf8)
    let exe = dir.appendingPathComponent("harness").path
    var built = FileManager.default.fileExists(atPath: exe)
    if !built {
        let saFiles = (FileManager.default.enumerator(atPath: anthropic.path)?.allObjects as? [String] ?? [])
            .filter { ($0.hasPrefix("Public/Parameters") || $0.hasPrefix("Public/ResponseModels") || $0 == "Public/Model.swift") && $0.hasSuffix(".swift") }
            .map { anthropic.appendingPathComponent($0).path }
        let sa = dir.appendingPathComponent("sa")
        try? FileManager.default.createDirectory(at: sa, withIntermediateDirectories: true)
        let (s1, o1) = run(["xcrun", "swiftc"] + catalyst + ["-parse-as-library", "-emit-library", "-static", "-emit-module", "-module-name", "SwiftAnthropic",
                           "-emit-module-path", sa.appendingPathComponent("SwiftAnthropic.swiftmodule").path, "-o", sa.appendingPathComponent("libSwiftAnthropic.a").path] + saFiles)
        check("SwiftAnthropic subset builds", s1 == 0, String(o1.suffix(800)))
        let (s2, o2) = run(["xcrun", "swiftc"] + catalyst + ["-I", sa.path, "-L", sa.path, "-lSwiftAnthropic", "-suppress-warnings", "-o", exe, mainFile.path] + hf.whole)
        check("the harness builds around the shipping conversion", s2 == 0,
              o2.components(separatedBy: "\n").filter { $0.contains("error:") }.prefix(12).joined(separator: "\n"))
        built = s2 == 0
    }
    if built {
        let (rs, rout) = run([exe], timeout: 60)
        check("the harness ran", rs == 0, String(rout.suffix(600)))
        for line in rout.components(separatedBy: "\n") where line.hasPrefix("R ") {
            let kv = line.dropFirst(2)
            guard let eq = kv.firstIndex(of: "=") else { continue }
            R[String(kv[..<eq])] = (try? JSONSerialization.jsonObject(with: Data(kv[kv.index(after: eq)...].utf8), options: [.fragmentsAllowed])) ?? ""
        }
    }
} else {
    check("a SwiftAnthropic checkout exists (build the app once)", hf.anthropic != nil)
}
let calls = (R["calls"] as? [[String: String]]) ?? []
let outputs = (R["outputs"] as? [[String: String]]) ?? []
print("  mock server: status=\(R["status"] ?? "?") reply=\(R["reply"] ?? "?")")
for c in calls { print("    function_call id=\(c["id"] ?? "") call_id=\(c["call_id"] ?? "")") }
for o in outputs { print("    function_call_output call_id=\(o["call_id"] ?? "") output=\(o["output"] ?? "")") }
check("the mock server accepted the request (200)", (R["status"] as? Int) == 200, "got \(R["status"] ?? "?"): \(R["reply"] ?? "")")
check("every function_call was received (none dropped)", calls.count == 6, "\(calls.count)")
let legalItem = "^fc_[A-Za-z0-9_-]+$", legalCall = "^[A-Za-z0-9_-]{1,64}$"
check("every input[].id received is legal", !calls.isEmpty && calls.allSatisfy { $0["id"]?.range(of: legalItem, options: .regularExpression) != nil })
check("every call_id received is legal", !calls.isEmpty && calls.allSatisfy { $0["call_id"]?.range(of: legalCall, options: .regularExpression) != nil })
check("every output call_id received is legal and answers a call",
      !outputs.isEmpty && outputs.allSatisfy { o in calls.contains { $0["call_id"] == o["call_id"] } && o["call_id"]?.range(of: legalCall, options: .regularExpression) != nil })
check("legal ids went out byte for byte",
      calls.first?["call_id"] == "call_Ab3dE5fG7hI9jK1lM3nO5pQ7" && calls.first?["id"] == "fc_0123456789abcdef"
      && calls.dropFirst().first?["call_id"] == "plain_call_2" && calls.dropFirst().first?["id"] == "fc_syn_plain_call_2")
check("each result stayed with its call (pairing repair runs on the rewritten ids)",
      ["one", "two", "three", "four", "five"].allSatisfy { w in outputs.contains { $0["output"] == w } })
check("the orphan output was dropped by the pairing repair", !outputs.contains { $0["output"] == "no call" })
check("the trailing call got no placeholder output (mid-round, unchanged)", outputs.count == 5, "\(outputs.count)")
check("rebuilding the request gives the same ids", (R["first"] as? [String]) != nil && (R["first"] as? [String]) == (R["again"] as? [String]))

// MARK: [3] source
print("[3] source guards")
check("the conversion maps every id through one per-request map",
      oai.contains("let wireIds = ResponsesWireIds(calls:") && oai.contains("\"call_id\": wireIds.call(safeCallId),"))
check("the output side goes through the same map", oai.contains("\"call_id\": wireIds.call(Self.capResponsesId(callId)),"))
check("sanitizeResponsesToolPairing is not touched by the fix", !(decl(oai, "static func sanitizeResponsesToolPairing(") ?? "").contains("ResponsesWireIds"))
check("the rewrite logs a count, never an id", oai.contains("[ToolId] protocol=responses rewritten="))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
