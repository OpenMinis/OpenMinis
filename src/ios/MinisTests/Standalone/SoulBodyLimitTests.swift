#!/usr/bin/env swift
// [FEAT-261107-02] (OpenMinis#499) TEMPORARY SOUL body cap: 3000 tokens by the
// app's own count (was 2000; an earlier 8000, ebd5ea8be, was reverted).
// An over-limit body is not loaded at all; a body under 2000 behaves as before.
//
// Compiles the shipping "Body length rules" section of SoulStore.swift
// (lifted into a stand-in enum) with the shipping SoulBodyLimitCheck.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'SoulBodyLimit*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let src = (try? String(contentsOf: iosRoot.appendingPathComponent("Agent/Session/SoulStore.swift"), encoding: .utf8)) ?? ""
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
guard let rb = src.range(of: "    // MARK: - Body length rules (unified token count)"),
      let re = src.range(of: "    /// The verbatim default file content", range: rb.upperBound..<src.endIndex),
      let cb = src.range(of: "enum SoulBodyLimitCheck: Equatable {"),
      let ce = src.range(of: "\n}\n", range: cb.upperBound..<src.endIndex) else {
    print("❌ SoulStore sections not found"); exit(1)
}
let code = String(src[cb.lowerBound..<ce.upperBound]) + "\nenum SoulStore {\n" + String(src[rb.lowerBound..<re.lowerBound]) + "\n}\n"

let harness = #"""
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
check("cap is the temporary 3000", SoulStore.bodyTokenLimit == 3000)
check("3000 English words → ok", SoulStore.isOverLimit(Array(repeating: "word", count: 3000).joined(separator: " ")) == .ok)
check("3001 English words → over (count, cap)",
      SoulStore.isOverLimit(Array(repeating: "word", count: 3001).joined(separator: " ")) == .overLimit(count: 3001, cap: 3000))
check("3000 CJK characters → ok", SoulStore.isOverLimit(String(repeating: "汉", count: 3000)) == .ok)
check("3001 CJK characters → over", SoulStore.isOverLimit(String(repeating: "汉", count: 3001)) == .overLimit(count: 3001, cap: 3000))
check("a body over the old 2000 cap now loads", SoulStore.isOverLimit(String(repeating: "汉", count: 2001)) == .ok)
check("small and empty bodies unchanged", SoulStore.isOverLimit("Be concise.") == .ok && SoulStore.isOverLimit("  ") == .ok)
// Shared vectors: Android and Windows assert the same file.
if let data = FileManager.default.contents(atPath: vectorsPath),
   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
   let cases = json["cases"] as? [[String: Any]], let limit = json["limit"] as? Int {
    check("shared vectors: limit \(limit) == bodyTokenLimit", limit == SoulStore.bodyTokenLimit)
    for c in cases {
        let name = c["name"] as? String ?? "?", text = c["text"] as? String ?? "", want = c["tokens"] as? Int ?? -1
        let got = SoulStore.tokenCount(text)
        check("vector \(name): \(got) == \(want)", got == want)
    }
} else {
    check("shared vectors readable at \(vectorsPath)", false)
}
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("soullimit-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
let vectorsPath = iosRoot.deletingLastPathComponent().appendingPathComponent("shared/test-vectors/soul_token_count.json").path
try! ("import Foundation\nlet vectorsPath = \"\(vectorsPath)\"\n" + code + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1 }

check("the cap is marked TEMPORARY with the issue", src.contains("/// TEMPORARY 3000 (GH#499, FEAT-261107-02)"))
let builtins = (try? String(contentsOf: iosRoot.appendingPathComponent("Shared/Config/ConfigRegistry+Builtins.swift"), encoding: .utf8)) ?? ""
check("minis-config description says 3000", builtins.contains("Length cap: 3000 units by the app's own count") && !builtins.contains("Length cap: 2000 units"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
