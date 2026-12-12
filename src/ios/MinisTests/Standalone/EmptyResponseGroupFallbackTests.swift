#!/usr/bin/env swift
// [T-b13-empty-fallback] B13
//
// streamWithGroupFallbackUntilContent advanced to the next group member after
// an empty response by changing `activeEntryId` only. The provider object it
// passed back into streamWithGroupFallback at the top of its loop was still
// the one it was called with, so the "next member" request went to the model
// that had just returned empty. The trail then blamed members that were never
// called, the session was rebound to one of them, and the run ended with
// "empty response".
//
// The loop now lives in EmptyResponseGroupLoop.run (BEGIN/END block in
// AIChatViewModel+Fallback.swift) with its requests, router and provider
// factory passed in; the view model calls it with the real ones. This test
// compiles that shipping block and drives it with fake providers that record
// which provider each request actually reached.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'EmptyResponseGroupFallback*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let fb = (try? String(contentsOf: iosRoot.appendingPathComponent("Agent/Chat/AIChatViewModel+Fallback.swift"), encoding: .utf8)) ?? ""

func block(_ name: String) -> String? {
    guard let b = fb.range(of: "// BEGIN \(name)\n"),
          let e = fb.range(of: "// END \(name)", range: b.upperBound..<fb.endIndex) else { return nil }
    return String(fb[b.upperBound..<e.lowerBound])
}

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

/// A fake provider: its name is the member it was built for.
struct FakeProvider { let member: String }
struct FakeResult { let empty: Bool; let from: String }
struct ModelError: Error {}

/// One scenario: members in group order, how each member answers, and a log
/// of every request (by the provider that actually received it).
final class Scenario {
    let members: [String]
    /// "empty" | "content" | "error"
    var behaviour: [String: String]
    var requests: [String] = []
    var advances: [(String, String)] = []
    var empties: [String] = []
    var rounds: [(Int, String, String?)] = []
    init(_ members: [String], _ behaviour: [String: String]) { self.members = members; self.behaviour = behaviour }

    func next(after m: String) -> String? {
        guard let i = members.firstIndex(of: m), members.count > 1 else { return nil }
        return members[(i + 1) % members.count]   // wraps, like ModelGroupRouter.nextFallback
    }

    /// streamWithGroupFallback + processStreamEvents in miniature: an error
    /// makes the group path move on by itself to the next member.
    func request(_ p: FakeProvider, _ eid: String?) async throws -> (FakeResult, String?, FakeProvider) {
        var cur = p.member
        var tried: Set<String> = [cur]
        while true {
            requests.append(cur)
            switch behaviour[cur] ?? "content" {
            case "error":
                guard let n = next(after: cur), !tried.contains(n) else { throw ModelError() }
                tried.insert(n); cur = n
            case "empty": return (FakeResult(empty: true, from: cur), cur, FakeProvider(member: cur))
            default: return (FakeResult(empty: false, from: cur), cur, FakeProvider(member: cur))
            }
        }
    }

    func run(start: String, grouped: Bool = true) async throws -> FakeResult {
        try await EmptyResponseGroupLoop.run(
            provider: FakeProvider(member: start),
            entryId: start,
            members: { grouped ? self.members : nil },
            next: { self.next(after: $0) },
            makeProvider: { FakeProvider(member: $0) },
            request: { try await self.request($0, $1) },
            isEmpty: { $0.empty },
            onEmpty: { self.empties.append($0 ?? "nil") },
            onAdvance: { self.advances.append(($0, $1)) },
            onRound: { self.rounds.append(($0, $1.member, $2)) }
        )
    }
}

print("▶️  A always empty, B answers")
let s1 = Scenario(["A", "B"], ["A": "empty", "B": "content"])
let r1 = try await s1.run(start: "A")
print("     requests: \(s1.requests)")
check("the second request reaches B", s1.requests == ["A", "B"])
check("B's content is returned", !r1.empty && r1.from == "B")
check("every round's provider matches its entry", s1.rounds.allSatisfy { $0.1 == $0.2 })

print("\n▶️  A and B both empty")
let s2 = Scenario(["A", "B"], ["A": "empty", "B": "empty"])
let r2 = try await s2.run(start: "A")
print("     requests: \(s2.requests)")
check("each member requested once, then it ends", s2.requests == ["A", "B"])
check("…with an empty result for the caller to surface", r2.empty)

print("\n▶️  three members: A empty, B empty, C answers")
let s3 = Scenario(["A", "B", "C"], ["A": "empty", "B": "empty", "C": "content"])
let r3 = try await s3.run(start: "A")
check("A, B, C each once", s3.requests == ["A", "B", "C"] && r3.from == "C")

print("\n▶️  B errors and the group path lands back on A, which is empty again")
let s4 = Scenario(["A", "B"], ["A": "empty", "B": "error"])
let r4 = try? await s4.run(start: "A")
print("     requests: \(s4.requests)")
check("ends (no A↔B loop)", s4.requests.count <= 4)
check("…with an empty result", r4?.empty == true)

print("\n▶️  single-member group, no group")
let s5 = Scenario(["A"], ["A": "empty"])
let r5 = try await s5.run(start: "A")
check("one member: one request, then the empty result", s5.requests == ["A"] && r5.empty)
let s6 = Scenario(["A", "B"], ["A": "empty"])
let r6 = try await s6.run(start: "A", grouped: false)
check("no group: one request, no advance", s6.requests == ["A"] && r6.empty && s6.advances.isEmpty)

print("\n▶️  what the OLD loop did (provider never rebuilt), for comparison")
// Old loop: the provider passed in is reused every round; only the entry id moves.
let old = Scenario(["A", "B"], ["A": "empty", "B": "content"])
var oldEntry = "A"; var oldEmpty: Set<String> = []
while true {
    let (res, _, _) = try await old.request(FakeProvider(member: "A"), oldEntry)
    if !res.empty { break }
    oldEmpty.insert(oldEntry)
    guard let n = old.next(after: oldEntry), !oldEmpty.contains(n) else { break }
    oldEntry = n
}
print("     old requests: \(old.requests)  (new: \(s1.requests))")
check("old: A requested twice, B never — the bug this fixes", old.requests == ["A", "A"])
exit(failures == 0 ? 0 : 1)
"""#

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
guard let loop = block("EmptyResponseGroupLoop") else {
    print("❌ BEGIN/END EmptyResponseGroupLoop block not found in AIChatViewModel+Fallback.swift")
    exit(1)
}
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("b13-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (loop + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1 }

let untilContent: String = {
    guard let s = fb.range(of: "func streamWithGroupFallbackUntilContent("),
          let e = fb.range(of: "// BEGIN EmptyResponseGroupLoop", range: s.upperBound..<fb.endIndex) else { return "" }
    return String(fb[s.lowerBound..<e.lowerBound])
}()
print("\n▶️  wiring (source guards)")
check("streamWithGroupFallbackUntilContent rebuilds the provider with makeAgentProvider(for:",
      untilContent.contains("makeAgentProvider(for:"))
check("…runs the shared loop", untilContent.contains("EmptyResponseGroupLoop.run("))
check("…passes the provider of the current round to processStreamEvents, not the one it was called with",
      untilContent.contains("provider: usedProvider") && !untilContent.contains("provider: provider\n            )"))
check("…logs the provider actually used next to activeEntryId each round",
      untilContent.contains("🔀ROUTE-CONTENT round"))
check("…keeps the B15 empty predicate", untilContent.contains("Self.isEmptyStreamResult"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
