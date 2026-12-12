// Tests for [T-openrouter-reasoning-details] — GH#263: OpenRouter's structured
// `delta.reasoning_details` array was never parsed.
//
// OpenAIAgentProvider.streamChatCompletions read reasoning only from STRING
// fields (`reasoning_content`, `reasoning`, `reasoning_text`, the model's
// interleaved field). OpenRouter also sends reasoning as
//
//   "reasoning_details":[{"type":"reasoning.text","text":"…"},
//                        {"type":"reasoning.summary","summary":"…"},
//                        {"type":"reasoning.encrypted","data":"…"}]
//
// and some models send ONLY that. A model that spent its budget reasoning this
// way ended with text empty AND reasoning empty, which is the "empty response"
// branch.
//
// Fix: read text/summary items into reasoningContent, count encrypted ones and
// mark that reasoning was seen. Skip the array when the same chunk already had
// non-empty string reasoning, since OpenRouter then sends the text twice.
//
// Standalone: `swift ReasoningDetailsParseTests.swift`.

import Foundation

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}

struct Parsed { var reasoning = ""; var sawField = false; var encrypted = 0 }

/// Port of the reasoning reads for one chunk (string fields + details).
func parse(_ deltaJSON: String, into p: inout Parsed, withDetails: Bool = true) {
    let delta = (try? JSONSerialization.jsonObject(with: Data(deltaJSON.utf8))) as? [String: Any] ?? [:]
    // One string per delta: the first non-empty spelling (ReasoningDeltaFields.pick).
    var picked: String?
    for key in ["reasoning_content", "reasoning", "reasoning_text"] {
        guard let rc = delta[key] as? String else { continue }
        p.sawField = true
        if (picked ?? "").isEmpty { picked = rc }
    }
    if let rc = picked { p.reasoning += rc }
    guard withDetails else { return }
    let chunkHadStringReasoning = (picked ?? "").isEmpty == false
    if !chunkHadStringReasoning, let details = delta["reasoning_details"] as? [[String: Any]] {
        for item in details {
            let text: String?
            switch item["type"] as? String {
            case "reasoning.text": text = item["text"] as? String
            case "reasoning.summary": text = item["summary"] as? String
            case "reasoning.encrypted": p.sawField = true; p.encrypted += 1; text = nil
            default: text = nil
            }
            guard let rc = text else { continue }
            p.sawField = true
            p.reasoning += rc
        }
    }
}

func run(_ chunks: [String], withDetails: Bool = true) -> Parsed {
    var p = Parsed()
    for c in chunks { parse(c, into: &p, withDetails: withDetails) }
    return p
}

let detailsOnly = [
    #"{"reasoning_details":[{"type":"reasoning.text","text":"Let me think. ","index":0}]}"#,
    #"{"reasoning_details":[{"type":"reasoning.text","text":"Done.","index":0}]}"#,
]

print("▶️  1. details-only reasoning")
check("OLD: reasoning_details ignored → reasoning empty (the bug)",
      run(detailsOnly, withDetails: false).reasoning.isEmpty)
check("NEW: reasoning.text items are accumulated",
      run(detailsOnly).reasoning == "Let me think. Done.")
check("reasoning.summary is read from `summary`",
      run([#"{"reasoning_details":[{"type":"reasoning.summary","summary":"Plan: X"}]}"#]).reasoning == "Plan: X")
do {
    let p = run([#"{"reasoning_details":[{"type":"reasoning.encrypted","data":"gAAAA"}]}"#,
                 #"{"reasoning_details":[{"type":"reasoning.encrypted","data":"gBBBB"}]}"#])
    check("reasoning.encrypted adds no text", p.reasoning.isEmpty)
    check("…but marks reasoning as seen and counts it", p.sawField && p.encrypted == 2)
}
check("unknown item types are ignored",
      run([#"{"reasoning_details":[{"type":"reasoning.future","x":1}]}"#]).reasoning.isEmpty)
check("mixed items in one chunk, in order",
      run([#"{"reasoning_details":[{"type":"reasoning.summary","summary":"S "},{"type":"reasoning.text","text":"T"}]}"#]).reasoning == "S T")

print("\n▶️  2. no double counting")
do {
    // OpenRouter's usual shape: the same text in `reasoning` AND in details.
    let both = [#"{"reasoning":"Hmm. ","reasoning_details":[{"type":"reasoning.text","text":"Hmm. "}]}"#,
                #"{"reasoning":"Ok.","reasoning_details":[{"type":"reasoning.text","text":"Ok."}]}"#]
    check("string + details for the same text counts it once", run(both).reasoning == "Hmm. Ok.")
}
check("an EMPTY string field does not suppress the details",
      run([#"{"reasoning":"","reasoning_details":[{"type":"reasoning.text","text":"real"}]}"#]).reasoning == "real")
check("reasoning_content present also suppresses the details",
      run([#"{"reasoning_content":"A","reasoning_details":[{"type":"reasoning.text","text":"A"}]}"#]).reasoning == "A")
check("plain string reasoning is unchanged", run([#"{"reasoning":"x"}"#, #"{"reasoning":"y"}"#]).reasoning == "xy")

print("\n▶️  2b. GH#507: one string per delta")
check("reasoning + reasoning_content with the same text counts once",
      run([#"{"reasoning":"We","reasoning_content":"We"}"#, #"{"reasoning":" need","reasoning_content":" need"}"#]).reasoning == "We need")
check("all three spellings plus details count once",
      run([#"{"reasoning":"A","reasoning_content":"A","reasoning_text":"A","reasoning_details":[{"type":"reasoning.text","text":"A"}]}"#]).reasoning == "A")
check("an empty alias does not hide real text in the same chunk",
      run([#"{"reasoning_content":"","reasoning":"real"}"#]).reasoning == "real")
check("an empty field alone still counts as a reasoning field",
      run([#"{"reasoning_content":""}"#]).sawField)

// MARK: - Sources

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let provider = (try? String(contentsOf: root.appendingPathComponent("Providers/OpenAI/OpenAIAgentProvider.swift"), encoding: .utf8)) ?? ""

print("\n▶️  3. sources")
check("the double-count guard is as ported",
      provider.contains(#"let chunkHadStringReasoning = (stringReasoning.text ?? "").isEmpty == false"#)
        && provider.contains("let stringReasoning = ReasoningDeltaFields.pick(delta)")
        && provider.contains(#"static let keys = ["reasoning_content", "reasoning", "reasoning_text"]"#)
        && provider.contains("if !chunkHadStringReasoning,\n                           let details = delta[\"reasoning_details\"] as? [[String: Any]] {"))
check("text / summary / encrypted handled",
      provider.contains(#"case "reasoning.text": text = item["text"] as? String"#)
        && provider.contains(#"case "reasoning.summary": text = item["summary"] as? String"#)
        && provider.contains(#"case "reasoning.encrypted":"#)
        && provider.contains("encryptedReasoningChunks += 1"))
check("the finish log reports encrypted chunks", provider.contains("encryptedReasoningChunks=\\(encryptedReasoningChunks)"))

// MARK: - Custom interleaved field (FIX-261107-08, GH#507)
//
// Mirrors Windows `custom_interleaved_field_does_not_double_standard_text`
// (68ba6c46f). The shipping ReasoningDeltaFields block is compiled on its own
// and driven by a copy of the provider's per-delta reads: a model configured
// with a custom interleaved field (here "thinking") used to have it read even
// when `reasoning_content` / `reasoning_details` already carried the same text.

print("\n▶️  4. custom interleaved field (compiled ReasoningDeltaFields)")
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
func shell(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
if let block = between(provider, "// BEGIN ReasoningDeltaFields", "// END ReasoningDeltaFields") {
    let harness = #"""
    import Foundation
    \#(block)

    /// The provider's reads for one delta with thinking enabled; prints one
    /// `D <text>` per thinkingDelta, then `R <accumulated reasoning>`.
    func play(field: String?, _ deltas: [String]) {
        var reasoning = ""
        for json in deltas {
            let delta = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
            let stringReasoning = ReasoningDeltaFields.pick(delta)
            if let rc = stringReasoning.text { reasoning += rc; if !rc.isEmpty { print("D \(rc)") } }
            let chunkHadStringReasoning = (stringReasoning.text ?? "").isEmpty == false
            var chunkHadReasoningText = chunkHadStringReasoning
            if !chunkHadStringReasoning, let details = delta["reasoning_details"] as? [[String: Any]] {
                for item in details where item["type"] as? String == "reasoning.text" {
                    guard let rc = item["text"] as? String else { continue }
                    if !rc.isEmpty { chunkHadReasoningText = true }
                    reasoning += rc
                    if !rc.isEmpty { print("D \(rc)") }
                }
            }
            if let rc = ReasoningDeltaFields.custom(delta, field: field, chunkHadReasoningText: chunkHadReasoningText) {
                reasoning += rc
                if !rc.isEmpty { print("D \(rc)") }
            }
        }
        print("R \(reasoning)")
    }

    switch CommandLine.arguments[1] {
    case "standard+custom":
        play(field: "thinking", [#"{"reasoning_content":"x","thinking":"x"}"#])
    case "details+custom":
        play(field: "thinking", [#"{"reasoning_details":[{"type":"reasoning.text","text":"y"}],"thinking":"y"}"#])
    case "custom-only":
        play(field: "thinking", [#"{"thinking":"only"}"#, #"{"thinking":" this"}"#])
    case "empty-standard+custom":
        play(field: "thinking", [#"{"reasoning_content":"","thinking":"z"}"#])
    case "standard-key-as-field":
        play(field: "reasoning", [#"{"reasoning":"r"}"#])
    default: break
    }
    """#
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("reasoning-custom-\(getpid())")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let src = dir.appendingPathComponent("main.swift").path
    let exe = dir.appendingPathComponent("harness").path
    try? harness.write(toFile: src, atomically: true, encoding: .utf8)
    let (status, out) = shell("/usr/bin/xcrun", ["swiftc", "-O", src, "-o", exe])
    check("ReasoningDeltaFields block compiles with `custom`", status == 0)
    if status != 0 { print(out.split(separator: "\n").prefix(8).joined(separator: "\n")) }
    func lines(_ c: String) -> [String] {
        status == 0 ? shell(exe, [c]).1.split(separator: "\n").map(String.init) : []
    }
    check("same text in reasoning_content + custom field counts once", lines("standard+custom") == ["D x", "R x"])
    check("same text in reasoning_details + custom field counts once", lines("details+custom") == ["D y", "R y"])
    check("a delta with only the custom field is still read", lines("custom-only") == ["D only", "D  this", "R only this"])
    check("an empty standard field does not suppress the custom field", lines("empty-standard+custom") == ["D z", "R z"])
    check("a standard key configured as the field is read once (by pick)", lines("standard-key-as-field") == ["D r", "R r"])
    try? FileManager.default.removeItem(at: dir)
} else {
    check("ReasoningDeltaFields block found", false)
}
check("the provider routes the custom field through ReasoningDeltaFields.custom",
      provider.contains("let rc = ReasoningDeltaFields.custom(delta, field: self.model.interleavedReasoningField,")
        && provider.contains("if !rc.isEmpty { chunkHadReasoningText = true }"))

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
