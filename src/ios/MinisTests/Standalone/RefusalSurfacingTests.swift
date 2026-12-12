#!/usr/bin/env swift
// [FIX-261018-12] An Anthropic refusal must always end the run WITH an error
// that says why — also when the refused response carried tool calls.
//
// Field log (a test iPhone, 2026-10-18 20:46): Sonnet emitted a shell and a
// browser call, then the stream ended with stop_reason "refusal" (stop_details
// category "cyber"). The app ran both tools and left the loop through the
// post-tool exit, which had no refusal case: no error, no Resume, the chat
// simply stopped. A refusal without tool calls did show a generic message,
// with a Resume that only got refused again.
//
// Compiles the REAL `anthropic-refusal-sniffer` block of
// Providers/Anthropic/OAuthHTTPClient.swift and checks:
//   [1] the sniffer reads stop_details from the raw SSE (one chunk, split
//       across chunks, CRLF), keyed by the stream's message_start id
//   [2] it ignores non-refusal streams and text that merely mentions the words
// and source checks:
//   [3] all three Anthropic transports scan the bytes BEFORE forwarding them
//   [4] the provider yields .refusalDetails just before .done(.refusal)
//   [5] the loop drops a refused response's tool calls before they can run,
//       shows refusalErrorText with the category, and offers no Resume
//
// Run: swift RefusalSurfacingTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let transport = source("Providers/Anthropic/OAuthHTTPClient.swift")
guard let a = transport.range(of: "// BEGIN anthropic-refusal-sniffer"),
      let b = transport.range(of: "// END anthropic-refusal-sniffer") else {
    print("❌ anthropic-refusal-sniffer markers not found"); exit(1)
}
let rules = "import Foundation\n" + String(transport[a.lowerBound..<b.upperBound])

var sourceFailures = 0
func sourceCheck(_ label: String, _ ok: Bool) {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label)")
    if !ok { sourceFailures += 1 }
}
let provider = source("Providers/Anthropic/AnthropicAgentProvider.swift")
let loop = source("Agent/Chat/AIChatViewModel+AgentLoop.swift")
let sse = source("Agent/Chat/AIChatViewModel+SSEStream.swift")

print("▶️  3. transports")
for cls in ["OAuthURLProtocol", "EagerStreamingURLProtocol", "DualAuthURLProtocol"] {
    sourceCheck("\(cls) owns a refusal sniffer",
                transport.contains("private final class \(cls): URLProtocol, URLSessionDataDelegate {\n    /// [FIX-261018-12] Records a refusal's stop_details for this stream.\n    private var refusalSniffer = AnthropicRefusalSniffer()"))
}
let hook = "didReceive data: Data) {\n        // [FIX-261018-12] Before the bytes reach the SDK, which drops stop_details.\n        refusalSniffer.observe(data)\n"
sourceCheck("all 3 didReceive callbacks scan first thing (before forwarding)",
            transport.components(separatedBy: hook).count - 1 == 3)

print("\n▶️  4. provider")
sourceCheck("message_start records the stream's message id", provider.contains("streamMessageId = response.message?.id"))
if let r = provider.range(of: "if reason == .refusal,"),
   let d = provider.range(of: "continuation.yield(.done(stopReason: reason))", range: r.upperBound..<provider.endIndex) {
    let between = String(provider[r.lowerBound..<d.lowerBound])
    sourceCheck("details taken by message id and yielded before .done",
                between.contains("AnthropicRefusalStore.shared.take(messageId: streamMessageId)")
                && between.contains("continuation.yield(.refusalDetails("))
} else { sourceCheck("refusal details block found in the provider", false) }
sourceCheck("the stream result keeps category + explanation",
            sse.contains("case .refusalDetails(let category, let explanation):\n                result.refusalCategory = category\n                result.refusalExplanation = explanation"))

print("\n▶️  5. agent loop")
if let drop = loop.range(of: "if stopReason == .refusal, !toolEntries.isEmpty {"),
   let append = loop.range(of: "agentHistory.append(assistantMessage)"),
   let dispatch = loop.range(of: "guard !toolEntries.isEmpty else {") {
    sourceCheck("refused tool calls dropped before history is built and before the no-tool / tool split",
                drop.lowerBound < append.lowerBound && drop.lowerBound < dispatch.lowerBound)
    let body = String(loop[drop.lowerBound..<append.lowerBound])
    sourceCheck("…their blocks leave the bubble and toolEntries is emptied",
                body.contains("messages[msgIdx].blocks.replaceSubrange(start..., with: kept)") && body.contains("toolEntries = []"))
} else { sourceCheck("refused-tool drop found", false) }
sourceCheck("toolEntries is mutable (var), so the drop can empty it", loop.contains("var toolEntries = streamResult.toolEntries"))
let refusalBranches = loop.components(separatedBy: "messages[msgIdx].error = Self.refusalErrorText(category: streamResult.refusalCategory,").count - 1
sourceCheck("both exits (no-tool and post-tool) use refusalErrorText (\(refusalBranches) found)", refusalBranches == 2)
sourceCheck("the old generic text is no longer set directly with Resume",
            !loop.contains("messages[msgIdx].error = AppLocalized(\"The model declined to respond to this request. Try rephrasing, or switch to a different model.\")\n                    canResume = true"))
if let r = loop.range(of: "} else if stopReason == .refusal {"),
   let e = loop.range(of: "} else if stopReason == .endTurn", range: r.upperBound..<loop.endIndex) {
    sourceCheck("no-tool refusal: canResume = false", String(loop[r.lowerBound..<e.lowerBound]).contains("canResume = false"))
} else { sourceCheck("no-tool refusal branch found", false) }
if let r = loop.range(of: "if stopReason != .toolUse {"),
   let m = loop.range(of: "if stopReason == .maxTokens {", range: r.upperBound..<loop.endIndex) {
    let b = String(loop[r.lowerBound..<m.lowerBound])
    sourceCheck("post-tool exit has a refusal case (error + no Resume)",
                b.contains("if stopReason == .refusal {") && b.contains("canResume = false"))
} else { sourceCheck("post-tool exit found", false) }
sourceCheck("refusalErrorText names the category and appends the provider's explanation",
            loop.contains("(category: \\(category))") && loop.contains("text += \"\\n\\n\" + explanation"))
let catalog = source("Localizable.xcstrings")
sourceCheck("the category message is in Localizable.xcstrings (zh-Hans + zh-Hant)",
            catalog.contains("\"Blocked by the model provider's usage policy (category: %@). Continuing or rephrasing in this chat will likely be blocked again — switch to a different model, or start a new chat.\""))
print("")

let main = #"""
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

// The shape from the device log (2026-10-18 20:46:18), explanation shortened.
let start = "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-sonnet-5-5\",\"id\":\"msg_011ABC\",\"type\":\"message\",\"role\":\"assistant\",\"content\":[],\"stop_reason\":null}}\n\n"
let refusal = "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_sequence\":null,\"stop_details\":{\"type\":\"refusal\",\"category\":\"cyber\",\"explanation\":\"This request triggered restrictions on violative cyber content and was blocked under Anthropic's Usage Policy.\"}},\"usage\":{\"output_tokens\":376}}\n\n"
let expected = AnthropicRefusalDetails(category: "cyber", explanation: "This request triggered restrictions on violative cyber content and was blocked under Anthropic's Usage Policy.")

print("▶️  1. reads stop_details")
do {
    var s = AnthropicRefusalSniffer()
    check("message_start alone reports nothing", s.observe(text: start) == nil)
    check("…but records the message id", s.messageId == "msg_011ABC")
    check("refusal delta -> category + explanation", s.observe(text: refusal) == expected)
}
do {
    var s = AnthropicRefusalSniffer()
    let all = start + refusal
    var got: AnthropicRefusalDetails?
    var i = all.startIndex
    while i < all.endIndex {               // 7-character chunks
        let j = all.index(i, offsetBy: 7, limitedBy: all.endIndex) ?? all.endIndex
        if let d = s.observe(text: String(all[i..<j])) { got = d }
        i = j
    }
    check("event split across many chunks is still read", got == expected && s.messageId == "msg_011ABC")
}
do {
    var s = AnthropicRefusalSniffer()
    _ = s.observe(text: start.replacingOccurrences(of: "\n", with: "\r\n"))
    let d = s.observe(text: refusal.replacingOccurrences(of: "\n", with: "\r\n"))
    check("CRLF line endings", d?.category == "cyber" && s.messageId == "msg_011ABC")
}
do {
    var s = AnthropicRefusalSniffer()
    let bare = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\",\"stop_sequence\":null}}\n"
    check("refusal without stop_details -> details with nils", s.observe(text: bare) == AnthropicRefusalDetails(category: nil, explanation: nil))
}

print("\n▶️  2. ignores everything else")
do {
    var s = AnthropicRefusalSniffer()
    let normal = "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\",\"stop_sequence\":null}}\n"
    check("tool_use stop -> nothing", s.observe(text: start + normal) == nil)
    let mention = "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"the \\\"stop_reason\\\" was \\\"refusal\\\"\"}}\n"
    check("text that mentions stop_reason/refusal -> nothing", s.observe(text: mention) == nil)
    check("event: lines and blank lines -> nothing", s.observe(text: "event: ping\n\n: comment\n") == nil)
    check("an unterminated line is held, not parsed early", s.observe(text: "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"refusal\"}") == nil)
    check("…and read once it completes", s.observe(text: "}\n") == AnthropicRefusalDetails(category: nil, explanation: nil))
    var big = AnthropicRefusalSniffer()
    _ = big.observe(text: String(repeating: "x", count: AnthropicRefusalSniffer.maxPending + 10))
    check("a newline-less flood is dropped, sniffer still works", big.observe(text: "\n" + refusal) == expected)
}

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
"""#

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("refusal-surfacing-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let files: [(String, String)] = [("Rules.swift", rules), ("main.swift", main)]
for (n, c) in files { try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }
let bin = dir.appendingPathComponent("t").path
func run(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}
guard run("/usr/bin/xcrun", ["swiftc", "-target", "arm64-apple-macos15", "-o", bin] + files.map { dir.appendingPathComponent($0.0).path }) == 0 else {
    print("❌ compile failed"); exit(1)
}
let rc = run(bin, [])
if sourceFailures > 0 { print("❌ \(sourceFailures) source check(s) failed"); exit(1) }
exit(rc)
