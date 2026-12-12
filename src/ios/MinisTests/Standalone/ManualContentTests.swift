// [DOC-261103-01] The built-in manual (src/shared/manual -> /var/minis/docs).
//
// - Every page has the fixed 5-line head (title, keywords, kind, platform,
//   source), a lower-case hyphenated name and a "## 常见问法" section; the
//   README router stays within 40 lines; the required pages exist.
// - The generated pages, INDEX, VERSION and the iOS payload are current:
//   `scripts/manual/gen_manual.py --check` exits 0. That also validates every
//   platform's manual (DOC-261104-01): no other platform's commands or terms,
//   no markers left, _map.md and cli/ agree, see_also / README targets exist,
//   page heads, README <= 40 lines, required pages, two runs identical.
// - The payload is the iOS manual plus the macOS differences.
// - The system-prompt disclosure is the same text on every platform that has
//   it (src/shared/prompts/manual-disclosure.txt); iOS must have it, Android
//   and Windows are checked once their source carries the line.
// - iOS wiring: synced before the bind, bound read-only, file tools refuse
//   writes, file_read resolves it, it is not a Shared Folder.
//
// Standalone: `swift ManualContentTests.swift` from this directory.
import Foundation

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  ✅ \(name)" : "  ❌ \(name)\(detail.isEmpty ? "" : " — \(detail)")")
    if !ok { failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let repo = iosRoot.deletingLastPathComponent().deletingLastPathComponent()
let manual = repo.appendingPathComponent("src/shared/manual")
func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
func ios(_ path: String) -> String { read(iosRoot.appendingPathComponent(path)) }

// MARK: pages
print("▶️  pages")
let fm = FileManager.default
var pages: [String] = []
if let walker = fm.enumerator(atPath: manual.path) {
    for case let rel as String in walker where rel.hasSuffix(".md") { pages.append(rel) }
}
pages.sort()
check("the manual has pages", pages.count > 20, "\(pages.count)")
let kinds: Set<String> = ["cli", "concept", "recipe", "faq", "deeplink", "error"]
let platforms: Set<String> = ["ios", "android", "windows", "macos"]
var badHead: [String] = [], badName: [String] = [], noAsk: [String] = []
for rel in pages {
    let lines = read(manual.appendingPathComponent(rel)).components(separatedBy: "\n")
    let ok = lines.count > 5
        && lines[0].hasPrefix("# ") && lines[0].count > 2
        && lines[1].hasPrefix("keywords: ") && lines[1].count > 12
        && lines[2].hasPrefix("kind: ") && kinds.contains(String(lines[2].dropFirst(6)))
        && lines[3].hasPrefix("platform: ")
        && Set(lines[3].dropFirst(10).split(separator: ",").map(String.init)).isSubset(of: platforms)
        && !lines[3].dropFirst(10).isEmpty
        && lines[4].hasPrefix("source:")
    if !ok { badHead.append(rel) }
    let name = (rel as NSString).lastPathComponent
    let nameOK = ["README.md", "INDEX.md"].contains(name)
        || name.range(of: #"^_?[a-z0-9]+(-[a-z0-9]+)*\.md$"#, options: .regularExpression) != nil
    let dirOK = rel.split(separator: "/").dropLast().allSatisfy { $0.range(of: #"^[a-z0-9]+(-[a-z0-9]+)*$"#, options: .regularExpression) != nil }
    if !(nameOK && dirOK) { badName.append(rel) }
    if name != "INDEX.md" && !lines.contains("## 常见问法") { noAsk.append(rel) }
}
check("every page starts with the 5-line head", badHead.isEmpty, badHead.joined(separator: ", "))
check("names are lower case with hyphens", badName.isEmpty, badName.joined(separator: ", "))
check("every page ends with 常见问法", noAsk.isEmpty, noAsk.joined(separator: ", "))
check("README router is at most 40 lines",
      read(manual.appendingPathComponent("README.md")).trimmingCharacters(in: .newlines).components(separatedBy: "\n").count <= 40)
let required = ["README.md", "VERSION", "INDEX.md", "platforms.md",
                "concepts/directories.md", "concepts/minis-url-scheme.md", "concepts/mounts.md",
                "cli/_map.md", "cli/_gotchas.md", "cli/minis-config.md", "cli/minis-open.md",
                "config/envvars.md", "config/network-tailscale.md", "config/image-voice-video.md", "config/providers.md",
                "deeplinks/writing-rules.md", "deeplinks/routes.md",
                "errors/tool-errors.md", "errors/mounts.md", "errors/config-errors.md",
                "faq/shared-vs-workspace.md", "faq/ish-limits.md"]
let missing = required.filter { !fm.fileExists(atPath: manual.appendingPathComponent($0).path) }
check("the required pages exist", missing.isEmpty, missing.joined(separator: ", "))

// MARK: generator
print("▶️  generated content is current")
let gen = Process()
gen.executableURL = URL(fileURLWithPath: "/usr/bin/env")
gen.arguments = ["python3", repo.appendingPathComponent("scripts/manual/gen_manual.py").path, "--check"]
let pipe = Pipe()
gen.standardOutput = pipe
gen.standardError = pipe
try? gen.run()
gen.waitUntilExit()
let genOut = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
check("gen_manual.py --check passes (run the script to refresh)", gen.terminationStatus == 0, genOut.trimmingCharacters(in: .whitespacesAndNewlines))

// MARK: prompt parity
print("▶️  prompt disclosure is the same on every platform")
let canonical = read(repo.appendingPathComponent("src/shared/prompts/manual-disclosure.txt")).trimmingCharacters(in: .newlines)
check("canonical text exists", canonical.hasPrefix("Minis manual: /var/minis/docs/"))

/// The string value starting at the literal that holds `marker`, following
/// adjacent literals joined by `+` (Swift, Kotlin) or Rust `\` line
/// continuations / concat!.
func literalValue(in source: String, marker: String) -> String? {
    guard let hit = source.range(of: "\"" + marker) else { return nil }
    var i = hit.lowerBound
    var out = ""
    while i < source.endIndex, source[i] == "\"" {
        var j = source.index(after: i)
        while j < source.endIndex && source[j] != "\"" {
            if source[j] == "\\" {
                let n = source[source.index(after: j)]
                switch n {
                case "n": out += "\n"
                case "\"": out += "\""
                case "\\": out += "\\"
                case "t": out += "\t"
                case "$": out += "$"
                case "\n":  // Rust line continuation: skip the newline and indentation
                    var k = source.index(j, offsetBy: 2)
                    while k < source.endIndex && (source[k] == " " || source[k] == "\t") { k = source.index(after: k) }
                    j = k
                    continue
                default: out += "\\" + String(n)
                }
                j = source.index(j, offsetBy: 2)
                continue
            }
            out.append(source[j])
            j = source.index(after: j)
        }
        guard j < source.endIndex else { return nil }
        var k = source.index(after: j)
        // Skip whitespace, '+' and ',' (concat!) to the next literal, if any.
        while k < source.endIndex && " \t\n+,".contains(source[k]) { k = source.index(after: k) }
        i = k
    }
    // The disclosure is one line; the expression may go on with more prompt.
    return out.replacingOccurrences(of: "${'$'}", with: "$").components(separatedBy: "\n").first
}

let marker = "Minis manual: /var/minis/docs/"
let iosPrompt = ios("Agent/Chat/AIChatViewModel+SystemPrompt.swift")
let iosValue = literalValue(in: iosPrompt, marker: marker)?.trimmingCharacters(in: .newlines)
check("iOS prompt carries the disclosure verbatim", iosValue == canonical, iosValue ?? "absent")
check("iOS puts it after the /var/minis directory list",
      (iosPrompt.range(of: "NetworkMountPrompt.section(")?.lowerBound).map { a in
          (iosPrompt.range(of: "\"" + marker)?.lowerBound).map { a < $0 } ?? false } ?? false)

func platformSources(_ dir: String, ext: String) -> [(String, String)] {
    let root = repo.appendingPathComponent(dir)
    var out: [(String, String)] = []
    guard let walker = fm.enumerator(atPath: root.path) else { return out }
    for case let rel as String in walker where rel.hasSuffix(ext) && !rel.contains("/test/") && !rel.contains("/tests/") && !rel.contains("/build/") && !rel.contains("/target/") {
        let s = read(root.appendingPathComponent(rel))
        if s.contains("\"" + marker) { out.append((dir + "/" + rel, s)) }
    }
    return out
}
for (label, dir, ext) in [("Android", "src/android/app/src/main", ".kt"), ("Windows", "src/windows/crates", ".rs")] {
    let hits = platformSources(dir, ext: ext)
    if hits.isEmpty {
        print("  ⏳ \(label): disclosure not in source yet (checked once it is)")
        continue
    }
    for (path, s) in hits {
        let v = literalValue(in: s, marker: marker)?.trimmingCharacters(in: .newlines)
        check("\(label) \(path) matches the canonical text", v == canonical, v ?? "unreadable")
    }
}

// MARK: skills section points at the official repository
// [DOC-261105-02, DOC-261105-03] The Skills section of the system prompt names the official
// skill repository, in one literal, right after its first sentence, with the
// same words on iOS, Android and Windows.
print("▶️  Skills section names the official repo on every platform")
let skillsLead = "Reusable instruction sets stored at /var/minis/skills/<name>/SKILL.md. Read the SKILL.md file to load full instructions before using a skill."
let skillsRepoLine = "If no installed skill fits the task, try finding an official skill in the GitHub repo https://github.com/OpenMinis/MinisSkills."
for (label, path) in [("iOS", "src/ios/Agent/Session/SkillStore.swift"),
                      ("Android", "src/android/app/src/main/java/com/openminis/app/data/repository/SkillRepository.kt"),
                      ("Windows", "src/windows/crates/minis-agent/src/session/skills.rs"),
                      ("Windows test expectation", "src/windows/crates/minis-agent/src/session/skills_tests.rs")] {
    let s = read(repo.appendingPathComponent(path))
    check("\(label): the repo sentence follows the first sentence in the same literal",
          s.contains(skillsLead + " " + skillsRepoLine + "\\n\\n"), path)
    check("\(label): exactly one copy", s.components(separatedBy: skillsRepoLine).count == 2, path)
}

// MARK: iOS wiring
print("▶️  iOS wiring")
let coord = ios("Agent/ISH/ISHExecutionCoordinator.swift")
let sync = coord.range(of: "MinisManual.syncIfNeeded()")?.lowerBound
let bind = coord.range(of: "(MinisManual.hostDir, MinisManual.linuxDir, true)")?.lowerBound
check("performMount syncs, then binds the manual read-only", sync != nil && bind != nil && sync! < bind!)
check("read-only entries use the read-only bind",
      coord.contains("ISHKernel.shared.bindMountPath(linuxDir, toHostPath: persistDir.path, readOnly: true)"))
check("nothing is migrated into the read-only manual", coord.contains("if isDir && !readOnly {"))
let tools = ios("Agent/Chat/AIChatViewModel+FileTools.swift")
check("file_write and file_edit refuse writes into it",
      tools.components(separatedBy: "MinisManual.writeRefusal(path: path)").count - 1 == 2)
check("file_read resolves /var/minis/docs before any mount", tools.contains("case \"docs\":") && tools.contains("base = MinisManual.hostDir"))
let manualSwift = ios("Shared/Platform/MinisManual.swift")
check("refusal text matches Android's",
      manualSwift.contains("is inside the read-only Minis manual (\\(linuxDir)) and cannot be modified. ")
      && manualSwift.contains("Write your own files to /var/minis/workspace/ or /var/minis/shared/ instead."))
check("host copy is outside the Files-visible App Group root", manualSwift.contains("AppDirectories.library.appendingPathComponent(\"MinisManual/docs\""))
check("host copy is excluded from the system backup", manualSwift.contains("isExcludedFromBackup = true"))
check("not a Shared Folder", !ios("Views/Settings/SharedFolderVisibility.swift").contains("\"docs\""))
let payload = ios("Shared/Platform/MinisManualPayload.swift")
check("the payload is bundled with a version", payload.contains("enum MinisManualPayload") && payload.contains("static let version = \"manual-"))

// MARK: per-platform manual (DOC-261104-01)
print("▶️  the app ships the iOS / macOS manual, not every platform's")
let macStart = payload.range(of: "static let macRemoved")?.lowerBound ?? payload.endIndex
let iosPart = String(payload[..<macStart])
let macPart = String(payload[macStart...])
for term in ["android-", "windows-", "shizuku", "proot", "powershell", "<!--@"] {
    check("iOS manual never mentions \(term)", iosPart.range(of: term, options: .caseInsensitive) == nil)
    check("macOS differences never mention \(term)", macPart.range(of: term, options: .caseInsensitive) == nil)
}
let macRemovedLine = macPart.components(separatedBy: "\n").first ?? ""
let macMissing = ["alarm", "clipboard", "device", "healthkit", "homekit", "media", "nfc", "player"]
    .filter { !macRemovedLine.contains("\"cli/apple-\($0).md\"") }
check("macOS drops the pages of the apple-* commands the Mac does not have", macMissing.isEmpty, macMissing.joined(separator: ", "))
check("macOS has its own version", payload.contains("static let macVersion = \"manual-"))
check("MinisManual syncs this platform's manual and stamps its version",
      manualSwift.contains("let files = bundled.files") && manualSwift.contains("\\(bundled.version) app")
      && manualSwift.contains("#if os(macOS)") && manualSwift.contains("MinisManualPayload.macFiles"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
