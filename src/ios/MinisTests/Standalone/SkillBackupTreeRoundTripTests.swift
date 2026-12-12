// [FIX-261029-11] A tester restoring a local backup on the iOS beta got each
// skill back as its SKILL.md alone: scripts/, references/, assets/ were gone.
//
// Two path-form traps, both reproduced here with the shipping code:
//   - restore: the containment check resolved paths with
//     `resolvingSymlinksInPath()`, which strips a leading /private only from a
//     path that exists. With the skills root in the /private/var form (the
//     App Group container) every file not yet on disk was rejected as
//     escaping its root; SKILL.md, just written by importSkillFromSync, passed.
//   - export: the tree walk stripped the root with a plain prefix test, and a
//     directory enumerator yields the root's REAL path, so a root in the /var
//     form packaged scripts/run.sh as run.sh (every nested file flattened).
// And the executable bit, which lives in iSH's meta.db, was never recorded.
//
// The exporter, blob store, zip writer/extractor, BackupPath and
// BackupGuestModes are compiled as shipped, with small stubs, and driven with
// a real skill tree under the temp dir in both /var and /private/var forms.
// The restore loop mirrors restoreFileTree + importSkills' mapping; source
// guards pin the wiring.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift SkillBackupTreeRoundTripTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}

let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let backup = ios.appendingPathComponent("Agent/Backup")
func source(_ rel: String) -> String {
    (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}

let stubs = """
import Foundation
struct AppLogger {
    let category: String
    func info(_ s: String) {}
    func debug(_ s: String) {}
    func warning(_ s: String) {}
    func error(_ s: String) { print("LOG-ERROR \\(s)") }
}
func AppLocalized(_ s: String) -> String { s }
enum BackupDelivery { static let backupsDirectoryName = "Backups" }
enum MountedFolderCoordinator { static func ensureDownloaded(_ u: URL) throws {} }
"""

let harness = #"""
import Foundation
import SQLite3

let fm = FileManager.default
func out(_ k: String, _ v: Any) { print("R \(k)=\(v)") }

let skillFiles: [String: Data] = [
    "SKILL.md": Data("---\nname: pdf-tools\ndescription: d\n---\nbody\n".utf8),
    "README.md": Data("readme\n".utf8),
    "scripts/run.sh": Data("#!/bin/sh\necho hi\n".utf8),
    "scripts/lib/util.py": Data("print(1)\n".utf8),
    "references/api.md": Data("# api\n".utf8),
    "assets/logo.png": Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) }),
    "assets/fonts/a.ttf": Data((0..<300).map { UInt8($0 % 251) }),
    "scripts/README.md": Data("same basename, other folder\n".utf8),
]

/// Export one skill tree, package it, unpack it, restore it like
/// restoreFileTree + importSkills; report what came back.
func roundTrip(_ label: String, base: URL) throws {
    let src = base.appendingPathComponent("src/skills/pdf-tools", isDirectory: true)
    for d in ["scripts/lib", "references", "assets/fonts", "empty"] {
        try fm.createDirectory(at: src.appendingPathComponent(d), withIntermediateDirectories: true)
    }
    for (k, v) in skillFiles { try v.write(to: src.appendingPathComponent(k)) }

    let staging = base.appendingPathComponent("staging")
    try fm.createDirectory(at: staging, withIntermediateDirectories: true)
    let pkg = base.appendingPathComponent("t.minisbak")
    let writer = try BackupZipWriter(url: pkg)
    let blobs = BackupBlobStore(stagingRoot: staging, maxFileBytes: nil)
    blobs.packageSink = writer
    let idxURL = staging.appendingPathComponent("files.index.jsonl")
    let idx = BackupFileIndexWriter(url: idxURL)
    let modes = ["scripts/run.sh": 0o755]
    _ = try BackupFileTreeExporter(blobStore: blobs, fileIndex: idx)
        .export(root: src, logicalPrefix: "skills/pdf-tools", category: .skills,
                modeFor: { rel, _ in modes[rel] ?? 0o644 })
    idx.close()
    _ = try writer.addFile(at: idxURL, name: "files.index.jsonl")
    try writer.close()

    let unpacked = base.appendingPathComponent("unpacked")
    try BackupZipExtractor.extract(pkg, to: unpacked)
    let entries = try String(contentsOf: unpacked.appendingPathComponent("files.index.jsonl"), encoding: .utf8)
        .split(separator: "\n")
        .compactMap { try? JSONDecoder().decode(BackupFileIndexEntry.self, from: Data($0.utf8)) }
    out("\(label).paths", entries.map(\.path).sorted().joined(separator: ","))
    out("\(label).runMode", entries.first { $0.path == "skills/pdf-tools/scripts/run.sh" }?.mode ?? -1)

    // The device already has the skill's SKILL.md (importSkillFromSync writes
    // it just before the tree restore) and nothing else.
    let dstRoot = base.appendingPathComponent("dst/skills", isDirectory: true)
    try fm.createDirectory(at: dstRoot.appendingPathComponent("pdf-tools"), withIntermediateDirectories: true)
    try Data("body\n".utf8).write(to: dstRoot.appendingPathComponent("pdf-tools/SKILL.md"))
    var rejected = 0
    for e in entries where e.category == "skills" && e.skipped == nil {
        let parts = e.path.split(separator: "/", maxSplits: 2).map(String.init)
        guard parts.count >= 3, parts[0] == "skills" else { continue }
        let dest = dstRoot.appendingPathComponent(parts[1], isDirectory: true).appendingPathComponent(parts[2])
        guard BackupPath.isContained(dest, within: dstRoot) else { rejected += 1; continue }
        if e.isDirectory == true { try? fm.createDirectory(at: dest, withIntermediateDirectories: true); continue }
        guard let sha = e.sha256 else { continue }
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: dest)
        try fm.copyItem(at: unpacked.appendingPathComponent("blobs/\(sha.prefix(2))/\(sha)"), to: dest)
    }
    out("\(label).rejected", rejected)
    var intact = 0
    for (k, v) in skillFiles where (try? Data(contentsOf: dstRoot.appendingPathComponent("pdf-tools/\(k)"))) == v { intact += 1 }
    out("\(label).intact", "\(intact)/\(skillFiles.count)")
    var isDir: ObjCBool = false
    out("\(label).emptyDir", fm.fileExists(atPath: dstRoot.appendingPathComponent("pdf-tools/empty").path, isDirectory: &isDir) && isDir.boolValue)
}

let tmp = fm.temporaryDirectory.standardizedFileURL.path       // /var/folders/... on macOS
let unresolved = tmp.hasPrefix("/private/") ? String(tmp.dropFirst("/private".count)) : tmp
let id = "skillrt-\(getpid())"
let varBase = URL(fileURLWithPath: unresolved).appendingPathComponent("\(id)-var")
let privBase = URL(fileURLWithPath: "/private" + unresolved).appendingPathComponent("\(id)-priv")
defer { try? fm.removeItem(at: varBase); try? fm.removeItem(at: privBase) }
try roundTrip("var", base: varBase)
try roundTrip("priv", base: privBase)

// Containment: the forms agree, traversal and planted symlinks still refused.
let root = privBase.appendingPathComponent("dst/skills")
let rootVar = varBase.appendingPathComponent("dst/skills")
out("contain.privNew", BackupPath.isContained(root.appendingPathComponent("x/new/deep.txt"), within: root))
out("contain.crossForm", BackupPath.isContained(URL(fileURLWithPath: "/private" + rootVar.path).appendingPathComponent("a"), within: rootVar)
    && BackupPath.isContained(URL(fileURLWithPath: String(root.path.dropFirst("/private".count))).appendingPathComponent("a"), within: root))
out("contain.dotdot", BackupPath.isContained(root.appendingPathComponent("x/../../../evil"), within: root))
let outside = privBase.appendingPathComponent("outside")
try fm.createDirectory(at: outside, withIntermediateDirectories: true)
try fm.createSymbolicLink(at: root.appendingPathComponent("link"), withDestinationURL: outside)
out("contain.symlinkDir", BackupPath.isContained(root.appendingPathComponent("link/f.txt"), within: root))
try fm.createSymbolicLink(atPath: root.appendingPathComponent("dangling").path, withDestinationPath: outside.appendingPathComponent("nope.txt").path)
out("contain.danglingLeaf", BackupPath.isContained(root.appendingPathComponent("dangling"), within: root))
out("contain.impostor", BackupPath.isContained(URL(fileURLWithPath: root.path + "-evil/f"), within: root))

// Guest modes: a meta.db with fakefs' schema.
let dbURL = privBase.appendingPathComponent("meta.db")
var db: OpaquePointer?
sqlite3_open(dbURL.path, &db)
sqlite3_exec(db, "CREATE TABLE stats (inode INTEGER PRIMARY KEY, stat BLOB); CREATE TABLE paths (path BLOB UNIQUE, inode INTEGER);", nil, nil, nil)
func row(_ path: String, _ mode: UInt32) {
    var blob = [UInt8](repeating: 0x5A, count: 16)
    withUnsafeBytes(of: mode.littleEndian) { for i in 0..<4 { blob[i] = $0[i] } }
    var s: OpaquePointer?
    sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &s, nil)
    sqlite3_bind_blob(s, 1, blob, 16, unsafeBitCast(-1, to: sqlite3_destructor_type.self)); sqlite3_step(s); sqlite3_finalize(s)
    let p = Array(path.utf8)
    sqlite3_prepare_v2(db, "INSERT INTO paths (path, inode) VALUES (?, last_insert_rowid())", -1, &s, nil)
    sqlite3_bind_blob(s, 1, p, Int32(p.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)); sqlite3_step(s); sqlite3_finalize(s)
}
row("/var/minis/skills/a", 0o040755)
row("/var/minis/skills/a/SKILL.md", 0o100644)
row("/var/minis/skills/a/scripts", 0o040755)
row("/var/minis/skills/a/scripts/run.sh", 0o100755)
row("/var/minis/skills/ab/other.sh", 0o100700)
sqlite3_close(db)
let read = BackupGuestModes.read(metaDB: dbURL, linuxDir: "/var/minis/skills/a") ?? [:]
out("modes.read", read.sorted { $0.key < $1.key }.map { "\($0.key):\(String($0.value, radix: 8))" }.joined(separator: ","))
let all = BackupGuestModes.read(metaDB: dbURL, linuxDir: "/var/minis/skills") ?? [:]
out("modes.all", all.keys.sorted().joined(separator: ","))
out("modes.noDB", BackupGuestModes.read(metaDB: privBase.appendingPathComponent("none.db"), linuxDir: "/x") == nil)
// A restore registered everything 0644; put the recorded bits back.
let changed = BackupGuestModes.apply(metaDB: dbURL, modes: ["/var/minis/skills/a/SKILL.md": 0o755,
                                                            "/var/minis/skills/a/scripts": 0o700,
                                                            "/var/minis/skills/a/missing.sh": 0o755])
out("modes.applied", changed)
let after = BackupGuestModes.read(metaDB: dbURL, linuxDir: "/var/minis/skills/a") ?? [:]
out("modes.after", String(after["SKILL.md"] ?? -1, radix: 8))
sqlite3_open(dbURL.path, &db)
var s: OpaquePointer?
sqlite3_prepare_v2(db, "SELECT stat FROM stats JOIN paths ON paths.inode = stats.inode WHERE paths.path = CAST('/var/minis/skills/a/SKILL.md' AS BLOB)", -1, &s, nil)
var tailKept = false, typeKept = false
if sqlite3_step(s) == SQLITE_ROW, let raw = sqlite3_column_blob(s, 0) {
    let b = [UInt8](UnsafeRawBufferPointer(start: raw, count: Int(sqlite3_column_bytes(s, 0))))
    tailKept = b.count == 16 && b[4...].allSatisfy { $0 == 0x5A }
    typeKept = (UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24) == 0o100755
}
sqlite3_finalize(s); sqlite3_close(db)
out("modes.statKept", tailKept && typeKept)

// Old packages (no mode recorded): "#!" means executable.
let script = privBase.appendingPathComponent("s.sh"), text = privBase.appendingPathComponent("t.md")
try Data("#!/usr/bin/env python3\n".utf8).write(to: script)
try Data("# title\n".utf8).write(to: text)
out("shebang", "\(BackupGuestModes.shebangMode(of: script).map { String($0, radix: 8) } ?? "nil")/\(BackupGuestModes.shebangMode(of: text).map { String($0, radix: 8) } ?? "nil")")
// An index line from an old package (no "mode") still decodes.
let old = #"{"category":"skills","path":"skills/a/scripts/run.sh","sha256":"ab","size":3}"#
out("oldLine", (try? JSONDecoder().decode(BackupFileIndexEntry.self, from: Data(old.utf8))).map { $0.mode == nil && $0.path.hasSuffix("run.sh") } ?? false)
"""#

let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("skillrt_\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmpDir) }
try? stubs.write(to: tmpDir.appendingPathComponent("stubs.swift"), atomically: true, encoding: .utf8)
try? harness.write(to: tmpDir.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}
let shipped = ["BackupFileTreeExporter", "BackupBlobStore", "BackupFormat", "BackupZipWriter", "BackupZipExtractor"]
    .map { backup.appendingPathComponent("\($0).swift").path }
    // [FEAT-261105-15] BackupFormat's manifest carries the handoff block.
    + ["HandoffManifest", "HandoffContentHash", "HandoffCanonicalJSON"]
        .map { backup.deletingLastPathComponent().appendingPathComponent("Handoff/\($0).swift").path }
let bin = tmpDir.appendingPathComponent("rt").path
let (cs, co) = run("/usr/bin/env", ["swiftc", "-o", bin, tmpDir.appendingPathComponent("stubs.swift").path,
                                    tmpDir.appendingPathComponent("main.swift").path] + shipped)
guard cs == 0 else { print("❌ the shipped backup code did not compile with the stubs\n\(co)"); exit(1) }
let (status, output) = run(bin, [])
guard status == 0 else { print("❌ the round trip did not run\n\(output)"); exit(1) }
var r: [String: String] = [:]
for line in output.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}

let nested = ["skills/pdf-tools/assets/fonts/a.ttf", "skills/pdf-tools/assets/logo.png",
              "skills/pdf-tools/references/api.md", "skills/pdf-tools/scripts/lib/util.py",
              "skills/pdf-tools/scripts/run.sh", "skills/pdf-tools/scripts/README.md"]
for (form, label) in [("var", "root as /var/… (Library, Documents)"), ("priv", "root as /private/var/… (App Group)")] {
    print("\n▶️  round trip, \(label)")
    let paths = Set((r["\(form).paths"] ?? "").split(separator: ",").map(String.init))
    check("export keeps every nested path (no flattening)", nested.allSatisfy(paths.contains))
    check("export keeps empty and intermediate directories",
          paths.isSuperset(of: ["skills/pdf-tools/empty", "skills/pdf-tools/scripts/lib", "skills/pdf-tools/assets/fonts"]))
    check("the script's mode is recorded (0o755)", r["\(form).runMode"] == "493")
    check("restore rejects nothing", r["\(form).rejected"] == "0")
    check("every file comes back byte for byte, binaries included", r["\(form).intact"] == "8/8")
    check("the empty directory comes back", r["\(form).emptyDir"] == "true")
}

print("\n▶️  containment (BackupPath.isContained)")
check("a new nested file under a /private/var root is inside", r["contain.privNew"] == "true")
check("/var and /private/var forms of one place agree, both ways", r["contain.crossForm"] == "true")
check("../ traversal is still outside", r["contain.dotdot"] == "false")
check("a planted directory symlink to outside is still outside", r["contain.symlinkDir"] == "false")
check("a dangling leaf symlink pointing outside is outside", r["contain.danglingLeaf"] == "false")
check("root-evil impostor prefix is outside", r["contain.impostor"] == "false")

print("\n▶️  guest permission bits (BackupGuestModes, fakefs meta.db)")
check("read: regular files under the skill only, relative paths, perm bits",
      r["modes.read"] == "SKILL.md:644,scripts/run.sh:755")
check("read: the whole skills dir at once (what the exporter does) keys by <id>/<rel>",
      r["modes.all"] == "a/SKILL.md,a/scripts/run.sh,ab/other.sh")
check("read: no meta.db → nil (the exporter then uses the host file's bits)", r["modes.noDB"] == "true")
check("apply: only rows that exist and are regular files change", r["modes.applied"] == "1")
check("apply: the new bits are read back", r["modes.after"] == "755")
check("apply: the file type and the rest of the stat (owner etc.) are kept", r["modes.statKept"] == "true")
check("old package: #! → 0755, anything else unknown", r["shebang"] == "755/nil")
check("an index line without \"mode\" (older package) still decodes", r["oldLine"] == "true")

print("\n▶️  wiring")
let exporter = source("Agent/Backup/BackupExporter.swift")
let importer = source("Agent/Backup/BackupImporter+Categories.swift")
let tree = source("Agent/Backup/BackupFileTreeExporter.swift")
check("the tree walk strips any form of the root, not root.path alone",
      tree.contains("let rootForms = BackupPath.prefixForms(of: root)")
      && tree.contains("BackupPath.relative(url.path, toAnyOf: rootForms)")
      && !tree.contains("url.path.hasPrefix(root.path + \"/\")"))
check("the restore's containment check is BackupPath's", importer.contains("        BackupPath.isContained(url, within: root)\n"))
check("restoreFileTree still checks every destination",
      importer.contains("guard isContained(dest, within: containmentRootOverride ?? containmentRoot(for: category)) else {"))
check("skills export records modes: meta.db first, host bits without one",
      exporter.contains("let guestModes = BackupGuestModes.read(")
      && exporter.contains("linuxDir: AIChatViewModel.minisSkillsLinuxDir)")
      && exporter.contains("if let guestModes { return guestModes[\"\\(row.id)/\\(rel)\"] }")
      && exporter.contains("modeFor: { rel, url in"))
check("skills restore applies the recorded modes after registering the rows",
      importer.contains("let moded = BackupGuestModes.apply(")
      && importer.range(of: "registerFakefsMetadataRecursively(")!.lowerBound
         < importer.range(of: "let moded = BackupGuestModes.apply(")!.lowerBound)
check("…and falls back to #! only when the package recorded none",
      importer.contains("if mode == nil, let m = BackupGuestModes.shebangMode(of: host) {"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
