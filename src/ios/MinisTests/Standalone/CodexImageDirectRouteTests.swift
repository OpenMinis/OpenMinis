// Tests for [FIX-261105-17] — Codex OAuth image generation goes to
// /backend-api/codex/images/generations first and falls back to
// /backend-api/codex/responses (the iOS twin of Android FIX-261105-16).
//
// Ports (kept in sync by the source pins in section 6):
//   OpenAIProvider.codexImagesEndpointBody / codexImagesEndpointHeaders /
//   codexImagesEndpointShouldTryResponses / isCodexTopLevelModelRejected /
//   codexImageTopLevelCandidates / generateImageViaCodex (control flow)
//                                      — OpenAIProvider.swift, "Codex OAuth image routing"
//   ModelUseOffloadBridge.codexImageTopLevelRanking
//                                      — ModelUseOffloadBridge.swift
//
// Standalone (`swift CodexImageDirectRouteTests.swift`) like its neighbours.
import Foundation

var failures = 0
func check(_ l: String, _ a: Bool, _ e: Bool = true) {
    if a == e { print("  ✅ \(l)") } else { print("  ❌ \(l) — expected \(e), got \(a)"); failures += 1 }
}
func checkEq<T: Equatable>(_ l: String, _ a: T, _ b: T) {
    if a == b { print("  ✅ \(l)") } else { print("  ❌ \(l)\n     expected: \(b)\n     actual:   \(a)"); failures += 1 }
}
func source(_ rel: String) -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func json(_ obj: Any) -> String {
    let d = try! JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
    return String(data: d, encoding: .utf8)!
}

// MARK: - Ports

enum LLMError: Error { case providerError(message: String), invalidAPIKey(detail: String), networkError, rateLimited }

let codexClientVersion = "0.159.0"
let codexImageFallbackTopLevel = "gpt-5.5"
let codexImageMaxTopLevelAttempts = 3

func codexImagesEndpointBody(imageModel: String, prompt: String) -> [String: Any] {
    ["model": imageModel, "prompt": prompt, "n": 1]
}

func codexImagesEndpointHeaders(token: String, accountId: String?, requestId: String, turnId: String) -> [String: String] {
    var h: [String: String] = [
        "Authorization": "Bearer \(token)",
        "Version": codexClientVersion,
        "OpenAI-Beta": "responses=experimental",
        "User-Agent": "codex_cli_rs/\(codexClientVersion) (iOS; arm64)",
        "Originator": "codex_cli_rs",
        "Accept": "application/json",
        "Content-Type": "application/json",
        "x-codex-imagegen-request-id": requestId,
        "x-codex-image-turn-id": turnId,
    ]
    if let accountId, !accountId.isEmpty { h["Chatgpt-Account-Id"] = accountId }
    return h
}

func codexImagesEndpointShouldTryResponses(statusCode: Int) -> Bool {
    (400...499).contains(statusCode) && statusCode != 401 && statusCode != 429
}

func isCodexTopLevelModelRejected(_ error: Error) -> Bool {
    let text: String
    switch error {
    case LLMError.providerError(let message): text = message
    case LLMError.invalidAPIKey(let detail): text = detail
    default: text = "\(error)"
    }
    return text.lowercased().contains("not supported when using codex with a chatgpt account")
}

func codexImageTopLevelCandidates(rankedTextModels: [String], cached: String?) -> [String] {
    var ordered: [String] = []
    for id in [cached].compactMap({ $0 }) + rankedTextModels where !id.isEmpty && !ordered.contains(id) {
        ordered.append(id)
    }
    if ordered.isEmpty { ordered = [codexImageFallbackTopLevel] }
    return Array(ordered.prefix(codexImageMaxTopLevelAttempts))
}

func gptVersionTuple(_ id: String) -> [Int] {
    let afterDigit = id.drop { !$0.isNumber }
    let run = afterDigit.prefix { $0.isNumber || $0 == "." }
    return run.split(separator: ".").compactMap { Int($0) }
}

func codexImageTopLevelRanking(_ models: [(id: String, imageOutput: Bool)]) -> [String] {
    var seen = Set<String>()
    let eligible = models.enumerated().filter { _, m in
        m.id.hasPrefix("gpt-") && !m.id.hasPrefix("gpt-image") && !m.imageOutput && seen.insert(m.id).inserted
    }
    return eligible.sorted { a, b in
        let va = gptVersionTuple(a.element.id), vb = gptVersionTuple(b.element.id)
        if va != vb { return vb.lexicographicallyPrecedes(va) }
        return a.offset < b.offset
    }.map(\.element.id)
}

// generateImageViaCodex's control flow with the two network calls injected.
enum Route { case auto, images, responses }
struct Fallback: Error { let underlying: LLMError }
struct Outcome { var result: String?; var error: Error?; var calls: [String] }

func runCodex(route: Route, hasInputImages: Bool, candidates: [String],
              images: () throws -> String,
              responses: (String) throws -> String) -> Outcome {
    var calls: [String] = []
    do {
        if !hasInputImages && route != .responses {
            calls.append("images")
            do {
                return Outcome(result: try images(), error: nil, calls: calls)
            } catch let f as Fallback {
                guard route == .auto else { throw f.underlying }
            }
        }
        let list = candidates.isEmpty ? [codexImageFallbackTopLevel] : candidates
        for (i, top) in list.enumerated() {
            calls.append("responses:\(top)")
            do {
                return Outcome(result: try responses(top), error: nil, calls: calls)
            } catch where i < list.count - 1 && isCodexTopLevelModelRejected(error) {
                continue
            }
        }
        throw LLMError.providerError(message: "unreachable")
    } catch {
        return Outcome(result: nil, error: error, calls: calls)
    }
}

let refused = LLMError.providerError(message: "[400] The 'gpt-5.5' model is not supported when using Codex with a ChatGPT account.")

// MARK: - 1. Request shape

print("▶️  1. /codex/images/generations request shape")
do {
    for m in ["gpt-image-2", "gpt-image-2.5-sunburst", "gpt-image-2.5-flare"] {
        let body = codexImagesEndpointBody(imageModel: m, prompt: "a sunset")
        checkEq("\(m): body is exactly {model, n, prompt}", json(body), #"{"model":"\#(m)","n":1,"prompt":"a sunset"}"#)
        check("\(m): no reasoning / complexity / stream", body["reasoning"] == nil && body["complexity"] == nil && body["stream"] == nil)
    }
    let h = codexImagesEndpointHeaders(token: "T", accountId: "acc", requestId: "r1", turnId: "t1")
    checkEq("Authorization", h["Authorization"], "Bearer T")
    checkEq("Chatgpt-Account-Id", h["Chatgpt-Account-Id"], "acc")
    checkEq("OpenAI-Beta", h["OpenAI-Beta"], "responses=experimental")
    checkEq("Originator", h["Originator"], "codex_cli_rs")
    checkEq("Codex-style UA", h["User-Agent"], "codex_cli_rs/0.159.0 (iOS; arm64)")
    checkEq("Accept JSON (sync reply, not SSE)", h["Accept"], "application/json")
    checkEq("request id", h["x-codex-imagegen-request-id"], "r1")
    checkEq("turn id", h["x-codex-image-turn-id"], "t1")
    check("no account id → header left out", codexImagesEndpointHeaders(token: "T", accountId: nil, requestId: "r", turnId: "t")["Chatgpt-Account-Id"] == nil)
    check("empty account id → header left out", codexImagesEndpointHeaders(token: "T", accountId: "", requestId: "r", turnId: "t")["Chatgpt-Account-Id"] == nil)
}

// MARK: - 2. When the images endpoint falls back

print("▶️  2. which images-endpoint failures try /codex/responses")
do {
    for code in [400, 403, 404, 405, 415, 422] {
        check("HTTP \(code) → try responses", codexImagesEndpointShouldTryResponses(statusCode: code))
    }
    for code in [401, 429, 500, 502, 503, 200, -1] {
        check("HTTP \(code) → final", !codexImagesEndpointShouldTryResponses(statusCode: code))
    }
}

// MARK: - 3. Outer-model candidates

print("▶️  3. outer model ranking and candidates")
do {
    let models: [(id: String, imageOutput: Bool)] = [
        ("gpt-5.5", false), ("gpt-image-2", true), ("gpt-6.1-terra", false), ("gpt-6.1-sol", false),
        ("gpt-image-2.5-flare", false), ("o4-mini", false), ("gpt-6-luna", false), ("gpt-6.1-terra", false),
    ]
    checkEq("highest version first, ties in list order, no image or non-gpt models, no duplicates",
            codexImageTopLevelRanking(models), ["gpt-6.1-terra", "gpt-6.1-sol", "gpt-6-luna", "gpt-5.5"])
    check("an image-output model never drives the tool", !codexImageTopLevelRanking([("gpt-6-x", true)]).contains("gpt-6-x"))
    checkEq("at most 3 candidates", codexImageTopLevelCandidates(rankedTextModels: ["a", "b", "c", "d"], cached: nil), ["a", "b", "c"])
    checkEq("the cached winner goes first, not repeated", codexImageTopLevelCandidates(rankedTextModels: ["a", "b", "c"], cached: "b"), ["b", "a", "c"])
    checkEq("a cached model no longer listed still goes first", codexImageTopLevelCandidates(rankedTextModels: ["a", "b", "c"], cached: "z"), ["z", "a", "b"])
    checkEq("nothing listed → gpt-5.5", codexImageTopLevelCandidates(rankedTextModels: [], cached: nil), ["gpt-5.5"])
    check("the account refusal is recognised", isCodexTopLevelModelRejected(refused))
    check("other errors are not", !isCodexTopLevelModelRejected(LLMError.providerError(message: "[400] Complexity 'low' is not supported")))
    check("network errors are not", !isCodexTopLevelModelRejected(LLMError.networkError))
}

// MARK: - 4. Routing

print("▶️  4. auto route: images endpoint first, responses as fallback")
do {
    var o = runCodex(route: .auto, hasInputImages: false, candidates: ["gpt-6.1-terra"],
                     images: { "img" }, responses: { _ in "resp" })
    checkEq("images endpoint success → no responses call", o.calls, ["images"])
    checkEq("…returns its image", o.result, "img")

    o = runCodex(route: .auto, hasInputImages: false, candidates: ["gpt-6.1-terra"],
                 images: { throw Fallback(underlying: .providerError(message: "[404]")) }, responses: { _ in "resp" })
    checkEq("fallback-worthy failure → responses", o.calls, ["images", "responses:gpt-6.1-terra"])
    checkEq("…returns the responses image", o.result, "resp")

    o = runCodex(route: .auto, hasInputImages: false, candidates: ["gpt-6.1-terra"],
                 images: { throw LLMError.invalidAPIKey(detail: "HTTP 401") }, responses: { _ in "resp" })
    checkEq("login failure → no fallback", o.calls, ["images"])
    check("…the 401 is the answer", o.error.map { if case LLMError.invalidAPIKey = $0 { return true }; return false } ?? false)

    o = runCodex(route: .auto, hasInputImages: false, candidates: ["x"],
                 images: { throw LLMError.rateLimited }, responses: { _ in "resp" })
    checkEq("rate limit → no fallback", o.calls, ["images"])
    o = runCodex(route: .auto, hasInputImages: false, candidates: ["x"],
                 images: { throw LLMError.networkError }, responses: { _ in "resp" })
    checkEq("network error → no fallback", o.calls, ["images"])

    o = runCodex(route: .auto, hasInputImages: true, candidates: ["gpt-6.1-terra"],
                 images: { "img" }, responses: { _ in "resp" })
    checkEq("input images → straight to responses (images endpoint takes none)", o.calls, ["responses:gpt-6.1-terra"])

    o = runCodex(route: .images, hasInputImages: false, candidates: ["x"],
                 images: { throw Fallback(underlying: .providerError(message: "[404]")) }, responses: { _ in "resp" })
    checkEq("forced images route → no fallback", o.calls, ["images"])
    check("…the underlying error surfaces, not the wrapper", o.error.map { if case LLMError.providerError = $0 { return true }; return false } ?? false)

    o = runCodex(route: .responses, hasInputImages: false, candidates: ["x"],
                 images: { "img" }, responses: { _ in "resp" })
    checkEq("forced responses route → images endpoint skipped", o.calls, ["responses:x"])
}

print("▶️  5. responses route: outer-model fallback")
do {
    var o = runCodex(route: .responses, hasInputImages: false, candidates: ["gpt-5.5", "gpt-6.1-terra", "gpt-6-luna"],
                     images: { "img" }, responses: { top in if top == "gpt-5.5" { throw refused }; return "resp:\(top)" })
    checkEq("refused outer model → next candidate", o.calls, ["responses:gpt-5.5", "responses:gpt-6.1-terra"])
    checkEq("…and its image", o.result, "resp:gpt-6.1-terra")

    o = runCodex(route: .responses, hasInputImages: false, candidates: ["a", "b", "c"],
                 images: { "img" }, responses: { _ in throw refused })
    checkEq("all refused → three tries, no more", o.calls, ["responses:a", "responses:b", "responses:c"])
    check("…the last refusal is the answer", o.error.map(isCodexTopLevelModelRejected) ?? false)

    o = runCodex(route: .responses, hasInputImages: false, candidates: ["a", "b"],
                 images: { "img" }, responses: { _ in throw LLMError.providerError(message: "rejected by safety system") })
    checkEq("any other error → no further candidate", o.calls, ["responses:a"])

    o = runCodex(route: .responses, hasInputImages: false, candidates: [],
                 images: { "img" }, responses: { top in "resp:\(top)" })
    checkEq("no candidates → gpt-5.5", o.result, "resp:gpt-5.5")
}

// MARK: - 6. Source pins

print("▶️  6. shipping sources match the ports")
do {
    let op = source("Providers/OpenAI/OpenAIProvider.swift")
    let bridge = source("NativeOffloads/ModelUseOffloadBridge.swift")
    if op.isEmpty || bridge.isEmpty { print("  ⏭  sources not readable") } else {
        check("endpoint URL", op.contains(#"URL(string: "https://chatgpt.com/backend-api/codex/images/generations")!"#))
        check("body port", op.contains(#"["model": imageModel, "prompt": prompt, "n": 1]"#))
        check("fallback rule port", op.contains("(400...499).contains(statusCode) && statusCode != 401 && statusCode != 429"))
        check("refusal matcher port", op.contains(#"contains("not supported when using codex with a chatgpt account")"#))
        check("candidate cap = 3", op.contains("static let codexImageMaxTopLevelAttempts = 3"))
        check("candidate order port", op.contains("for id in [cached].compactMap({ $0 }) + rankedTextModels where !id.isEmpty && !ordered.contains(id) {"))
        for header in [#""OpenAI-Beta": "responses=experimental","#, #""Originator": "codex_cli_rs","#,
                       #""Accept": "application/json","#, #""x-codex-imagegen-request-id": requestId,"#,
                       #""x-codex-image-turn-id": turnId,"#, #"h["Chatgpt-Account-Id"] = accountId"#] {
            check("header \(header)", op.contains(header))
        }
        check("images endpoint only without input images", op.contains("if inputImages.isEmpty && codexImageRoute != .responses {"))
        check("forced images route rethrows the underlying error", op.contains("guard codexImageRoute == .auto else { throw fallback.underlying }"))
        check("outer-model loop moves on only for a refusal", op.contains("} catch where i < candidates.count - 1 && Self.isCodexTopLevelModelRejected(error) {"))
        check("ranking port", bridge.contains(#"m.id.hasPrefix("gpt-") && !m.id.hasPrefix("gpt-image") && !m.imageOutput && seen.insert(m.id).inserted"#))
        check("bridge calls the routed entry point", bridge.contains("let response = try await openAI.generateImageViaCodex("))
        check("route override is reset each call", bridge.contains("openAI.codexImageRoute = Self.parseCodexImageRoute(inputJSON) ?? .auto"))
        // The images-endpoint body must never pick up the fields that broke the
        // Responses path (FIX-261105-14).
        if let a = op.range(of: "static func codexImagesEndpointBody("),
           let b = op.range(of: "\n    }\n", range: a.upperBound..<op.endIndex) {
            let fn = String(op[a.upperBound..<b.lowerBound])
            check("images body has no reasoning / complexity", !fn.contains("reasoning") && !fn.contains("complexity"))
        } else { check("images body function found", false) }
    }
}

print("\n\(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILURE(S)")")
exit(failures == 0 ? 0 : 1)
