#!/usr/bin/env swift
// [FEAT-261018-08] minis-sessions-cli update: argument rules, group matching
// and the `changed` list.
//
// Compiles the REAL `sessions-update-rules` block of
// NativeOffloads/SessionsOffloadBridge.swift (between its BEGIN/END markers)
// for the host, so the spec in src/shared/cli/sessions-update.md and the code
// cannot drift apart silently. Checks:
//   [1] validation order and error codes (invalid_arguments / invalid_icon),
//       icon keys accepted trimmed and case-insensitively
//   [2] the 16 icon keys equal the edit sheet's categories
//   [3] group matching: exact, case-sensitive, trimmed; duplicates resolved
//       by newest member activity, then members over empty, then oldest
//   [4] changed: only fields whose value differs, in title/group/icon order
//
// Run: swift SessionsCliUpdateTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let bridge = source("NativeOffloads/SessionsOffloadBridge.swift")
guard let a = bridge.range(of: "// BEGIN sessions-update-rules"),
      let b = bridge.range(of: "// END sessions-update-rules") else {
    print("❌ sessions-update-rules markers not found"); exit(1)
}
let rules = "import Foundation\n" + String(bridge[a.lowerBound..<b.upperBound])

// The edit sheet's category keys, read from its source so a new tile there
// fails this test until the CLI (and the shared spec) learn it too.
let sheet = source("Views/ContentView/Sheets/SessionEditSheet.swift")
let sheetKeys: [String] = {
    guard let re = try? NSRegularExpression(pattern: #"\(\"([a-z]+)\",\s+\""#) else { return [] }
    return re.matches(in: sheet, range: NSRange(sheet.startIndex..., in: sheet)).compactMap {
        Range($0.range(at: 1), in: sheet).map { String(sheet[$0]) }
    }
}()

let main = #"""
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
typealias R = SessionsUpdateRules
func code(_ r: R.Request) -> String? { R.validate(r)?.code }

print("▶️  1. validation")
check("no field -> invalid_arguments", code(.init()) == "invalid_arguments")
check("--title only ok", code(.init(title: "x")) == nil)
check("--title-auto only ok", code(.init(titleAuto: true)) == nil)
check("--group only ok", code(.init(group: "A")) == nil)
check("--icon only ok", code(.init(icon: "code")) == nil)
check("--group \"\" is a field (ungroup)", code(.init(group: "")) == nil)
check("--icon \"\" is a field (default icon)", code(.init(icon: "")) == nil)
check("--title \"\" -> invalid_arguments", code(.init(title: "")) == "invalid_arguments")
check("--title of spaces -> invalid_arguments", code(.init(title: "   \n")) == "invalid_arguments")
check("--title with --title-auto -> invalid_arguments", code(.init(title: "x", titleAuto: true)) == "invalid_arguments")
check("unknown icon -> invalid_icon", code(.init(icon: "rocket")) == "invalid_icon")
check("emoji icon -> invalid_icon", code(.init(icon: "🚀")) == "invalid_icon")
check("icon is case-insensitive and trimmed", code(.init(icon: " Code ")) == nil && R.normalizedIcon(" Code ") == "code")
check("blank icon = default", R.normalizedIcon("  ") == "")
check("unknown icon normalizes to nil", R.normalizedIcon("rocket") == nil)
check("invalid_icon message lists every icon", R.iconNames.allSatisfy { (R.validate(.init(icon: "x"))?.message ?? "").contains($0) })
check("empty title wins over bad icon (order)", code(.init(title: "", icon: "x")) == "invalid_arguments")
check("titles are trimmed", R.normalizedTitle("  New  ") == "New")

print("\n▶️  2. icon keys")
check("16 icon keys", R.iconNames.count == 16 && Set(R.iconNames).count == 16)
check("same keys and order as SessionEditSheet", R.iconNames == SHEET_KEYS)

print("\n▶️  3. group matching")
let t0 = Date(timeIntervalSince1970: 1_000)
let folders = [
    R.FolderRef(id: "f1", name: "Work", createdAt: t0),
    R.FolderRef(id: "f2", name: "work", createdAt: t0),
    R.FolderRef(id: "f3", name: "Dup", createdAt: t0),
    R.FolderRef(id: "f4", name: "Dup", createdAt: t0.addingTimeInterval(10)),
    R.FolderRef(id: "f5", name: " Spaced ", createdAt: t0),
]
check("exact match", R.pickFolder(named: "Work", among: folders, lastActivity: [:]) == "f1")
check("case-sensitive", R.pickFolder(named: "work", among: folders, lastActivity: [:]) == "f2")
check("no match -> nil (caller creates)", R.pickFolder(named: "WORK", among: folders, lastActivity: [:]) == nil)
check("stored name compared trimmed", R.pickFolder(named: "Spaced", among: folders, lastActivity: [:]) == "f5")
check("dup: newest member activity wins",
      R.pickFolder(named: "Dup", among: folders, lastActivity: ["f3": t0.addingTimeInterval(99), "f4": t0]) == "f3")
check("dup: group with members beats empty",
      R.pickFolder(named: "Dup", among: folders, lastActivity: ["f4": t0]) == "f4")
check("dup: both empty -> oldest group",
      R.pickFolder(named: "Dup", among: folders, lastActivity: [:]) == "f3")
check("group arg trimmed", R.normalizedGroup("  A ") == "A" && R.normalizedGroup("  ") == "")

print("\n▶️  4. changed")
let s = R.Snapshot(title: "T", group: "", icon: "")
check("nothing differs -> []", R.changedFields(before: s, after: s).isEmpty)
check("title + group in fixed order",
      R.changedFields(before: s, after: .init(title: "U", group: "A", icon: "")) == ["title", "group"])
check("all three in order",
      R.changedFields(before: s, after: .init(title: "U", group: "A", icon: "code")) == ["title", "group", "icon"])
check("icon cleared counts", R.changedFields(before: .init(title: "T", group: "", icon: "code"), after: s) == ["icon"])

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
"""#.replacingOccurrences(of: "SHEET_KEYS", with: "[" + sheetKeys.map { "\"\($0)\"" }.joined(separator: ", ") + "]")

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("sessions-cli-update-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let files: [(String, String)] = [("Rules.swift", rules), ("main.swift", main)]
for (n, c) in files { try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }
let bin = dir.appendingPathComponent("t").path

func run(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    try? p.run(); p.waitUntilExit(); return p.terminationStatus
}
guard sheetKeys.count == 16 else { print("❌ could not read 16 category keys from SessionEditSheet (got \(sheetKeys.count))"); exit(1) }
let rc = run("/usr/bin/xcrun", ["swiftc", "-target", "arm64-apple-macos15", "-o", bin] + files.map { dir.appendingPathComponent($0.0).path })
guard rc == 0 else { print("❌ compile failed"); exit(1) }
exit(run(bin, []))
