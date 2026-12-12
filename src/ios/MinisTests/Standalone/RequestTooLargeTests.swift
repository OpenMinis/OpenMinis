// [FIX-261029-04] OpenMinis#485: "[413] 请求体过大" was not recognised, so the
// turn fell back to the same relay and Retry resent the same request forever.
//
// Runs the REAL ContextSizeMeter code: the classifier and the image-limit
// ladder are cut out of Agent/Chat/ContextPolicy.swift (from overflowMarkers to
// the end of leadingStatus), wrapped in `enum ContextSizeMeter`, and executed
// together with the checks below. Plus drift guards on the recovery wiring.
//
// Run: swift src/ios/MinisTests/Standalone/RequestTooLargeTests.swift

import Foundation

let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

var failures = 0
func check(_ ok: Bool, _ what: String) {
    if ok { print("  ✓ \(what)") } else { failures += 1; print("  ❌ \(what)") }
}

// MARK: - Drift guards

let policy = source("Agent/Chat/ContextPolicy.swift")
let budget = source("Agent/Chat/AIChatViewModel+RequestBudget.swift")
let fallback = source("Agent/Chat/AIChatViewModel+Fallback.swift")
let catalog = source("Localizable.xcstrings")

print("drift guards")
let groupFallback = fallback.components(separatedBy: "    func streamWithGroupFallback(\n").dropFirst().first?
    .components(separatedBy: "    func streamWithGroupFallbackUntilContent(").first ?? ""
check(groupFallback.contains("if let prior = priorError, let rebuilt = try rebudgetAfterTooLarge(prior, messages: requestMessages)"),
      "a stream that broke with a size refusal resends smaller")
check(groupFallback.contains("if let rebuilt = try rebudgetAfterTooLarge(error, messages: requestMessages) {\n                    requestMessages = rebuilt\n                    continue"),
      "a refused request is resent to the same entry, before the fallback")
check(groupFallback.contains("messages: requestMessages,") && !groupFallback.contains("messages: messages,"),
      "every send in streamWithGroupFallback uses requestMessages")
check(budget.contains("if raw.contains(requestTooLargeFinalMessage) { return raw }"),
      "the final error is not replaced by the compressor hint")
check(budget.contains("perImageMaxBytes: caps?.perImage) else { return messages }"),
      "applyRequestImageBudget applies the session's limits")
check(budget.contains("requestImagePerImageMaxBytes: currentRequestImageLimits.perImageBytes"),
      "the request builder gets the session's limits")
check(budget.contains("if kept + effective <= maxBytes, effective <= (perImageMaxBytes ?? Int.max) {"),
      "the planner honours the per-image cap")
for key in [
    "This request is too large for the provider, even with images left out. Remove earlier images from the chat, or start a new chat.",
    "The provider refused an image as too large, so images over %@ are no longer sent to the model. Your chat still has them.",
    "The provider refused the request as too large, so fewer images are sent to the model from now on (up to %@). Your chat still has every image.",
] {
    check(catalog.contains("\"\(key)\" : {"), "localized: \(key.prefix(50))…")
}

// MARK: - The real code

guard let start = policy.range(of: "    static let overflowMarkers = ["),
      let lead = policy.range(of: "    private static func leadingStatus("),
      let end = policy.range(of: "\n    }\n", range: lead.upperBound..<policy.endIndex) else {
    print("❌ could not cut the classifier out of ContextPolicy.swift"); exit(1)
}
let block = String(policy[start.lowerBound..<end.upperBound])

let checks = #"""
var failures = 0
func check(_ ok: Bool, _ what: String) {
    if ok { print("  ✓ \(what)") } else { failures += 1; print("  ❌ \(what)") }
}
typealias M = ContextSizeMeter
func kind(_ t: String) -> M.RequestTooLargeKind? { M.requestTooLargeKind(t) }

print("classifier")
check(kind("[413] 请求体过大") == .payload, "the field report")
for m in M.payloadTooLargeMarkers { check(kind("[400] upstream said: \(m) (limit 10485760 bytes)") == .payload, "payload: \(m)") }
for m in M.imageTooLargeMarkers { check(kind("[400] error: \(m)") == .image, "image: \(m)") }
check(kind("[413] [request_too_large] Request exceeds the maximum allowed number of bytes.") == .payload, "Anthropic 413")
check(kind("[400] messages.0.content.1.image.source.base64: image exceeds 5 MB maximum: 6291456 bytes > 5242880 bytes") == .image, "Anthropic image")
check(kind("Gemini API error 400: Request payload size exceeds the limit: 20971520 bytes.") == .payload, "Gemini")
check(kind("HTTP 413: <html><title>413 Request Entity Too Large</title></html>") == .payload, "nginx 413")
check(kind("[413] ") == .payload, "bare 413")
check(kind("[500] upstream error: status 413") == .payload, "wrapped 413")
check(kind("[400] Image size exceeds the 20 MB limit") == .image, "image size + limit")
check(kind("[400] 图片大小超过限制（最大 10MB）") == .image, "Chinese image")
check(kind("[413] image too large") == .image, "413 about an image")

print("context overflow stays with isContextOverflow")
for t in ["[400] This model's maximum context length is 128000 tokens. However, you requested 130000 tokens",
          "[400] prompt is too long: 210000 tokens > 200000 maximum",
          "[413] request too large: 300000 tokens",
          "[400] 上下文长度超过限制"] {
    check(M.isContextOverflow(t) && kind(t) == nil, t)
}

print("not size refusals")
for t in ["[400] Invalid image format",
          "[400] You uploaded an unsupported image. Please make sure your image is valid.",
          "[400] unknown variant `image_url`, expected `text`",
          "[400] max_tokens is too large: 100000. This model supports at most 8192 completion tokens",
          "[400] Invalid 'size': image size must be one of 1024x1024, 1792x1024",
          "[400] Your request was rejected as a result of our safety system.",
          "[400] requested 413 tokens of output",
          "[400] error code 4130",
          "[429] Request too large for gpt-4o in organization org-x on tokens per min (TPM): Limit 30000, Requested 50000.",
          "[429] 请求过大",
          "HTTP 401: payload too large",
          "[404] 413"] {
    check(kind(t) == nil, t)
}

print("ladder")
let mb = 1024 * 1024
var l = M.RequestImageLimits.standard
var seen: [Int] = []
let big = M.SentImages(count: 30, bytes: 24 * mb, largestBytes: 3 * mb)
while let n = M.nextImageLimits(l, kind: .payload, sent: big) { l = n; seen.append(n.totalBytes) }
check(seen == [8 * mb, 2 * mb, 0], "25 -> 8 -> 2 -> 0 MB (\(seen))")
check(M.nextImageLimits(.standard, kind: .payload, sent: .init(count: 2, bytes: 3 * mb, largestBytes: 2 * mb))?.totalBytes == 2 * mb,
      "a step that changes nothing is skipped")
check(M.nextImageLimits(.standard, kind: .payload, sent: .init(count: 0, bytes: 0, largestBytes: 0)) == nil, "no images: no retry")
let img = M.SentImages(count: 5, bytes: 12 * mb, largestBytes: 4 * mb)
let first = M.nextImageLimits(.standard, kind: .image, sent: img)
check(first == .init(totalBytes: 25 * mb, perImageBytes: 2 * mb), "image: per-image 2 MB first")
let second = first.flatMap { M.nextImageLimits($0, kind: .image, sent: .init(count: 4, bytes: 6 * mb, largestBytes: 2 * mb)) }
check(second?.perImageBytes == 512 * 1024 && second?.totalBytes == 25 * mb, "then 512 KB, total untouched")
let third = second.flatMap { M.nextImageLimits($0, kind: .image, sent: .init(count: 4, bytes: 1 * mb, largestBytes: 400_000)) }
check(third?.totalBytes == 0, "then the total ladder (1 MB sent: straight to 0)")
check(M.imageBudgetLabel(.init(totalBytes: 25 * mb, perImageBytes: 512 * 1024)) == "25MB, 512KB per image", "label")

if failures > 0 { print("❌ \(failures) FAILED"); exit(1) }
print("ALL PASSED")
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("RequestTooLargeTests-\(getpid()).swift")
try! ("import Foundation\n\nenum ContextSizeMeter {\n" + block + "}\n\n" + checks).write(to: tmp, atomically: true, encoding: .utf8)
defer { try? FileManager.default.removeItem(at: tmp) }
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", tmp.path]
try! p.run()
p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1; print("❌ the real-code checks failed (exit \(p.terminationStatus))") }

if failures > 0 { print("❌ \(failures) FAILED"); exit(1) }
print("ALL PASSED")
