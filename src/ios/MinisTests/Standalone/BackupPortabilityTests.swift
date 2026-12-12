#!/usr/bin/env swift
// [FIX-261030-03] An export reports names another platform cannot write as
// they are (Windows illegal characters and reserved names, case conflicts,
// over-long names and paths) in the manifest's `warnings.portability`, and
// never renames anything.
//
// The BackupPortability block is cut out of BackupFileTreeExporter.swift and
// compiled with this harness; the wiring is checked against the sources.
//
// Run: swift BackupPortabilityTests.swift   (needs swiftc)
import Foundation

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
func read(_ rel: String) -> String { (try? String(contentsOf: here.appendingPathComponent(rel), encoding: .utf8)) ?? "" }
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.lowerBound..<r1.upperBound])
}
var failures = 0
func check(_ label: String, _ ok: Bool) { print(ok ? "  ✅ \(label)" : "  ❌ \(label)"); if !ok { failures += 1 } }

let tree = read("../../Agent/Backup/BackupFileTreeExporter.swift")
guard let block = between(tree, "// BEGIN BackupPortability", "// END BackupPortability") else {
    print("❌ BackupPortability block not found"); exit(1)
}

let harness = "import Foundation\n" + block + #"""

var fails = 0
func CHECK(_ label: String, _ ok: Bool, _ detail: String = "") { print("  \(ok ? "✅" : "❌") \(label) \(ok ? "" : detail)"); if !ok { fails += 1 } }
typealias P = BackupPortability

print("[1] Windows illegal characters")
for name in ["a<b", "a>b", "a:b", "a\"b", "a|b", "a?b", "a*b", "tab\there", "nul\u{0}x", "bell\u{7}", "trailing.", "trailing "] {
    CHECK("illegal: \(name.debugDescription)", P.hasInvalidChars(name))
}
for name in ["normal.md", "说明文档.md", "emoji 🚀.txt", ".env", "a.b.c", "space inside.txt", "dash-and_underscore"] {
    CHECK("fine: \(name)", !P.hasInvalidChars(name))
}

print("[2] reserved names")
for name in ["CON", "con", "Con.txt", "PRN", "aux.md", "NUL", "nul.tar.gz", "COM1", "com9.log", "LPT1", "lpt9"] {
    CHECK("reserved: \(name)", P.isReserved(name))
}
for name in ["CONSOLE", "con1", "COM0", "COM10", "LPT0", "xcon", "nul_", "auxiliary.md"] {
    CHECK("not reserved: \(name)", !P.isReserved(name))
}

print("[3] a whole export")
let long = String(repeating: "长", count: 86)          // 258 UTF-8 bytes
let deep = (0..<60).map { "dir\($0)" }.joined(separator: "/") + "/file.txt"   // > 240
let paths = [
    "skills/demo/SKILL.md",
    "skills/demo/scripts/run.sh",
    "skills/demo/references/api/v2.md",
    "skills/demo/assets/图标.png",
    "skills/demo/Notes.md", "skills/demo/notes.md",            // case conflict
    "skills/demo/Assets/x.png",                                 // conflicts with assets/
    "skills/demo/what?.md", "skills/demo/what?.md",             // listed twice: counted once
    "skills/demo/con.txt",
    "skills/demo/\(long).md",
    "shared/" + deep,
]
let r = P.check(paths: paths)
CHECK("invalid chars: what?.md once", r.invalidChars.count == 1 && r.invalidChars.examples == ["skills/demo/what?.md"], "\(r.invalidChars)")
CHECK("reserved: con.txt", r.reservedNames.examples == ["skills/demo/con.txt"], "\(r.reservedNames)")
CHECK("case conflicts: both names listed, per directory",
      Set(r.caseConflicts.examples) == ["skills/demo/Assets <-> skills/demo/assets", "skills/demo/Notes.md <-> skills/demo/notes.md"],
      "\(r.caseConflicts)")
CHECK("too long: the 258-byte name and the 240+ path",
      r.tooLong.count == 2 && r.tooLong.examples.contains("skills/demo/\(long).md") && r.tooLong.examples.contains("shared/" + deep),
      "\(r.tooLong)")
CHECK("total is the sum", r.total == r.invalidChars.count + r.reservedNames.count + r.caseConflicts.count + r.tooLong.count && r.total == 6, "\(r.total)")
CHECK("Chinese names, deep normal paths: nothing", P.check(paths: ["skills/技能/说明/文档.md", "skills/a/b/c/d/e/f.md"]).total == 0)
CHECK("an empty export: nothing", P.check(paths: []).total == 0)
let s255 = String(repeating: "a", count: 255), s256 = String(repeating: "a", count: 256)
// Either is over 240 as a path; only the 256-byte one is also a name too long.
CHECK("a 255-byte name is fine as a name, 256 is not",
      P.check(paths: [s255]).tooLong.examples == [s255] && P.check(paths: [s256]).tooLong.count == 2)
CHECK("a 240-unit path is fine, 241 is not",
      P.check(paths: [String(repeating: "a", count: 240)]).tooLong.count == 0
      && P.check(paths: [String(repeating: "a", count: 241)]).tooLong.count == 1)

print("[4] at most 20 examples, every one counted")
let many = (0..<50).map { "skills/s/bad\($0)?.md" }
let m = P.check(paths: many)
CHECK("50 counted, 20 listed", m.invalidChars.count == 50 && m.invalidChars.examples.count == 20 && m.total == 50)

print("[5] wire form")
let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys]
let json = String(decoding: try! enc.encode(P.check(paths: ["a/b?.md"])), as: UTF8.self)
CHECK("snake_case keys", json == #"{"case_conflicts":{"count":0,"examples":[]},"invalid_chars":{"count":1,"examples":["a\/b?.md"]},"normalization_conflicts":{"count":0,"examples":[]},"reserved_names":{"count":0,"examples":[]},"too_long":{"count":0,"examples":[]},"total":1}"#, json)
CHECK("summary line", m.summary == "invalid_chars=50 reserved_names=0 case_conflicts=0 too_long=0 normalization_conflicts=0")
let old = #"{"case_conflicts":{"count":0,"examples":[]},"invalid_chars":{"count":1,"examples":["x?"]},"reserved_names":{"count":0,"examples":[]},"too_long":{"count":0,"examples":[]},"total":1}"#
let oldR = try? JSONDecoder().decode(P.Report.self, from: Data(old.utf8))
CHECK("a manifest from before normalization_conflicts still decodes", oldR?.invalidChars.count == 1 && oldR?.normalizationConflicts.count == 0)

print("[6] Unicode normalization (NFC vs NFD) - FEAT-261030-02")
let nfc = "caf\u{E9}.md"            // é as one scalar
let nfd = "cafe\u{301}.md"          // e + combining acute
CHECK("the two spellings differ in bytes but not as Swift Strings",
      Array(nfc.utf8) != Array(nfd.utf8) && nfc == nfd)
let n1 = P.check(paths: ["skills/s/" + nfc, "skills/s/" + nfd])
CHECK("NFC café and NFD café in one directory: one conflict, both names, escaped so they differ",
      n1.normalizationConflicts.count == 1
      && n1.normalizationConflicts.examples == ["skills/s/cafe\\u{301}.md <-> skills/s/caf\\u{E9}.md"],
      "\(n1.normalizationConflicts.examples)")
CHECK("…not also reported as a case conflict, total counts it once", n1.caseConflicts.count == 0 && n1.total == 1)
CHECK("only one spelling present: nothing", P.check(paths: ["skills/s/" + nfc]).normalizationConflicts.count == 0
      && P.check(paths: ["skills/s/" + nfd]).normalizationConflicts.count == 0)
CHECK("the two spellings in different directories: nothing",
      P.check(paths: ["skills/a/" + nfc, "skills/b/" + nfd]).normalizationConflicts.count == 0)
CHECK("an NFC/NFD directory name: one conflict at that level",
      P.check(paths: ["shared/" + nfc.dropLast(3) + "/x.txt", "shared/" + nfd.dropLast(3) + "/y.txt"]).normalizationConflicts.count == 1)
CHECK("different names (a / b): nothing", P.check(paths: ["skills/s/a.md", "skills/s/b.md"]).normalizationConflicts.count == 0)
// The Chinese / emoji names restored on iPhone 11 and Pixel 4a (FIX-261030-02/03).
let realNames = ["skills/xplat-demo/说明文档.md", "skills/xplat-demo/references/中文参考.md",
                 "skills/xplat-android/说明文档.md", "skills/xplat-android/references/中文参考.md",
                 "skills/s/说明文档 🚀.md", "skills/s/图标.png", "skills/s/한국어.md", "skills/s/日本語.md",
                 "skills/s/emoji-👍🏽.txt", "skills/s/flag-🇨🇳.txt"]
let zh = P.check(paths: realNames)
CHECK("Chinese, Korean, Japanese and emoji names: no normalization conflict", zh.normalizationConflicts.count == 0 && zh.total == 0, "\(zh)")
CHECK("escaping", P.escaped("caf\u{E9}") == "caf\\u{E9}" && P.escaped("abc") == "abc")
let manyNFC = (0..<30).flatMap { i in ["d/caf\u{E9}\(i).md", "d/cafe\u{301}\(i).md"] }
let mr = P.check(paths: manyNFC)
CHECK("30 conflicts counted, 20 listed", mr.normalizationConflicts.count == 30 && mr.normalizationConflicts.examples.count == 20)
exit(fails == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("portability-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("BackupPortability compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("portability checks all pass", status == 0 && !out.contains("❌"))
}

print("[6] wiring: detection only")
let exporter = read("../../Agent/Backup/BackupExporter.swift")
let format = read("../../Agent/Backup/BackupFormat.swift")
check("checked over the complete files.index, after it is closed and before encryption",
      exporter.contains("fileIndex.close()\n        try writeBlobIndex(blobStore.blobIndex, to: staging)")
      && exporter.contains("let portability = Self.portabilityWarnings(fileIndexURL: fileIndexURL)")
      && (exporter.range(of: "let portability = Self.portabilityWarnings")!.lowerBound
          < exporter.range(of: "try encryptStagedMembers(in: staging, keys: derived)")!.lowerBound))
check("into the manifest only when there is something to say, and logged",
      exporter.contains("if let portability { manifest.warnings = .init(portability: portability) }")
      && exporter.contains("return report.total == 0 ? nil : report")
      && exporter.contains("logger.info(\"[Backup] portability paths="))
check("the manifest field is optional and decoded leniently",
      format.contains("var warnings: Warnings?") && format.contains("case warnings")
      && format.contains("warnings = try? c.decodeIfPresent(Warnings.self, forKey: .warnings)"))
check("the tree walk is unchanged: no rename anywhere",
      !block.contains("moveItem") && !block.contains("replacingOccurrences") && !tree.contains("BackupPortability.check("))
let android = read("../../../android/app/src/main/java/com/openminis/app/backup/BackupFormat.kt")
let windows = read("../../../windows/crates/minis-sync/src/backup/format.rs")
check("Android's reader ignores unknown manifest keys", android.contains("ignoreUnknownKeys = true"))
check("Windows' Manifest does not deny unknown fields", windows.contains("pub struct Manifest") && !windows.contains("deny_unknown_fields"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
