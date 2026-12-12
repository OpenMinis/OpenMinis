#!/usr/bin/env swift
// [T-b13-always-skip] B13 step 2
//
// Under the "Always" fallback strategy an empty response is a failure of that
// member: move to the next one at once, never re-send to the model that just
// came back empty (owner decision). The Always call site in the agent loop
// entered streamWithGroupFallbackUntilContent with the same member and asked
// it again first (B13 R2). It now passes `skipCurrent: true`, so the loop
// starts at the next member; with no other member it asks the current one, as
// before. The limited strategy keeps `skipCurrent: false` (its retry on the
// same model happened before this point).
//
// Compiles the shipping EmptyResponseGroupLoop block with fake providers.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'EmptyResponseAlwaysSkip*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let fb = read("Agent/Chat/AIChatViewModel+Fallback.swift")
let loopSrc = read("Agent/Chat/AIChatViewModel+AgentLoop.swift")

guard let b = fb.range(of: "// BEGIN EmptyResponseGroupLoop\n"),
      let e = fb.range(of: "// END EmptyResponseGroupLoop", range: b.upperBound..<fb.endIndex) else {
    print("❌ BEGIN/END EmptyResponseGroupLoop block not found"); exit(1)
}
let block = String(fb[b.upperBound..<e.lowerBound])

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
struct FakeProvider { let member: String }
struct FakeResult { let empty: Bool; let from: String }

final class Scenario {
    let members: [String]
    let empty: Set<String>
    var requests: [String] = []
    var advances: [String] = []
    init(_ members: [String], empty: Set<String>) { self.members = members; self.empty = empty }
    func next(after m: String) -> String? {
        guard let i = members.firstIndex(of: m), members.count > 1 else { return nil }
        return members[(i + 1) % members.count]
    }
    func run(start: String, skipCurrent: Bool, grouped: Bool = true) async throws -> FakeResult {
        try await EmptyResponseGroupLoop.run(
            provider: FakeProvider(member: start),
            entryId: start,
            skipCurrent: skipCurrent,
            members: { grouped ? self.members : nil },
            next: { self.next(after: $0) },
            makeProvider: { FakeProvider(member: $0) },
            request: { p, _ in
                self.requests.append(p.member)
                return (FakeResult(empty: self.empty.contains(p.member), from: p.member), p.member, p)
            },
            isEmpty: { $0.empty },
            onEmpty: { _ in },
            onAdvance: { self.advances.append("\($0)→\($1)") },
            onRound: { _, _, _ in }
        )
    }
}

// The caller's first request to A (which came back empty) happens before the
// loop; these count only what the loop sends.
print("▶️  Always: A came back empty, B answers")
let a = Scenario(["A", "B"], empty: ["A"])
let ra = try await a.run(start: "A", skipCurrent: true)
check("the loop does not ask A again — first request goes to B", a.requests == ["B"] && ra.from == "B")
check("…so A is requested exactly once in total (the caller's)", !a.requests.contains("A"))
check("…and the switch is recorded A→B", a.advances == ["A→B"])

print("\n▶️  Always: A and B both empty")
let b = Scenario(["A", "B"], empty: ["A", "B"])
let rb = try await b.run(start: "A", skipCurrent: true)
check("B once, then the empty result (no loop back to A)", b.requests == ["B"] && rb.empty)

print("\n▶️  Always: three members, A and B empty")
let c = Scenario(["A", "B", "C"], empty: ["A", "B"])
let rc = try await c.run(start: "A", skipCurrent: true)
check("B, then C", c.requests == ["B", "C"] && rc.from == "C")

print("\n▶️  Always with nowhere to go")
let d = Scenario(["A"], empty: ["A"])
let rd = try await d.run(start: "A", skipCurrent: true)
check("single-member group: asks A as before, ends, no crash", d.requests == ["A"] && rd.empty && d.advances.isEmpty)
let e = Scenario(["A", "B"], empty: ["A"])
let re = try await e.run(start: "A", skipCurrent: true, grouped: false)
check("no group: asks A as before", e.requests == ["A"] && re.empty)

print("\n▶️  limited (skipCurrent false) is unchanged")
let f = Scenario(["A", "B"], empty: ["A"])
let rf = try await f.run(start: "A", skipCurrent: false)
check("asks A, then B", f.requests == ["A", "B"] && rf.from == "B")
exit(failures == 0 ? 0 : 1)
"""#

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("b13s2-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (block + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1 }

print("\n▶️  wiring (source guards)")
check("streamWithGroupFallbackUntilContent takes skipCurrent and hands it to the loop",
      fb.contains("skipCurrent: Bool = false") && fb.contains("skipCurrent: skipCurrent,"))
check("the Always/fallbackable call site skips the current member only under Always",
      loopSrc.contains("skipCurrent: midStreamFbStrategy == .always"))
// The limited retry-exhausted call site is the one after "Use
// streamWithGroupFallbackUntilContent to keep cycling"; it must not skip.
// (`skipCurrent: true` is used once, by the Always reminder round - B13 step 3.)
let limitedSite: String = {
    guard let s = loopSrc.range(of: "// Use streamWithGroupFallbackUntilContent to keep cycling through"),
          let e = loopSrc.range(of: "await applyFallbackSwitch()", range: s.upperBound..<loopSrc.endIndex) else { return "" }
    return String(loopSrc[s.lowerBound..<e.lowerBound])
}()
check("the limited retry-exhausted call site does not skip",
      !limitedSite.isEmpty && !limitedSite.contains("skipCurrent")
      && loopSrc.components(separatedBy: "skipCurrent: midStreamFbStrategy == .always").count - 1 == 1
      && loopSrc.components(separatedBy: "skipCurrent: true").count - 1 <= 1)
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
