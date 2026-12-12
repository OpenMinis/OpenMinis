#!/usr/bin/env swift
// [FIX-261107-14] GH user report (Open Minis #101734, 2026-11-07): the
// built-in "general" sub agent's instructions were cleared, the second time,
// with no config-audit row for it.
//
// One path that does exactly this: a device whose "general" was never
// changed builds it on every launch with updatedAt = Date(), so its blank
// copy is "newer" than instructions the user wrote on another device. As soon
// as that device pushes the record (a reorder there, the providers' Force
// Sync, a backup import), last-writer-wins replaces the instructions
// everywhere, the same way a test phone's SOUL.md replaced a customized one
// (INV-261107-04).
//
//   [1] a pristine built-in (no instructions, model group or thinking
//       override) is dated 1970: when made, and on every normalize
//   [2] merge: a pristine built-in never replaces a changed one, whatever
//       its timestamp; changed vs changed stays last-writer-wins
//
// Compiles the shipping Providers/SubAgentDefinition.swift with small stubs.
//
// Run: swift SubAgentPristineBuiltInTests.swift
import Foundation

var failures = 0
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let shipping = (try? String(contentsOf: ios.appendingPathComponent("Providers/SubAgentDefinition.swift"), encoding: .utf8)) ?? ""
guard shipping.contains("static let pristineBuiltInDate") else { print("❌ shipping file not found or not patched"); exit(1) }

let stubs = """
import Foundation
func AppLocalized(_ key: String.LocalizationValue, comment: StaticString? = nil) -> String { String(localized: key) }
enum ThinkingLevel: String, Codable, Hashable, CaseIterable { case off, low, medium, high }
"""

let tests = #"""
var failures = 0
func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !ok { failures += 1 }
}
let epoch = SubAgentDefinition.pristineBuiltInDate
let now = Date()
func builtIn(_ instructions: String = "", group: String? = nil, think: ThinkingLevel? = nil, at: Date) -> SubAgentDefinition {
    var b = SubAgentDefinition.makeBuiltIn()
    b.instructions = instructions; b.modelGroupId = group; b.thinkingLevelOverride = think; b.updatedAt = at
    return b
}

print("▶️  [1] a pristine built-in is dated 1970")
check("makeBuiltIn is pristine and dated 1970", SubAgentDefinition.makeBuiltIn().isPristineBuiltIn && SubAgentDefinition.makeBuiltIn().updatedAt == epoch)
check("an empty roster normalizes to a 1970 built-in", SubAgentRoster.normalize([])[0].updatedAt == epoch)
let savedWithLaunchStamp = builtIn(at: now)
check("a blank built-in saved before the fix (launch-time stamp) is re-dated on load",
      SubAgentRoster.normalize([savedWithLaunchStamp])[0].updatedAt == epoch)
check("instructions of only spaces still count as blank", builtIn("  \n", at: now).isPristineBuiltIn)
let custom = builtIn("Always answer in English.", at: now.addingTimeInterval(-86_400))
check("a built-in with instructions keeps its own timestamp", SubAgentRoster.normalize([custom])[0].updatedAt == custom.updatedAt)
check("a model group alone makes it changed", !builtIn(group: "g1", at: now).isPristineBuiltIn)
check("a thinking override alone makes it changed", !builtIn(think: .high, at: now).isPristineBuiltIn)
var plain = SubAgentDefinition(name: "coder", description: "d", updatedAt: now)
check("a custom agent is never 'pristine built-in'", !plain.isPristineBuiltIn)
plain.instructions = ""
check("... even with no instructions", !plain.isPristineBuiltIn)

print("\n▶️  [2] merge")
let blankNewer = builtIn(at: now)   // a peer on an older build: launch-time stamp
let yesterdays = builtIn("Use short answers.", at: now.addingTimeInterval(-86_400))
func mergedBuiltIn(local: SubAgentDefinition, remote: SubAgentDefinition) -> SubAgentDefinition? {
    SubAgentRoster.merge(local: [local], remote: [remote]).first { $0.id == SubAgentDefinition.builtInId }
}
check("local changed, remote blank and newer: local kept (the reported loss)",
      mergedBuiltIn(local: yesterdays, remote: blankNewer)?.instructions == "Use short answers.")
check("local blank, remote changed and older: remote taken",
      mergedBuiltIn(local: blankNewer, remote: yesterdays)?.instructions == "Use short answers.")
let todays = builtIn("Use long answers.", at: now)
check("changed vs changed: newer wins (remote newer)", mergedBuiltIn(local: yesterdays, remote: todays)?.instructions == "Use long answers.")
check("changed vs changed: newer wins (local newer)", mergedBuiltIn(local: todays, remote: yesterdays)?.instructions == "Use long answers.")
check("blank vs blank: still the built-in", mergedBuiltIn(local: blankNewer, remote: builtIn(at: epoch)) != nil)
let groupOnly = builtIn(group: "g9", at: now.addingTimeInterval(-3600))
check("a model group set on one device is not undone by a blank peer", mergedBuiltIn(local: groupOnly, remote: blankNewer)?.modelGroupId == "g9")
let a = SubAgentDefinition(name: "advisor", description: "x", instructions: "old", updatedAt: now.addingTimeInterval(-60))
let b = SubAgentDefinition(id: a.id, name: "advisor", description: "x", instructions: "new", updatedAt: now)
check("custom agents are untouched: same id, newer wins",
      SubAgentRoster.merge(local: [SubAgentDefinition.makeBuiltIn(), a], remote: [b]).first { $0.id == a.id }?.instructions == "new")
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("subagentpristine-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let defURL = tmp.appendingPathComponent("SubAgentDefinition.swift")
let mainURL = tmp.appendingPathComponent("main.swift")
try! (stubs + "\n" + shipping.replacingOccurrences(of: "import Foundation\n", with: "")).write(to: defURL, atomically: true, encoding: .utf8)
try! ("import Foundation\n" + tests).write(to: mainURL, atomically: true, encoding: .utf8)
let out = tmp.appendingPathComponent("t")
let build = Process()
build.executableURL = URL(fileURLWithPath: "/usr/bin/env")
build.arguments = ["swiftc", "-o", out.path, defURL.path, mainURL.path]
try! build.run(); build.waitUntilExit()
if build.terminationStatus != 0 { print("❌ compile failed"); exit(1) }
let run = Process()
run.executableURL = out
try! run.run(); run.waitUntilExit()
if run.terminationStatus != 0 { failures += 1 }
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
