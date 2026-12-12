#!/usr/bin/env swift
// [FIX-261029-08] GH #503: a slow first answer, the re-send after a timeout,
// and a 429 on that re-send.
//
// Report: a ~300k-token request to a local server sent only keepalives for
// over 120 s while the server read it; the watchdog gave up, the request was
// re-sent 70 ms later, the server (one generation at a time, still releasing
// the cancelled one) answered 429, the 429 was "fallen back" to the same
// model 1.6 s later, got 429 again, and the run ended with "Rate limited -
// please try again later": the timeout that started it was gone.
//
//   [1] the shipping LLMError.swift compiled on its own: RateLimitInfo
//       (Retry-After, body summary + redaction, same-model wait, message)
//       and the cause chain (withRateLimitCause / causeText)
//   [2] the shipping ResponseIdleTimeoutSetting.firstAnswerWait (Windows
//       cd930ed3e's rule: 1.2 s per 1000 tokens, cap 600 s, idle wins above)
//   [3] source guards: who uses them
//
// Run: swift RateLimitRetryTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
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

let llmError = source("Providers/LLMError.swift")
let agentProvider = source("Providers/AgentProvider.swift")
guard !llmError.isEmpty,
      let settingBlock = between(agentProvider, "// BEGIN ResponseIdleTimeoutSetting", "// END ResponseIdleTimeoutSetting") else {
    print("❌ a shipping source was not found"); exit(1)
}

let harness = #"""
import Foundation
var out: [String] = []
func R(_ k: String, _ v: Any) { out.append("R \(k)=\(v)") }

// --- Retry-After
let now = Date(timeIntervalSince1970: 1_800_000_000)
let fmt = DateFormatter()
fmt.locale = Locale(identifier: "en_US_POSIX"); fmt.timeZone = TimeZone(identifier: "GMT")
fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
R("ra.secs", RateLimitInfo.parseRetryAfter("12", now: now).map(String.init) ?? "nil")
R("ra.spaces", RateLimitInfo.parseRetryAfter("  7 ", now: now).map(String.init) ?? "nil")
R("ra.fraction", RateLimitInfo.parseRetryAfter("1.2", now: now).map(String.init) ?? "nil")
R("ra.negative", RateLimitInfo.parseRetryAfter("-5", now: now).map(String.init) ?? "nil")
R("ra.date", RateLimitInfo.parseRetryAfter(fmt.string(from: now.addingTimeInterval(20)), now: now).map(String.init) ?? "nil")
R("ra.pastDate", RateLimitInfo.parseRetryAfter(fmt.string(from: now.addingTimeInterval(-60)), now: now).map(String.init) ?? "nil")
R("ra.nil", RateLimitInfo.parseRetryAfter(nil, now: now).map(String.init) ?? "nil")
R("ra.garbage", RateLimitInfo.parseRetryAfter("soon", now: now).map(String.init) ?? "nil")

// --- same-model wait
R("wait.none", RateLimitInfo().sameModelRetryDelay.map(String.init) ?? "nil")
R("wait.0", RateLimitInfo(retryAfterSeconds: 0).sameModelRetryDelay.map(String.init) ?? "nil")
R("wait.12", RateLimitInfo(retryAfterSeconds: 12).sameModelRetryDelay.map(String.init) ?? "nil")
R("wait.30", RateLimitInfo(retryAfterSeconds: 30).sameModelRetryDelay.map(String.init) ?? "nil")
R("wait.31", RateLimitInfo(retryAfterSeconds: 31).sameModelRetryDelay.map(String.init) ?? "nil")

// --- summary + redaction
R("sum.json", RateLimitInfo.summarize(body: #"{"error":{"message":"Server busy: one generation at a time","type":"rate_limit"}}"#) ?? "nil")
R("sum.errString", RateLimitInfo.summarize(body: #"{"error":"busy"}"#) ?? "nil")
R("sum.plain", RateLimitInfo.summarize(body: "Too   many\n requests") ?? "nil")
R("sum.empty", RateLimitInfo.summarize(body: "  \n") ?? "nil")
R("sum.long", RateLimitInfo.summarize(body: String(repeating: "x", count: 500))?.count ?? -1)
let secret = RateLimitInfo.summarize(body: "quota for key sk-abcdefghijklmnop123 exceeded; Authorization: Bearer eyJhbGciOi.xyz api_key=hunter22secret") ?? ""
R("sum.redactKey", !secret.contains("sk-abcdefghijklmnop123") && !secret.contains("eyJhbGciOi") && !secret.contains("hunter22secret") && secret.contains("[redacted]"))
R("sum.keepsWords", secret.hasPrefix("quota for key"))

// --- messages and the cause chain
let bare = LLMError.rateLimited(RateLimitInfo(retryAfterSeconds: 3, detail: "busy"))
R("msg.bare", bare.errorDescription ?? "nil")
R("msg.default", LLMError.rateLimited().errorDescription ?? "nil")
let stall = LLMError.transientError(message: "No response from the server 120 seconds after the request — it had not started answering")
let chained = bare.withRateLimitCause(stall)
R("msg.chained", chained.errorDescription ?? "nil")
R("chain.keepsFirstCause", chained.withRateLimitCause(LLMError.networkError(underlying: URLError(.timedOut))).errorDescription == chained.errorDescription)
// A 429 answering a 429 inherits the first one's cause, or stays bare.
let second = LLMError.rateLimited(RateLimitInfo(detail: "still busy"))
R("chain.inherits", second.withRateLimitCause(chained).rateLimitInfo?.cause ?? "nil")
R("chain.bareStaysBare", second.withRateLimitCause(bare).rateLimitInfo?.cause ?? "nil")
R("chain.nonRateLimitedUnchanged", stall.withRateLimitCause(bare).errorDescription == stall.errorDescription)
R("chain.nilPrior", bare.withRateLimitCause(nil).rateLimitInfo?.cause ?? "nil")
R("msg.periodCause", bare.withRateLimitCause(LLMError.transientError(message: "Timed out.")).errorDescription ?? "nil")
// Classification is unchanged: fallbackable, not retryable.
R("class", "\(bare.isFallbackable)|\(bare.isRetryable)|\(bare.fallbackReason)")

// --- [FEAT-261104-08] Zhipu 1113 on the pay-as-you-go path
func resp(_ u: String) -> HTTPURLResponse { HTTPURLResponse(url: URL(string: u)!, statusCode: 429, httpVersion: nil, headerFields: [:])! }
let b1113 = #"{"error":{"code":"1113","message":"余额不足或无可用资源包,请充值。"}}"#
let zp = RateLimitInfo.from(response: resp("https://open.bigmodel.cn/api/paas/v4/chat/completions"), body: b1113)
R("zhipu.hint", zp.hint != nil)
R("zhipu.msg", zp.message)
R("zhipu.zai", RateLimitInfo.from(response: resp("https://api.z.ai/api/paas/v4/chat/completions"), body: #"{"error":{"code":1113,"message":"x"}}"#).hint != nil)
R("zhipu.codingPath", RateLimitInfo.from(response: resp("https://open.bigmodel.cn/api/coding/paas/v4/chat/completions"), body: b1113).hint == nil)
R("zhipu.otherCode", RateLimitInfo.from(response: resp("https://open.bigmodel.cn/api/paas/v4/chat/completions"), body: #"{"error":{"code":"1302","message":"rate"}}"#).hint == nil)
R("zhipu.otherHost", RateLimitInfo.from(response: resp("https://api.deepseek.com/v1/chat/completions"), body: b1113).hint == nil)
R("zhipu.noHintMsg", RateLimitInfo.from(response: resp("https://api.deepseek.com/v1/chat/completions"), body: "busy").message)
R("zhipu.class", "\(LLMError.rateLimited(zp).isRetryable)")

// --- first-answer wait
func w(_ idle: Int, _ tokens: Int) -> Int { ResponseIdleTimeoutSetting.firstAnswerWait(idleSeconds: idle, promptTokens: tokens) }
R("faw", [w(120, 0), w(120, 50_000), w(120, 300_000), w(120, 500_000), w(120, 1_000_000), w(900, 300_000), w(300, 200_000), w(120, -5)].map(String.init).joined(separator: ","))
print(out.joined(separator: "\n"))
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rate-limit-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
// [FEAT-261104-08] LLMError.swift now calls AppLocalized (the Zhipu hint).
let localizedStub = "import Foundation\nfunc AppLocalized(_ key: String.LocalizationValue, comment: StaticString? = nil) -> String { String(localized: key) }\n"
let files = [("llmerror.swift", llmError), ("setting.swift", "import Foundation\n" + settingBlock), ("stub.swift", localizedStub), ("main.swift", harness)]
for (n, t) in files { try t.write(to: tmp.appendingPathComponent(n), atomically: true, encoding: .utf8) }
let bin = tmp.appendingPathComponent("t")
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc"] + files.map { tmp.appendingPathComponent($0.0).path } + ["-o", bin.path])
print("0. Compile")
check("shipping LLMError.swift + ResponseIdleTimeoutSetting compile on their own", cc == 0)
if cc != 0 { print(ccOut); exit(1) }
let (rc, out) = run(bin.path, [])
check("runner exited", rc == 0)
if rc != 0 { print(out) }
var r: [String: String] = [:]
for line in out.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1).map(String.init)
    if kv.count == 2 { r[kv[0]] = kv[1] }
}

print("\n1. Retry-After")
check("delta-seconds", r["ra.secs"] == "12" && r["ra.spaces"] == "7")
check("a fraction rounds up, a negative is 0", r["ra.fraction"] == "2" && r["ra.negative"] == "0")
check("an HTTP date is seconds from now; a past date is 0", r["ra.date"] == "20" && r["ra.pastDate"] == "0")
check("absent or unreadable -> nil", r["ra.nil"] == "nil" && r["ra.garbage"] == "nil")

print("\n2. Same-model wait (no other model to move to)")
check("no Retry-After -> the short default, 5 s", r["wait.none"] == "5")
check("Retry-After 0 -> 1 s (never a zero wait)", r["wait.0"] == "1")
check("Retry-After up to 30 s is honoured", r["wait.12"] == "12" && r["wait.30"] == "30")
check("Retry-After over 30 s -> no retry (it would only be refused again)", r["wait.31"] == "nil")

print("\n3. Server summary")
check("the JSON error message, not the envelope", r["sum.json"] == "Server busy: one generation at a time")
check("{\"error\":\"text\"} and plain text", r["sum.errString"] == "busy" && r["sum.plain"] == "Too many requests")
check("an empty body gives no summary", r["sum.empty"] == "nil")
check("at most 200 characters plus an ellipsis", r["sum.long"] == "201")
check("keys, bearer tokens and key=value secrets are redacted", r["sum.redactKey"] == "true" && r["sum.keepsWords"] == "true")

print("\n4. Message and cause")
check("a bare 429 says HTTP 429, the Retry-After and the server's words",
      r["msg.bare"] == "Rate limited — please try again later (HTTP 429, retry after 3 s: busy)")
check("with nothing known it still says HTTP 429", r["msg.default"] == "Rate limited — please try again later (HTTP 429)")
check("a 429 on the re-send keeps the timeout that caused it (GH #503)",
      r["msg.chained"] == "No response from the server 120 seconds after the request — it had not started answering; the retry was rate limited (HTTP 429, retry after 3 s: busy)")
check("the first cause is kept", r["chain.keepsFirstCause"] == "true")
check("a cause that ends with a period does not read '.;'", r["msg.periodCause"] == "Timed out; the retry was rate limited (HTTP 429, retry after 3 s: busy)")
check("a 429 answering a chained 429 inherits its cause", r["chain.inherits"]?.hasPrefix("No response from the server 120 seconds") == true)
check("a 429 answering a bare 429 stays bare", r["chain.bareStaysBare"] == "nil")
check("other errors and a nil prior are unchanged", r["chain.nonRateLimitedUnchanged"] == "true" && r["chain.nilPrior"] == "nil")
check("still fallbackable, not retryable, trail reason 'Rate limited'", r["class"] == "true|false|Rate limited")

print("\n5. First-answer wait")
// 0 -> idle; 50k -> 60 < 120 -> idle; 300k -> 360; 500k -> 600; 1M -> cap 600;
// idle 900 above the cap wins; 200k at idle 300 -> 300 (240 < 300); negative -> idle
check("1.2 s per 1000 tokens, at least the idle timeout, at most 600 s unless the idle timeout is higher",
      r["faw"] == "120,120,360,600,600,900,300,120")

print("\n6. Who uses them")
let sse = source("Agent/Chat/AIChatViewModel+SSEStream.swift")
let fb = source("Agent/Chat/AIChatViewModel+Fallback.swift")
let loop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")
let oai = source("Providers/OpenAI/OpenAIProvider.swift")
check("the watchdog uses the first-answer wait until the first event",
      sse.contains("let limit = started ? stallTimeoutSeconds : firstAnswerSeconds")
      && sse.contains("ResponseIdleTimeoutSetting.firstAnswerWait(\n            idleSeconds: Int(stallTimeoutSeconds), promptTokens: promptTokens))"))
check("a not-started timeout says it had not started answering",
      sse.contains("seconds after the request — it had not started answering\"))"))
check("every agent-loop stream is given the request size",
      loop.components(separatedBy: "promptTokens: dispatchInputTokens").count - 1 == 4
      && fb.contains("promptTokens: lastContextTokens"))
check("a re-send after a broken stream waits the ladder's first step (3 s) instead of going at once",
      fb.contains("for attempt in (afterAbandoned == nil ? 0 : 1)...retryDelays.count {")
      && loop.contains("afterAbandoned: streamError") && source("Agent/Chat/AIChatViewModel+Fallback.swift").contains("static let retryDelays = [3, 5, 10, 15, 30]"))
check("a 429 with no other model waits and retries the same model once",
      fb.components(separatedBy: "try await waitBeforeRateLimitRetry(").count - 1 == 3
      && fb.components(separatedBy: "sameModelRateLimitRetried = true").count - 1 == 3)
check("after a 429 the agent loop does not ask the same member again at once",
      loop.contains("skipCurrent: midStreamFbStrategy == .always || streamError.rateLimitInfo != nil,")
      && loop.contains("skipCurrent: retryError.rateLimitInfo != nil,"))
check("OpenAI 429s read Retry-After from the response",
      oai.contains("if statusCode == 429 { return .rateLimited(.from(response: response, body: body)) }")
      && oai.components(separatedBy: ", response: response)").count - 1 >= 4)
check("no provider throws a bare 429 any more",
      ["Providers/Gemini/GeminiProvider.swift", "Providers/Antigravity/AntigravityProvider.swift",
       "Providers/Anthropic/AnthropicProvider.swift", "Providers/OpenAI/OpenAIProvider.swift"]
        .allSatisfy { !source($0).contains("LLMError.rateLimited\n") && !source($0).contains("return .rateLimited\n") })

print("\n9. [FEAT-261104-08] Zhipu Coding Plan key on the pay-as-you-go endpoint")
check("HTTP 429 code 1113 from open.bigmodel.cn gets the Coding Plan hint", r["zhipu.hint"] == "true")
check("…after the server's own words", (r["zhipu.msg"] ?? "").hasPrefix("Rate limited — please try again later (HTTP 429: 余额不足或无可用资源包,请充值。) This may be a GLM Coding Plan key"))
check("api.z.ai too, numeric code", r["zhipu.zai"] == "true")
check("not on the Coding Plan path (there 1113 means the plan ran out)", r["zhipu.codingPath"] == "true")
check("not for another code or another host", r["zhipu.otherCode"] == "true" && r["zhipu.otherHost"] == "true")
check("other 429 messages unchanged", r["zhipu.noHintMsg"] == "Rate limited — please try again later (HTTP 429: busy)")
check("still not retried automatically", r["zhipu.class"] == "false")

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
