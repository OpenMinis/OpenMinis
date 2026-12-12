#!/usr/bin/env swift
// [FIX-261027-05] file_write must register the whole parent chain in fakefs
// meta.db. FileToolIO.writeData creates a missing parent on the host even
// without create_dirs; when the parent has no `paths` row the guest sees a
// ghost directory (ls skips it, stat ENOENT, mkdir EEXIST, the file inside
// still reads).
//
// The harness compiles FileToolIO.swift as shipped plus the meta.db helpers
// cut out of AIChatViewModel+FileTools.swift (SQLITE_TRANSIENT through
// registerWrittenFileInMetaDB), against a temp rootfs (data/ + meta.db with
// the fakefs schema). Each case writes through FileToolIO.writeData and then
// registers the way executeFileWrite does.
//
//   [1] no create_dirs, several missing levels: every level gets a dir row
//   [2] create_dirs: the parent itself is registered too (it used to be
//       left out because the parent, not the file, was passed)
//   [3] parent already there: no new rows, existing inodes kept, idempotent
//   [4] parent on the host but missing from meta.db (a ghost from an older
//       build): repaired by the next write
//   [5] /var/minis/mounts paths: no parent rows (bound in, not fakefs)
//   [6] the pre-fix logic reproduces the ghost (before evidence)
//   [7] source guards: executeFileWrite registers unconditionally after the
//       write; no create_dirs gate left
//
// Run: swift FileWriteGhostDirTests.swift
import Foundation

let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: data, as: UTF8.self))
}

let tools = (try? String(contentsOf: ios.appendingPathComponent("Agent/Chat/AIChatViewModel+FileTools.swift"), encoding: .utf8)) ?? ""
let startMarker = "    private static let SQLITE_TRANSIENT"
let endMarker = "    /// Execute a file_read tool call"
guard let start = tools.range(of: startMarker), let end = tools.range(of: endMarker, range: start.upperBound..<tools.endIndex) else {
    print("❌ could not cut the meta.db helpers out of AIChatViewModel+FileTools.swift"); exit(1)
}
let helpers = String(tools[start.lowerBound..<end.lowerBound])

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("filewrite-ghost-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

let harness = tmp.appendingPathComponent("harness.swift")
try! """
import Foundation
import SQLite3

final class RootfsManager {
    static let shared = RootfsManager()
    var rootfsPath = URL(fileURLWithPath: "/nonexistent")
    var dataPath: URL { rootfsPath.appendingPathComponent("data") }
}

final class AIChatViewModel {
    static let minisMountsLinuxDir = "/var/minis/mounts"

\(helpers)
    /// The registration executeFileWrite did before FIX-261027-05.
    func legacyRegister(_ path: String, createDirs: Bool) {
        if createDirs {
            let parentLinux = (path as NSString).deletingLastPathComponent
            ensureParentDirsInMetaDB(for: parentLinux)
        }
        ensureFakefsMetadata(for: path, isDirectory: false)
    }
}
""".write(to: harness, atomically: true, encoding: .utf8)

let main = tmp.appendingPathComponent("main.swift")
try! #"""
import Foundation
import SQLite3

let work = URL(fileURLWithPath: CommandLine.arguments[1])
let fm = FileManager.default
func out(_ k: String, _ v: Any) { print("\(k)\t\(v)") }

/// A fresh rootfs: data/ with /root on the host, meta.db with the fakefs
/// schema and rows for /root and /var/minis/mounts, as a real rootfs has.
func makeRootfs(_ name: String) -> URL {
    let root = work.appendingPathComponent(name)
    try! fm.createDirectory(at: root.appendingPathComponent("data/root"), withIntermediateDirectories: true)
    try! fm.createDirectory(at: root.appendingPathComponent("data/var/minis/mounts"), withIntermediateDirectories: true)
    var db: OpaquePointer?
    sqlite3_open(root.appendingPathComponent("meta.db").path, &db)
    sqlite3_exec(db, "create table stats (inode integer primary key, stat blob); create table paths (path blob primary key, inode integer references stats(inode));", nil, nil, nil)
    sqlite3_close(db)
    RootfsManager.shared.rootfsPath = root
    let vm = AIChatViewModel()
    for d in ["/root", "/var", "/var/minis", "/var/minis/mounts"] { vm.ensureFakefsMetadata(for: d, isDirectory: true) }
    return root
}

/// path -> "inode:mode" for every row, mode in octal.
func rows(_ root: URL) -> [String: String] {
    var db: OpaquePointer?
    sqlite3_open(root.appendingPathComponent("meta.db").path, &db)
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    sqlite3_prepare_v2(db, "select paths.path, paths.inode, stats.stat from paths join stats on stats.inode = paths.inode", -1, &stmt, nil)
    defer { sqlite3_finalize(stmt) }
    var result: [String: String] = [:]
    while sqlite3_step(stmt) == SQLITE_ROW {
        let path = String(decoding: Data(bytes: sqlite3_column_blob(stmt, 0), count: Int(sqlite3_column_bytes(stmt, 0))), as: UTF8.self)
        let stat = Data(bytes: sqlite3_column_blob(stmt, 2), count: Int(sqlite3_column_bytes(stmt, 2)))
        let mode = stat.prefix(4).enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << (8 * UInt32($1.offset))) }
        result[path] = "\(sqlite3_column_int64(stmt, 1)):\(String(mode, radix: 8))"
    }
    return result
}

/// Write the way executeFileWrite does: FileToolIO.writeData, then register.
func write(_ root: URL, _ linux: String, createDirs: Bool, legacy: Bool = false) -> String {
    RootfsManager.shared.rootfsPath = root
    let host = root.appendingPathComponent("data" + linux)
    do {
        try FileToolIO.writeData(Data("y8\n".utf8), to: host, append: false, createDirs: createDirs,
                                 cancellation: FileToolIO.Cancellation())
    } catch { return "threw \(error)" }
    let vm = AIChatViewModel()
    if legacy { vm.legacyRegister(linux, createDirs: createDirs) } else { vm.registerWrittenFileInMetaDB(linux) }
    return "ok"
}

/// The directories on `linux`'s parent chain that exist on the host but have
/// no meta.db row: what the guest shows as ghosts.
func ghosts(_ root: URL, _ linux: String) -> [String] {
    let r = rows(root)
    var dirs: [String] = []
    var cur = (linux as NSString).deletingLastPathComponent
    while cur != "/" && !cur.isEmpty { dirs.append(cur); cur = (cur as NSString).deletingLastPathComponent }
    return dirs.reversed().filter { fm.fileExists(atPath: root.appendingPathComponent("data" + $0).path) && r[$0] == nil }
}

func describe(_ r: [String: String], _ keys: [String]) -> String {
    keys.map { "\($0)=\(r[$0].map { String($0.split(separator: ":")[1]) } ?? "-")" }.joined(separator: ",")
}

// [1] no create_dirs, three missing levels
let a = makeRootfs("a")
let rootInodeA = rows(a)["/root"] ?? ""
out("A_WRITE", write(a, "/root/y8a/b/c.txt", createDirs: false))
out("A_ROWS", describe(rows(a), ["/root/y8a", "/root/y8a/b", "/root/y8a/b/c.txt"]))
out("A_GHOSTS", ghosts(a, "/root/y8a/b/c.txt").joined(separator: ","))
out("A_ROOT_KEPT", rows(a)["/root"] == rootInodeA)

// [2] create_dirs
let b = makeRootfs("b")
out("B_WRITE", write(b, "/root/y8b/b/c.txt", createDirs: true))
out("B_ROWS", describe(rows(b), ["/root/y8b", "/root/y8b/b", "/root/y8b/b/c.txt"]))
out("B_GHOSTS", ghosts(b, "/root/y8b/b/c.txt").joined(separator: ","))

// [3] parent already there (both sides); then the same write again
let c = makeRootfs("c")
_ = write(c, "/root/y8c/first.txt", createDirs: false)
let beforeC = rows(c)
out("C_WRITE", write(c, "/root/y8c/second.txt", createDirs: false))
let afterC = rows(c)
out("C_NEW_ROWS", Set(afterC.keys).subtracting(beforeC.keys).sorted().joined(separator: ","))
out("C_PARENT_KEPT", afterC["/root/y8c"] == beforeC["/root/y8c"])
_ = write(c, "/root/y8c/second.txt", createDirs: false)
out("C_IDEMPOTENT", rows(c) == afterC)

// [4] a ghost left by an older build is repaired by the next write there
let d = makeRootfs("d")
_ = write(d, "/root/y8d/b/old.txt", createDirs: false, legacy: true)
out("D_GHOSTS_BEFORE", ghosts(d, "/root/y8d/b/old.txt").joined(separator: ","))
out("D_WRITE", write(d, "/root/y8d/b/new.txt", createDirs: false))
out("D_GHOSTS_AFTER", ghosts(d, "/root/y8d/b/old.txt").joined(separator: ","))

// [5] mounted folder path: file row as before, no parent rows
let e = makeRootfs("e")
let beforeE = Set(rows(e).keys)
out("E_WRITE", write(e, "/var/minis/mounts/ext/sub/x.txt", createDirs: false))
out("E_NEW_ROWS", Set(rows(e).keys).subtracting(beforeE).sorted().joined(separator: ","))

// [6] the pre-fix logic, both create_dirs values
let f = makeRootfs("f")
_ = write(f, "/root/y8f/b/c.txt", createDirs: false, legacy: true)
out("F_LEGACY_NO_CREATE", ghosts(f, "/root/y8f/b/c.txt").joined(separator: ","))
_ = write(f, "/root/y8g/b/c.txt", createDirs: true, legacy: true)
out("F_LEGACY_CREATE", ghosts(f, "/root/y8g/b/c.txt").joined(separator: ","))
"""#.write(to: main, atomically: true, encoding: .utf8)

let bin = tmp.appendingPathComponent("t").path
let (cs, co) = run("/usr/bin/xcrun", ["swiftc", "-swift-version", "5", "-o", bin,
                                      ios.appendingPathComponent("Agent/Chat/FileToolIO.swift").path, harness.path, main.path])
guard cs == 0 else { print("❌ compile failed:\n\(co)"); exit(1) }
let work = tmp.appendingPathComponent("work")
try! FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
let (rs, out) = run(bin, [work.path])
if rs != 0 { print("❌ harness exited \(rs):\n\(out)"); exit(1) }
var r: [String: String] = [:]
for line in out.split(separator: "\n") {
    let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
    if parts.count == 2 { r[String(parts[0])] = String(parts[1]) }
}

print("▶️  1. no create_dirs, several missing levels")
check("written", r["A_WRITE"] == "ok")
check("every level is a directory row, the file a regular one",
      r["A_ROWS"] == "/root/y8a=40755,/root/y8a/b=40755,/root/y8a/b/c.txt=100644")
check("no ghost directory left", r["A_GHOSTS"] == "")
check("the existing /root row is untouched", r["A_ROOT_KEPT"] == "true")

print("▶️  2. create_dirs")
check("written", r["B_WRITE"] == "ok")
check("the parent itself is registered too",
      r["B_ROWS"] == "/root/y8b=40755,/root/y8b/b=40755,/root/y8b/b/c.txt=100644")
check("no ghost directory left", r["B_GHOSTS"] == "")

print("▶️  3. parent already there")
check("written", r["C_WRITE"] == "ok")
check("only the new file gets a row", r["C_NEW_ROWS"] == "/root/y8c/second.txt")
check("the parent keeps its inode", r["C_PARENT_KEPT"] == "true")
check("writing the same file again changes nothing", r["C_IDEMPOTENT"] == "true")

print("▶️  4. a ghost from an older build")
check("the old logic left ghosts", r["D_GHOSTS_BEFORE"] == "/root/y8d,/root/y8d/b")
check("the next write in that directory repairs them", r["D_WRITE"] == "ok" && r["D_GHOSTS_AFTER"] == "")

print("▶️  5. mounted folder")
check("written", r["E_WRITE"] == "ok")
check("only the file row, no parent rows", r["E_NEW_ROWS"] == "/var/minis/mounts/ext/sub/x.txt")

print("▶️  6. the pre-fix logic (before evidence)")
check("without create_dirs every new level was a ghost", r["F_LEGACY_NO_CREATE"] == "/root/y8f,/root/y8f/b")
check("with create_dirs the parent itself was a ghost", r["F_LEGACY_CREATE"] == "/root/y8g/b")

print("▶️  7. source guards")
let writeFn = tools.components(separatedBy: "func executeFileWrite").dropFirst().first?
    .components(separatedBy: "func executeFileEdit").first ?? ""
let writeCode = writeFn.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
let writeAt = writeCode.range(of: "FileToolIO.writeData(")
let registerAt = writeCode.range(of: "registerWrittenFileInMetaDB(path)")
check("executeFileWrite registers after FileToolIO.writeData",
      writeAt != nil && registerAt != nil && writeAt!.lowerBound < registerAt!.lowerBound)
check("no create_dirs gate on the meta.db registration", !writeCode.contains("if createDirs {"))
check("no separate meta.db calls left in executeFileWrite",
      !writeCode.contains("ensureParentDirsInMetaDB(") && !writeCode.contains("ensureFakefsMetadata("))

print("")
print(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILURE(S)\n\(out)")
exit(failures == 0 ? 0 : 1)
