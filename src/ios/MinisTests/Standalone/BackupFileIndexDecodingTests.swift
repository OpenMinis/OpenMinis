#!/usr/bin/env swift
// [FIX-261030-04] An Android package's empty directories and empty files did
// not restore on iOS: Android leaves `size` out of files.index when it is 0
// (a Kotlin default is not encoded), the synthesized decoder required it, and
// `try?` dropped the line. Measured on device: four skills that held nothing
// else (tg-hub, weibo-hub, xiaohongshu-hub, twitter-x-hub) never came back,
// filesWritten 46 against 50 in the package, and the restore said success.
//
//   [1] decoding: absent size → 0, absent optionals → nil, the exact lines an
//       Android package carries; no path / no category / wrong type / not
//       JSON are refused with a reason and a line number, never dropped
//   [2] the wire form iOS writes is unchanged
//   [3] export → package → unpack → restore of an empty file, an empty
//       directory and a skill that holds only an empty file, and the same
//       restore from Android-style lines: every file and directory lands
//   [4] source guards: no `try?` decode of a file index line anywhere in the
//       app, the restore counts what it refuses and creates directories
//
// Compiles BackupFormat / BackupBlobStore / BackupFileTreeExporter /
// BackupZipWriter / BackupZipExtractor as shipped, with stubs for the rest.
// Run: swift BackupFileIndexDecodingTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) { print(ok ? "  ✅ \(label)" : "  ❌ \(label)"); if !ok { failures += 1 } }
let ios = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let backup = ios.appendingPathComponent("Agent/Backup")
func source(_ rel: String) -> String { (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? "" }
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.lowerBound..<r1.upperBound])
}

let stubs = """
import Foundation
struct AppLogger {
    let category: String
    func info(_ s: String) {}
    func debug(_ s: String) {}
    func warning(_ s: String) {}
    func error(_ s: String) {}
}
func AppLocalized(_ s: String) -> String { s }
enum BackupDelivery { static let backupsDirectoryName = "Backups" }
enum MountedFolderCoordinator { static func ensureDownloaded(_ u: URL) throws {} }
"""

let harness = #"""
import Foundation
var fails = 0
func CHECK(_ label: String, _ ok: Bool, _ detail: String = "") { print("  \(ok ? "✅" : "❌") \(label) \(ok ? "" : detail)"); if !ok { fails += 1 } }
let fm = FileManager.default
typealias E = BackupFileIndexEntry
func one(_ s: String) -> (E?, E.LineRejection?) {
    let r = E.decodeLines(Data(s.utf8))
    return (r.entries.first, r.rejected.first?.reason)
}

print("[1] decoding")
let empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
// Verbatim lines from the Android package restored on iPhone 11 (Pixel-4a-20261030-m657vscb9s3).
let androidDir = #"{"path":"skills/tg-hub/scripts","category":"skills","isDirectory":true}"#
let androidEmpty = #"{"path":"skills/tg-hub/tg_data.db","sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855","category":"skills"}"#
let androidFile = #"{"path":"skills/android-dev/scripts/doctor.sh","size":1598,"sha256":"ab","category":"skills"}"#
let (d, _) = one(androidDir)
CHECK("an Android directory line (no size, no sha256): decoded, size 0, a directory",
      d?.path == "skills/tg-hub/scripts" && d?.size == 0 && d?.isDirectory == true && d?.sha256 == nil && d?.category == "skills")
let (z, _) = one(androidEmpty)
CHECK("an Android empty file (no size): decoded, size 0, its sha256 kept", z?.size == 0 && z?.sha256 == empty && z?.isDirectory == nil)
let (f, _) = one(androidFile)
CHECK("an ordinary line: unchanged", f?.size == 1598 && f?.sha256 == "ab" && f?.mode == nil && f?.skipped == nil)
let (t, _) = one(#"{"path":"chats/s/x.bin","size":9,"category":"chats","skipped":"size"}"#)
CHECK("a tombstone: skipped kept, no sha256", t?.skipped == "size" && t?.sha256 == nil && t?.size == 9)
let (m, _) = one(#"{"path":"skills/a/run.sh","size":3,"sha256":"cd","category":"skills","mode":493}"#)
CHECK("iOS mode kept", m?.mode == 493)
let (u, _) = one(#"{"path":"skills/a/b","size":1,"sha256":"x","category":"skills","future":{"k":1}}"#)
CHECK("an unknown key is ignored", u?.path == "skills/a/b")
CHECK("no path: refused", one(#"{"size":1,"category":"skills"}"#).1 == .missingPath)
CHECK("an empty path: refused", one(#"{"path":"","category":"skills"}"#).1 == .missingPath)
CHECK("no category: refused", one(#"{"path":"skills/a/b"}"#).1 == .missingCategory)
CHECK("an empty category (Android / Windows default \"\"): refused", one(#"{"path":"skills/a/b","category":""}"#).1 == .missingCategory)
CHECK("a wrong type: refused", one(#"{"path":"skills/a/b","category":"skills","size":"big"}"#).1 == .wrongType
      && one(#"{"path":7,"category":"skills"}"#).1 == .wrongType)
CHECK("not JSON: refused", one("{nope").1 == .notJSON && one("[1,2]").1 == .notJSON)
let mixed = [androidDir, "", "{nope", androidEmpty, "  ", #"{"path":"x"}"#, androidFile, ""].joined(separator: "\n")
let r = E.decodeLines(Data(mixed.utf8))
CHECK("a mixed file: 3 read, 2 refused with their line numbers, blank lines ignored",
      r.entries.count == 3 && r.rejected.map(\.line) == [3, 6] && r.rejected.map(\.reason) == [.notJSON, .missingCategory],
      "\(r.rejected)")
CHECK("summary", E.summary(r.rejected.map(\.reason.rawValue)) == "not a JSON object: 1, no category: 1")

print("[2] wire form unchanged")
let enc = JSONEncoder(); enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
func wire(_ e: E) -> String { String(decoding: try! enc.encode(e), as: UTF8.self) }
CHECK("a file", wire(.file(path: "skills/a/b", size: 3, sha256: "cd", category: .skills, mode: 493))
      == #"{"category":"skills","mode":493,"path":"skills/a/b","sha256":"cd","size":3}"#)
CHECK("a directory", wire(.directory(path: "skills/a/d", category: .skills))
      == #"{"category":"skills","isDirectory":true,"path":"skills/a/d","size":0}"#)
CHECK("what iOS writes decodes back the same", one(wire(.file(path: "p/q", size: 0, sha256: empty, category: .skills))).0?.sha256 == empty)

print("[3] export → restore with empty files and directories")
/// The restore loop of restoreFileTree (lexical, containment, directories,
/// blobs); [4] checks the shipped function has the same shape.
func restore(_ entries: [E], blobs: URL, into dst: URL) -> (files: Int, dirs: Int, missing: Int) {
    var files = 0, dirs = 0, missing = 0
    for e in entries where e.category == "skills" && e.skipped == nil {
        guard case .success(let p) = BackupPath.lexical(e.path) else { continue }
        let parts = p.split(separator: "/", maxSplits: 2).map(String.init)
        guard parts.count >= 3, parts[0] == "skills" else { continue }
        let dest = dst.appendingPathComponent(parts[1], isDirectory: true).appendingPathComponent(parts[2])
        guard BackupPath.isContained(dest, within: dst) else { continue }
        if e.isDirectory == true {
            if (try? fm.createDirectory(at: dest, withIntermediateDirectories: true)) != nil { dirs += 1 }
            continue
        }
        guard let sha = e.sha256 else { missing += 1; continue }
        let blob = blobs.appendingPathComponent("blobs/\(sha.prefix(2))/\(sha)")
        guard fm.fileExists(atPath: blob.path) else { missing += 1; continue }
        try? fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: dest)
        if (try? fm.copyItem(at: blob, to: dest)) != nil { files += 1 }
    }
    return (files, dirs, missing)
}
func isDir(_ u: URL) -> Bool { var b: ObjCBool = false; return fm.fileExists(atPath: u.path, isDirectory: &b) && b.boolValue }
func size(_ u: URL) -> Int? { (try? fm.attributesOfItem(atPath: u.path)[.size] as? Int) ?? nil }

let base = fm.temporaryDirectory.appendingPathComponent("fidx-\(getpid())", isDirectory: true)
defer { try? fm.removeItem(at: base) }
let src = base.appendingPathComponent("src", isDirectory: true)
// tg-hub: an empty file and two empty directories, nothing else.
try! fm.createDirectory(at: src.appendingPathComponent("tg-hub/tg_media"), withIntermediateDirectories: true)
try! fm.createDirectory(at: src.appendingPathComponent("tg-hub/scripts"), withIntermediateDirectories: true)
try! Data().write(to: src.appendingPathComponent("tg-hub/tg_data.db"))
// weibo-hub: only an empty scripts/__init__.py.
try! fm.createDirectory(at: src.appendingPathComponent("weibo-hub/scripts"), withIntermediateDirectories: true)
try! Data().write(to: src.appendingPathComponent("weibo-hub/scripts/__init__.py"))
// demo: ordinary content next to an empty file and an empty directory.
try! fm.createDirectory(at: src.appendingPathComponent("demo/empty-dir"), withIntermediateDirectories: true)
try! Data("---\nname: demo\n---\n".utf8).write(to: src.appendingPathComponent("demo/SKILL.md"))
try! Data().write(to: src.appendingPathComponent("demo/empty.txt"))

let staging = base.appendingPathComponent("staging", isDirectory: true)
try! fm.createDirectory(at: staging, withIntermediateDirectories: true)
let pkg = base.appendingPathComponent("t.minisbak")
let writer = try! BackupZipWriter(url: pkg)
let store = BackupBlobStore(stagingRoot: staging, maxFileBytes: nil)
store.packageSink = writer
let idxURL = staging.appendingPathComponent("files.index.jsonl")
let idx = BackupFileIndexWriter(url: idxURL)
for skill in ["tg-hub", "weibo-hub", "demo"] {
    _ = try! BackupFileTreeExporter(blobStore: store, fileIndex: idx)
        .export(root: src.appendingPathComponent(skill), logicalPrefix: "skills/\(skill)", category: .skills)
}
idx.close()
_ = try! writer.addFile(at: idxURL, name: "files.index.jsonl")
try! writer.close()
let unpacked = base.appendingPathComponent("unpacked", isDirectory: true)
try! BackupZipExtractor.extract(pkg, to: unpacked)
let iosIndex = E.decodeLines(try! Data(contentsOf: unpacked.appendingPathComponent("files.index.jsonl")))
CHECK("iOS's own index: every line read", iosIndex.rejected.isEmpty && iosIndex.entries.count >= 8, "\(iosIndex.entries.map(\.path))")
let dstA = base.appendingPathComponent("dstA/skills", isDirectory: true)
try! fm.createDirectory(at: dstA, withIntermediateDirectories: true)
let ra = restore(iosIndex.entries, blobs: unpacked, into: dstA)
CHECK("iOS → iOS: 4 files, the empty ones included", ra.files == 4 && ra.missing == 0, "\(ra)")
CHECK("…tg-hub/tg_data.db exists, 0 bytes", size(dstA.appendingPathComponent("tg-hub/tg_data.db")) == 0)
CHECK("…tg-hub/tg_media and tg-hub/scripts are directories", isDir(dstA.appendingPathComponent("tg-hub/tg_media")) && isDir(dstA.appendingPathComponent("tg-hub/scripts")))
CHECK("…weibo-hub/scripts/__init__.py exists, 0 bytes", size(dstA.appendingPathComponent("weibo-hub/scripts/__init__.py")) == 0)
CHECK("…demo/empty.txt is 0 bytes, demo/empty-dir a directory, SKILL.md intact",
      size(dstA.appendingPathComponent("demo/empty.txt")) == 0 && isDir(dstA.appendingPathComponent("demo/empty-dir"))
      && (try? String(contentsOf: dstA.appendingPathComponent("demo/SKILL.md"), encoding: .utf8)) == "---\nname: demo\n---\n")

// The same tree as Android writes it: size left out wherever it is 0.
let androidLines = iosIndex.entries.map { e -> String in
    var o: [String: Any] = ["path": e.path, "category": e.category]
    if e.size != 0 { o["size"] = e.size }
    if let s = e.sha256 { o["sha256"] = s }
    if e.isDirectory == true { o["isDirectory"] = true }
    return String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self)
}
CHECK("the Android-style index really leaves size out", androidLines.filter { !$0.contains("\"size\"") }.count >= 6)
let androidIndex = E.decodeLines(Data(androidLines.joined(separator: "\n").utf8))
CHECK("Android-style index: every line read (was: every size-less line dropped)", androidIndex.rejected.isEmpty && androidIndex.entries.count == iosIndex.entries.count)
let dstB = base.appendingPathComponent("dstB/skills", isDirectory: true)
try! fm.createDirectory(at: dstB, withIntermediateDirectories: true)
let rb = restore(androidIndex.entries, blobs: unpacked, into: dstB)
CHECK("Android → iOS: same files and directories as iOS → iOS", rb.files == ra.files && rb.dirs == ra.dirs && rb.missing == 0, "\(rb) vs \(ra)")
CHECK("…tg-hub came back (empty file + both directories)",
      size(dstB.appendingPathComponent("tg-hub/tg_data.db")) == 0 && isDir(dstB.appendingPathComponent("tg-hub/tg_media")))
CHECK("…weibo-hub came back", size(dstB.appendingPathComponent("weibo-hub/scripts/__init__.py")) == 0)
exit(fails == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("fidx-build-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
try? stubs.write(to: tmp.appendingPathComponent("stubs.swift"), atomically: true, encoding: .utf8)
try? harness.write(to: tmp.appendingPathComponent("main.swift"), atomically: true, encoding: .utf8)
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let shipped = ["BackupFileTreeExporter", "BackupBlobStore", "BackupFormat", "BackupZipWriter", "BackupZipExtractor"]
    .map { backup.appendingPathComponent("\($0).swift").path }
    // [FEAT-261105-15] BackupFormat's manifest carries the handoff block.
    + ["HandoffManifest", "HandoffContentHash", "HandoffCanonicalJSON"]
        .map { backup.deletingLastPathComponent().appendingPathComponent("Handoff/\($0).swift").path }
let bin = tmp.appendingPathComponent("t").path
let (cc, ccOut) = run("/usr/bin/env", ["swiftc", "-o", bin, tmp.appendingPathComponent("stubs.swift").path,
                                        tmp.appendingPathComponent("main.swift").path] + shipped)
check("the shipped backup sources compile with the harness", cc == 0)
if cc != 0 { print(ccOut.split(separator: "\n").prefix(20).joined(separator: "\n")) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("decoding and round-trip checks all pass", status == 0 && !out.contains("❌"))
}

print("[4] source guards")
// Every Swift file of the app (not the tests): no index line may be decoded
// with try? again - that is how the lines vanished.
var offenders: [String] = []
if let e = FileManager.default.enumerator(at: ios, includingPropertiesForKeys: nil) {
    for case let u as URL in e where u.pathExtension == "swift" && !u.path.contains("/MinisTests/") {
        let s = (try? String(contentsOf: u, encoding: .utf8)) ?? ""
        for line in s.split(separator: "\n") where line.contains("try?") && line.contains("decode(BackupFileIndexEntry") {
            offenders.append("\(u.lastPathComponent): \(line.trimmingCharacters(in: .whitespaces))")
        }
    }
}
check("no `try? … decode(BackupFileIndexEntry…)` in the app\(offenders.isEmpty ? "" : ": \(offenders)")", offenders.isEmpty)
let format = source("Agent/Backup/BackupFormat.swift")
let decoding = between(format, "// BEGIN BackupFileIndexEntryDecoding", "// END BackupFileIndexEntryDecoding") ?? ""
check("the hand-written decoder: size defaults to 0, path and category are required",
      decoding.contains("size: try c.decodeIfPresent(Int64.self, forKey: .size) ?? 0")
      && decoding.contains("throw LineRejection.missingPath") && decoding.contains("throw LineRejection.missingCategory"))
check("it lives in an extension, so the memberwise initializer stays", decoding.contains("extension BackupFileIndexEntry {"))
let categories = source("Agent/Backup/BackupImporter+Categories.swift")
check("the restore reads the index with decodeLines and logs what it refuses",
      categories.contains("let result = BackupFileIndexEntry.decodeLines(data)")
      && categories.contains("logger.error(\"[Restore] files.index line \\(r.line) not used: \\(r.reason.rawValue)\")"))
let tree = between(categories, "func restoreFileTree(", "return (written, bytes, missingBlobs, rejected, directories)") ?? ""
check("directory entries are created as directories and counted, failures logged",
      tree.contains("if entry.isDirectory == true {") && tree.contains("try fm.createDirectory(at: dest, withIntermediateDirectories: true)")
      && tree.contains("directories += 1") && tree.contains("[Restore] directory not created"))
check("a file entry without sha256 is counted, not skipped silently",
      tree.contains("guard let sha = entry.sha256 else {") && tree.contains("missingBlobs += 1"))
let importer = source("Agent/Backup/BackupImporter.swift")
check("the report carries the refused lines",
      importer.contains("report.indexLinesRejected = indexRead.rejected.count")
      && importer.contains("var indexLinesRejected = 0") && importer.contains("var directoriesCreated = 0"))
check("the Restore Complete screen and debug RPC show them",
      source("Views/Settings/BackupRestoreView.swift").contains("line(s) of the backup's file list could not be read")
      && source("Debug/DebugRPCBackup.swift").contains("\"indexLinesRejected\": report.indexLinesRejected,")
      && source("Debug/DebugRPCBackup.swift").contains("\"directoriesCreated\": c.directoriesCreated,"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
