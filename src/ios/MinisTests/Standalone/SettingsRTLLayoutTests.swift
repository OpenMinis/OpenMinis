#!/usr/bin/env swift
// [FEAT-261105-11] Minimal right-to-left layout for Arabic and Persian.
//
// Only settings-type screens mirror; chat, terminal, code and file content
// keep the left-to-right layout `Bundle.forcesLeftToRightLayout` gives the
// whole app. Every other language must lay out exactly as before.
//
// Run: swift SettingsRTLLayoutTests.swift
//
// Part 1 compiles the shipping Shared/BundleLanguageOverride.swift with a
// small driver (swiftc, macOS) and checks the real direction for every
// language the picker offers. Part 2 checks the wiring in the sources.
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) — expected true, got false")
    if !cond { failures += 1 }
}

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func codeOnly(_ src: String) -> String {
    src.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
}
func count(_ needle: String, in hay: String) -> Int {
    hay.components(separatedBy: needle).count - 1
}

// MARK: - Part 1: the real helper, per language

let appearance = source("Views/Settings/AppearanceSettingsView.swift")
let idRegex = try! NSRegularExpression(pattern: #"LanguageOption\(id:\s*"([^"]*)""#)
let ids = idRegex.matches(in: appearance, range: NSRange(appearance.startIndex..., in: appearance))
    .map { String(appearance[Range($0.range(at: 1), in: appearance)!]) }
    .filter { !$0.isEmpty }
print("Part 1: direction per picker language (\(ids.count) languages)")
check("picker lists 24 languages besides System (found \(ids.count))", ids.count >= 24)

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rtl-test-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let helper = tmp.appendingPathComponent("BundleLanguageOverride.swift")
// The helper is deliberately a no-op on the Mac (checked in part 2); this
// driver runs on the Mac host, so compile the iOS branch.
let helperSource = source("Shared/BundleLanguageOverride.swift")
try! helperSource.replacingOccurrences(of: "#if os(macOS)", with: "#if IOS_BRANCH_UNDER_TEST_IS_NOT_MAC")
    .write(to: helper, atomically: true, encoding: .utf8)
let driver = tmp.appendingPathComponent("main.swift")
try! """
import Foundation
for code in CommandLine.arguments.dropFirst() {
    let d = AppLayoutDirection.settingsDirection(appLanguage: code)
    print("\\(code)=\\(d == nil ? "inherit" : "\\(d!)")")
}
""".write(to: driver, atomically: true, encoding: .utf8)
let exe = tmp.appendingPathComponent("rtl").path

func run(_ args: [String]) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = args
    let pipe = Pipe()
    p.standardOutput = pipe
    p.standardError = pipe
    try! p.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

let (buildStatus, buildLog) = run(["swiftc", "-o", exe, helper.path, driver.path])
check("shipping helper compiles", buildStatus == 0)
if buildStatus != 0 { print(buildLog) }

if buildStatus == 0 {
    let (_, out) = run([exe] + ids)
    var result: [String: String] = [:]
    for line in out.split(separator: "\n") {
        let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
        if parts.count == 2 { result[parts[0]] = parts[1] }
    }
    let rtl: Set<String> = ["ar", "fa"]
    for code in ids {
        if rtl.contains(code) {
            check("\(code): settings screens mirror (rightToLeft)", result[code] == "rightToLeft")
        } else {
            check("\(code): untouched, inherits the left-to-right root", result[code] == "inherit")
        }
    }
}
try? FileManager.default.removeItem(at: tmp)

// MARK: - Part 2: wiring

print("Part 2: wiring")
let helperSrc = codeOnly(source("Shared/BundleLanguageOverride.swift"))
check("modifier leaves the view untouched when no RTL direction applies",
      helperSrc.contains("} else {\n            content\n        }"))
check("macOS layout untouched: settingsDirection is nil on the Mac",
      helperSrc.contains("#if os(macOS)\n        return nil\n        #else"))
check("macOS layout untouched: keepsLeftToRight is a no-op on the Mac",
      helperSrc.contains("#if os(macOS)\n        content\n        #else"))
check("monospaced fields keep the monospaced font outside RTL",
      helperSrc.contains("isEmpty && rightToLeft ? .system(style) : .system(style, design: .monospaced)"))

let app = codeOnly(source("MinisApp.swift"))
check("app root still forces left-to-right in an RTL launch",
      app.contains("if Bundle.forcesLeftToRightLayout { dir = .leftToRight }"))
check("app root is not mirrored wholesale", !app.contains(".settingsLayoutDirection()\n                .dynamicTypeSize"))

let sheet = codeOnly(source("Views/Settings/SettingsSheet.swift"))
check("Settings sheet root opts in", count(".settingsLayoutDirection()", in: sheet) == 1)

// Chat, terminal and content screens must never opt in.
let ltrOnly = ["Views/ContentView/ContentView.swift",
               "Views/Settings/LogManagementView.swift",
               "Views/Settings/MemoryManagementView.swift",
               "Views/Settings/SoulSettingsView.swift",
               "Views/Skills/SkillsManagementView.swift"]
for rel in ltrOnly {
    check("\(rel) does not mirror", !codeOnly(source(rel)).contains(".settingsLayoutDirection()"))
}
let fm = FileManager.default
for dir in ["Views/Chat", "iSH/Terminal"] {
    let base = iosRoot.appendingPathComponent(dir)
    let files = (fm.enumerator(atPath: base.path)?.allObjects as? [String] ?? []).filter { $0.hasSuffix(".swift") }
    let hits = files.filter { codeOnly((try? String(contentsOfFile: base.appendingPathComponent($0).path, encoding: .utf8)) ?? "").contains(".settingsLayoutDirection()") }
    check("\(dir) has no mirrored screen (\(files.count) files)", hits.isEmpty)
}
check("log output pinned left-to-right",
      codeOnly(source("Views/Settings/LogManagementView.swift")).contains("LogTextView(text: content)\n                    .keepsLeftToRight()"))
check("SOUL.md editor pinned left-to-right",
      codeOnly(source("Views/Settings/SoulSettingsView.swift")).contains(".keepsLeftToRight()"))
check("memory editor pinned left-to-right",
      codeOnly(source("Views/Settings/MemoryManagementView.swift")).contains(".keepsLeftToRight()"))
check("skill file editors pinned left-to-right",
      count(".keepsLeftToRight()", in: codeOnly(source("Views/Skills/SkillsManagementView.swift"))) == 3)
let detail = codeOnly(source("Views/Providers/ProviderInstanceDetailView.swift"))
check("User-Agent field: monospaced input, LTR", detail.contains(".monospacedInput(editingCustomUserAgent)"))
check("API base field: monospaced input, LTR", detail.contains(".monospacedInput(editingCustomBaseURL)"))

// MARK: - Part 3: catalog bidi isolation

print("Part 3: catalog")
let catalogURL = iosRoot.appendingPathComponent("Localizable.xcstrings")
let catalog = try! JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as! [String: Any]
let strings = catalog["strings"] as! [String: [String: Any]]
func value(_ key: String, _ loc: String) -> String? {
    let locs = strings[key]?["localizations"] as? [String: Any]
    let unit = (locs?[loc] as? [String: Any])?["stringUnit"] as? [String: Any]
    return unit?["value"] as? String
}
for loc in ["ar", "fa"] {
    check("\(loc): \"/v1\" isolated as left-to-right",
          value("Auto Append \"/v1\"", loc)?.contains("\u{2066}/v1\u{2069}") == true)
}
check("ar: \"iOS 18+\" isolated", value("\"Automatic\" uses the system icon which adapts to Dark Mode on iOS 18+.", "ar")?.contains("\u{2066}iOS 18+\u{2069}") == true)
var leaked: [String] = []
for (key, entry) in strings {
    for (loc, _) in (entry["localizations"] as? [String: Any]) ?? [:] where loc != "ar" && loc != "fa" {
        if let v = value(key, loc), v.contains("\u{2066}") { leaked.append("\(loc):\(key)") }
    }
}
check("no other locale gained an isolate mark (\(leaked.prefix(3)))", leaked.isEmpty)

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILURE(S)")
exit(failures == 0 ? 0 : 1)
