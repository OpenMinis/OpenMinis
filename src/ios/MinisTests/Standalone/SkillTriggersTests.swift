#!/usr/bin/env swift
// [FEAT-261107-01] (OpenMinis#531) Skill descriptions reach the model up to
// 300 characters (was a hard 200-character cut), cut at a separator; a new
// `triggers:` frontmatter field (string, flow list or YAML list) is shown next
// to them, up to 50 characters.
//
// Compiles the shipping SkillPromptText block and the shipping
// `SkillStore.parse(skillMD:)` (lifted out of the @MainActor class into a
// stand-in enum), plus source guards on the prompt and the settings page.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'SkillTriggers*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func read(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}

let store = read("Agent/Session/SkillStore.swift")
guard let b = store.range(of: "// BEGIN SkillPromptText\n"),
      let e = store.range(of: "// END SkillPromptText", range: b.upperBound..<store.endIndex) else {
    print("❌ BEGIN/END SkillPromptText block not found"); exit(1)
}
let block = String(store[b.upperBound..<e.lowerBound])
guard let pb = store.range(of: "    struct ParsedSkillMD {"),
      let pe = store.range(of: "    // MARK: - Import", range: pb.upperBound..<store.endIndex) else {
    print("❌ parse(skillMD:) not found"); exit(1)
}
let parser = "enum SkillStore {\n    nonisolated static let defaultSkillName = \"Untitled Skill\"\n"
    + String(store[pb.lowerBound..<pe.lowerBound]) + "\n}\n"

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
typealias T = SkillPromptText

print("▶️  1. description limit and the 300 boundary")
check("limits are 300 and 50", T.descriptionLimit == 300 && T.triggersLimit == 50)
let exact = String(repeating: "a", count: 300)
check("exactly 300 → unchanged", T.truncate(exact, limit: 300) == exact)
let over = String(repeating: "a", count: 301)
let cut = T.truncate(over, limit: 300)
check("301 with no separator → hard cut at 300 + …", cut == String(repeating: "a", count: 300) + "…")
let old200 = String(repeating: "b", count: 250)
check("250 characters (cut by the old 200 limit) → kept whole", T.truncate(old200, limit: 300) == old200)

print("▶️  2. cut at a separator")
let en = String(repeating: "x", count: 200) + ", use when the user asks for an invoice. " + String(repeating: "y", count: 100)
let enCut = T.truncate(en, limit: 300)
check("English: cut at the last \". \" in range, then …", enCut.hasSuffix("for an invoice…") && enCut.count <= 301)
let zh = String(repeating: "甲", count: 200) + "，当用户提到发票、报销时使用。" + String(repeating: "乙", count: 120)
let zhCut = T.truncate(zh, limit: 300)
check("Chinese: cut at 。 → ends 报销时使用…", zhCut.hasSuffix("报销时使用…"))
check("Chinese: counted in characters, not bytes", T.truncate(String(repeating: "汉", count: 300), limit: 300).count == 300)
let version = String(repeating: "z", count: 290) + " v2.5 then more text here"
check("a version's dot is not a sentence end → hard cut", T.truncate(version, limit: 300).count == 301
      && !T.truncate(version, limit: 300).hasSuffix("v2…"))
let early = "a, " + String(repeating: "q", count: 400)
check("a separator only in the first half is ignored (hard cut)", T.truncate(early, limit: 300).count == 301)

print("▶️  3. triggers parsing")
check("comma string", T.parseTriggers("invoice, receipt,报销") == ["invoice", "receipt", "报销"])
check("顿号 / full-width comma / semicolon", T.parseTriggers("发票、报销，账单；税") == ["发票", "报销", "账单", "税"])
check("flow list with quotes", T.parseTriggers("[\"invoice\", 'receipt', 发票]") == ["invoice", "receipt", "发票"])
check("empty and repeated items dropped", T.parseTriggers("a, , a, b") == ["a", "b"])
check("block list items", T.parseTriggerItems([" invoice", " \"发票\"", " receipt, 报销"]) == ["invoice", "发票", "receipt", "报销"])
check("nothing → []", T.parseTriggers("   ").isEmpty)

print("▶️  4. triggers text (≤ 50)")
check("none → \"\"", T.triggersText([]).isEmpty)
check("short list joined with \", \"", T.triggersText(["invoice", "发票"]) == "invoice, 发票")
let many = ["invoice", "receipt", "reimbursement", "expense report", "tax", "VAT", "账单"]
let mt = T.triggersText(many)
check("too long → whole items while they fit, then …", mt == "invoice, receipt, reimbursement, expense report…" && mt.count <= 51)
check("length counter", T.triggersLength(many) == many.joined(separator: ", ").count)
let longOne = [String(repeating: "长", count: 80)]
check("a single item over 50 → cut to 50 + …", T.triggersText(longOne) == String(repeating: "长", count: 50) + "…")

print("▶️  5. SKILL.md frontmatter")
let withString = SkillStore.parse(skillMD: "---\nname: inv\ndescription: Invoices.\ntriggers: invoice, 发票\n---\nBody")
check("string triggers parsed", withString.triggers == ["invoice", "发票"] && withString.description == "Invoices." && withString.body == "Body")
let withList = SkillStore.parse(skillMD: "---\nname: inv\ntriggers:\n  - invoice\n  - \"发票\"\ndescription: Invoices.\nversion: 1.2.0\n---\nBody")
check("YAML list triggers parsed, keys after it still read",
      withList.triggers == ["invoice", "发票"] && withList.description == "Invoices." && withList.version == "1.2.0")
let withFlow = SkillStore.parse(skillMD: "---\nname: inv\ndescription: d\ntriggers: [a, b]\n---\n")
check("flow list triggers parsed", withFlow.triggers == ["a", "b"])
let old = SkillStore.parse(skillMD: "---\nname: legacy\ndescription: An old skill.\nversion: 1.0.0\n---\n# Body\n")
check("an old skill without triggers is unchanged", old.triggers.isEmpty && old.name == "legacy"
      && old.description == "An old skill." && old.body == "# Body")
let folded = SkillStore.parse(skillMD: "---\nname: f\ndescription: >-\n  line one\n  line two\ntriggers: x\n---\n")
check("block-scalar description still folds, triggers after it", folded.description == "line one line two" && folded.triggers == ["x"])
let emptyList = SkillStore.parse(skillMD: "---\nname: e\ntriggers:\ndescription: d\n---\n")
check("an empty triggers: line does not eat the next key", emptyList.triggers.isEmpty && emptyList.description == "d")
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("skilltrig-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (block + "\n" + parser + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1 }

print("\n▶️  6. wiring")
check("prompt: description through SkillPromptText.truncate at the 300 limit",
      store.contains("let desc = SkillPromptText.truncate(skill.description, limit: SkillPromptText.descriptionLimit)"))
check("prompt: no hard 200 cut left", !store.contains("let maxDescLength = 200"))
check("prompt: <triggers> only when there are any",
      store.contains("if !triggers.isEmpty {\n                xml += \"    <triggers>\\(triggers.xmlEscaped)</triggers>\\n\""))
check("triggers come from the file on every load (not skills.db)",
      store.contains("triggers = parsed.triggers") && store.contains("useCount: useCount,\n                    triggers: triggers")
      && !store.contains("triggers TEXT"))
check("rescan refreshes triggers", store.components(separatedBy: "skills[idx].triggers = parsed.triggers").count - 1 == 2)
check("skill-creator documents triggers and both limits, version bumped",
      store.contains("- `triggers` (optional)") && store.contains("**300 characters**") && store.contains("**50 characters**")
      && store.contains("private static let skillCreatorVersion = \"2.2.0\"") && store.contains("version: 2.2.0"))
let page = read("Views/Skills/SkillsManagementView.swift")
check("settings: list rows and the detail page show the length note",
      page.contains("SkillPromptLengthNote(description: skill.description, triggers: skill.triggers)\n")
      && page.contains("SkillPromptLengthNote(description: skill.description, triggers: skill.triggers, explains: true)"))
let catalog = read("Localizable.xcstrings")
for key in ["\"Triggers\"", "\"Description %lld/%lld\"", "\"Triggers %lld/%lld\"",
            "\"The model only sees the first %lld characters of the description and %lld of the triggers. The rest is cut off.\""] {
    check("catalog has \(key)", catalog.contains(key + " : {"))
}

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
