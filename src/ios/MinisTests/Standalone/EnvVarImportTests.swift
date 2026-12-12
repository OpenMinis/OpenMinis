#!/usr/bin/env swift
// [OpenMinis/OpenMinis#548] Environment variable import: the parser against
// the shared vectors in src/shared/envvars/dotenv-cases.json (key, decoded
// value, status and warnings of every entry, in file order; fileError), plus
// a few iOS-only checks (store lookup statuses, limits, shortcut keys).
//
// Compiles Shared/EnvVarImport.swift on its own (no app, no simulator).
// Run: swift EnvVarImportTests.swift
import Foundation

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let ios = here.deletingLastPathComponent().deletingLastPathComponent()
let repo = ios.deletingLastPathComponent().deletingLastPathComponent()
let source = try! String(contentsOf: ios.appendingPathComponent("Shared/EnvVarImport.swift"), encoding: .utf8)
let vectors = repo.appendingPathComponent("src/shared/envvars/dotenv-cases.json").path

let tests = #"""
var failures = 0
var passed = 0
func check(_ label: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    if ok { passed += 1 } else { failures += 1; print("  ❌ \(label) \(detail())") }
}
let data = FileManager.default.contents(atPath: CommandLine.arguments[1])!
let root = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
let cases = root["cases"] as! [[String: Any]]
print("▶️  shared vectors (\(cases.count) cases)")
for c in cases {
    let name = c["name"] as! String
    let format: EnvVarImport.Format = (c["format"] as! String) == "json" ? .json : .env
    let expect = c["expect"] as! [[String: Any]]
    do {
        let got = try EnvVarImport.parse(c["input"] as! String, format: format)
        // Every difference from the vector, as (field, actual, expected).
        var diffs: [(String, String, String)] = []
        if let fe = c["fileError"] as? String { diffs.append(("fileError", "none", fe)) }
        if got.count != expect.count { diffs.append(("count", "\(got.count)", "\(expect.count)")) }
        for (g, e) in zip(got, expect) {
            if g.key != e["key"] as! String { diffs.append(("key", g.key, e["key"] as! String)) }
            if g.value != e["value"] as! String { diffs.append(("value", g.value, e["value"] as! String)) }
            if g.status.rawValue != e["status"] as! String { diffs.append(("status", g.status.rawValue, e["status"] as! String)) }
            let w = g.warnings.map(\.rawValue), ew = e["warnings"] as! [String]
            if w != ew { diffs.append(("warnings", "\(w)", "\(ew)")) }
        }
        for d in diffs { check("\(name): \(d.0)", false, "got \(d.1.debugDescription) want \(d.2.debugDescription)") }
        if diffs.isEmpty { passed += 1; print("  ✅ \(name)") } else { print("  ❌ \(name)") }
    } catch {
        let want = c["fileError"] as? String
        check("\(name): fileError", want == (error as? EnvVarImport.FileError)?.rawValue, "got \(error)")
        print("  ✅ \(name) (fileError \(want ?? "-"))")
    }
}

print("▶️  iOS-only")
let existing = ["FOO": "bar", "TOKEN": "old"]
let s = try! EnvVarImport.parse("FOO=bar\nTOKEN=new\nNEW=1\n", format: .env, existing: existing)
check("identical", s[0].status == .identical)
check("conflict", s[1].status == .conflict)
check("new", s[2].status == .new)
let sc = try! EnvVarImport.parse("MINIS_SHORTCUT_OPT_SMS=\"a\nb\"\n", format: .env)
check("shortcut keys keep line breaks (not sanitized)", sc.first?.status == .new)
let many = (0...EnvVarImport.maxEntries).map { "K\($0)=v" }.joined(separator: "\n")
check("over 500 entries is a file error", (try? EnvVarImport.parse(many, format: .env)) == nil)
let longKey = String(repeating: "A", count: 256) + "=v"
check("key over 255 chars is invalid_key", (try! EnvVarImport.parse(longKey, format: .env)).first?.status == .invalidKey)
let big = Data(repeating: 0x41, count: EnvVarImport.maxBytes + 1)
check("over 1 MiB is a file error", (try? EnvVarImport.parse(big)) == nil)
check("json detected by extension", EnvVarImport.guessFormat(text: "A=1", fileName: "x.json") == .json)
check("json detected by brace", EnvVarImport.guessFormat(text: " {\"A\":1}") == .json)
let b = try! EnvVarImport.parse("{\"B\":true}", format: .json)
check("json bool coerced", b.first?.value == "true" && b.first?.warnings == [.coerced])
let dupBad = try! EnvVarImport.parse("FOO=one\nFOO=base64:!!\n", format: .env)
check("an invalid later row does not make the earlier one a duplicate", dupBad[0].status == .new && dupBad[1].status == .invalidValue)

print("\n\(passed) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("envvarimport-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! ("import Foundation\n" + source + "\n" + tests).write(to: main, atomically: true, encoding: .utf8)
let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
proc.arguments = ["swift", main.path, vectors]
try! proc.run(); proc.waitUntilExit()
try? FileManager.default.removeItem(at: tmp)
exit(proc.terminationStatus)
