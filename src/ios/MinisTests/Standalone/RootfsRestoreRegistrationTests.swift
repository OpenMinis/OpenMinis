#!/usr/bin/env swift
// [FIX-261027-08] RootfsManager.restoreUserData registers the restored /root
// tree in fakefs meta.db (FakefsTreeRegistrar). Before, the backup was copied
// onto the host only, so every restored directory and file was a ghost to the
// guest - and FakefsGhostDirRepair (FIX-261027-06) covers directories only
// and may already be marked done for that rootfs.
//
// The harness compiles iSH/RootfsManager.swift as shipped with minimal stubs
// (AppLogger, AppDirectories pointing at a temp Documents, ISHKernel) and
// calls the real restoreUserData on a temp rootfs (data/ + .arch + meta.db
// with the fakefs schema).
//
//   [1] restore after the ghost repair is done: every directory and regular
//       file gets a row (0755 / 0644, root), symlinks are left out, the
//       fresh rootfs's /root row keeps its mode, a row of the wrong kind is
//       corrected
//   [2] restoring again: nothing inserted, nothing changed
//   [3] an SQLite error mid-registration rolls everything back and
//       restoreUserData throws; a retry succeeds
//   [4] the registrar: a root whose ancestors have no row gets them parent
//       first; "/" is refused
//   [5] source guard: restoreUserData registers right after the copy
//
// Run: swift RootfsRestoreRegistrationTests.swift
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

let manager = ios.appendingPathComponent("iSH/RootfsManager.swift")
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rootfs-restore-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

let stubs = tmp.appendingPathComponent("stubs.swift")
try! """
import Foundation
struct AppLogger {
    init(category: String) {}
    func info(_ s: String) { print("LOG\\tinfo \\(s)") }
    func warning(_ s: String) { print("LOG\\twarning \\(s)") }
    func error(_ s: String) { print("LOG\\terror \\(s)") }
    func notice(_ s: String) {}
    func debug(_ s: String) {}
}
enum AppDirectories { static var documents = URL(fileURLWithPath: "/nonexistent") }
final class ISHKernel { static let shared = ISHKernel(); var isBooted = false }
""".write(to: stubs, atomically: true, encoding: .utf8)

let main = tmp.appendingPathComponent("main.swift")
try! #"""
import Foundation
import SQLite3

let work = URL(fileURLWithPath: CommandLine.arguments[1])
let fm = FileManager.default
func out(_ k: String, _ v: Any) { print("\(k)\t\(v)") }
let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

func exec(_ root: URL, _ sql: String) {
    var db: OpaquePointer?
    sqlite3_open(root.appendingPathComponent("meta.db").path, &db)
    sqlite3_exec(db, sql, nil, nil, nil)
    sqlite3_close(db)
}
func addRow(_ root: URL, _ linux: String, mode: UInt32) {
    var db: OpaquePointer?
    sqlite3_open(root.appendingPathComponent("meta.db").path, &db)
    defer { sqlite3_close(db) }
    var stat = [UInt8](repeating: 0, count: 16)
    withUnsafeBytes(of: mode.littleEndian) { for i in 0..<4 { stat[i] = $0[i] } }
    var s: OpaquePointer?
    sqlite3_prepare_v2(db, "insert into stats (stat) values (?)", -1, &s, nil)
    sqlite3_bind_blob(s, 1, stat, 16, transient); sqlite3_step(s); sqlite3_finalize(s)
    sqlite3_prepare_v2(db, "insert into paths (path, inode) values (?, last_insert_rowid())", -1, &s, nil)
    let p = Array(linux.utf8)
    sqlite3_bind_blob(s, 1, p, Int32(p.count), transient); sqlite3_step(s); sqlite3_finalize(s)
}
/// path -> "inode:mode(octal)"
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
        let stat = [UInt8](Data(bytes: sqlite3_column_blob(stmt, 2), count: Int(sqlite3_column_bytes(stmt, 2))))
        let mode = (0..<4).reduce(UInt32(0)) { $0 | UInt32(stat[$1]) << (8 * UInt32($1)) }
        result[path] = "\(sqlite3_column_int64(stmt, 1)):\(String(mode, radix: 8))"
    }
    return result
}
func count(_ root: URL, _ sql: String) -> Int {
    var db: OpaquePointer?
    sqlite3_open(root.appendingPathComponent("meta.db").path, &db)
    defer { sqlite3_close(db) }
    var s: OpaquePointer?
    sqlite3_prepare_v2(db, sql, -1, &s, nil)
    defer { sqlite3_finalize(s) }
    return sqlite3_step(s) == SQLITE_ROW ? Int(sqlite3_column_int64(s, 0)) : -1
}
func mode(_ r: [String: String], _ p: String) -> String { r[p].map { String($0.split(separator: ":")[1]) } ?? "-" }

// A fresh rootfs as installIfNeeded leaves it: /root (0700) and a stale
// /root/.cache directory row from the image; the ghost repair already done.
let docs = work.appendingPathComponent("Documents")
AppDirectories.documents = docs
let rm = RootfsManager.shared
let rootfs = rm.rootfsPath
try! fm.createDirectory(at: rootfs.appendingPathComponent("data/root/.cache"), withIntermediateDirectories: true)
try! "aarch64".write(to: rootfs.appendingPathComponent(".arch"), atomically: true, encoding: .utf8)
exec(rootfs, "create table stats (inode integer primary key, stat blob); create table paths (path blob primary key, inode integer references stats(inode));")
addRow(rootfs, "/root", mode: 0o040700)
addRow(rootfs, "/root/.cache", mode: 0o040755)
out("REPAIR", FakefsGhostDirRepair(rootfs: rootfs).run() == .completed(repaired: 0, inserted: 0, visited: 2))
out("REPAIR_DONE", FakefsGhostDirRepair(rootfs: rootfs).loadState()?.done == true)

// The backup reset(keepUserData:) made: a project tree, a file where the
// image had a directory, and a symlink.
let backup = work.appendingPathComponent("backup/root")
try! fm.createDirectory(at: backup.appendingPathComponent("proj/sub"), withIntermediateDirectories: true)
try! "print(1)".write(to: backup.appendingPathComponent("proj/a.py"), atomically: true, encoding: .utf8)
try! "b".write(to: backup.appendingPathComponent("proj/sub/b.txt"), atomically: true, encoding: .utf8)
try! "n".write(to: backup.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
try! "c".write(to: backup.appendingPathComponent(".cache"), atomically: true, encoding: .utf8)
try! fm.createSymbolicLink(atPath: backup.appendingPathComponent("link").path, withDestinationPath: "/etc")

// [1]
let rootInode = rows(rootfs)["/root"]
do { try rm.restoreUserData(from: backup); out("R1", "ok") } catch { out("R1", "threw \(error.localizedDescription)") }
let r1 = rows(rootfs)
out("R1_PATHS", r1.keys.sorted().joined(separator: ","))
out("R1_MODES", ["/root/proj", "/root/proj/sub", "/root/proj/a.py", "/root/proj/sub/b.txt", "/root/notes.txt", "/root/.cache"].map { mode(r1, $0) }.joined(separator: ","))
out("R1_ROOT_KEPT", r1["/root"] == rootInode)
out("R1_HOST", fm.fileExists(atPath: rootfs.appendingPathComponent("data/root/proj/sub/b.txt").path))
out("R1_ORPHANS", count(rootfs, "select count(*) from stats where inode not in (select inode from paths)"))

// [2]
do { try rm.restoreUserData(from: backup); out("R2", "ok") } catch { out("R2", "threw \(error)") }
out("R2_SAME", rows(rootfs) == r1)

// [3]
exec(rootfs, "delete from paths where cast(path as text) like '/root/%'; delete from stats where inode not in (select inode from paths);")
let beforeFail = rows(rootfs)
exec(rootfs, "create trigger boom before insert on paths when cast(new.path as text) = '/root/proj/sub' begin select raise(abort, 'injected'); end;")
do { try rm.restoreUserData(from: backup); out("R3", "ok") } catch { out("R3", "threw \(error.localizedDescription)") }
out("R3_ROLLED_BACK", rows(rootfs) == beforeFail)
out("R3_ORPHANS", count(rootfs, "select count(*) from stats where inode not in (select inode from paths)"))
exec(rootfs, "drop trigger boom;")
do { try rm.restoreUserData(from: backup); out("R3_RETRY", "ok") } catch { out("R3_RETRY", "threw \(error)") }
out("R3_RETRY_ROWS", rows(rootfs).keys.sorted() == r1.keys.sorted())

// [4]
let other = work.appendingPathComponent("other")
try! fm.createDirectory(at: other.appendingPathComponent("data/home/u/d"), withIntermediateDirectories: true)
try! "x".write(to: other.appendingPathComponent("data/home/u/d/f"), atomically: true, encoding: .utf8)
exec(other, "create table stats (inode integer primary key, stat blob); create table paths (path blob primary key, inode integer references stats(inode));")
out("R4", FakefsTreeRegistrar(rootfs: other).register(linuxRoot: "/home/u/") == .registered(inserted: 4, corrected: 0, kept: 0))
let r4 = rows(other)
func ino(_ p: String) -> Int { Int(r4[p]?.split(separator: ":")[0] ?? "") ?? -1 }
out("R4_ORDER", ino("/home") < ino("/home/u") && ino("/home/u") < ino("/home/u/d") && ino("/home/u/d") < ino("/home/u/d/f"))
if case .failed = FakefsTreeRegistrar(rootfs: other).register(linuxRoot: "/") { out("R4_SLASH", "refused") } else { out("R4_SLASH", "ran") }
"""#.write(to: main, atomically: true, encoding: .utf8)

let bin = tmp.appendingPathComponent("t").path
let (cs, co) = run("/usr/bin/xcrun", ["swiftc", "-swift-version", "5", "-o", bin, stubs.path, manager.path, main.path])
guard cs == 0 else { print("❌ compile failed:\n\(co)"); exit(1) }
let work = tmp.appendingPathComponent("work")
try! FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
let (rs, out) = run(bin, [work.path])
if rs != 0 { print("❌ harness exited \(rs):\n\(out)"); exit(1) }
var r: [String: String] = [:]
var logs: [String] = []
for line in out.split(separator: "\n") {
    let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2 else { continue }
    if parts[0] == "LOG" { logs.append(String(parts[1])) } else { r[String(parts[0])] = String(parts[1]) }
}

print("▶️  0. setup")
check("the ghost repair ran and is marked done before the restore", r["REPAIR"] == "true" && r["REPAIR_DONE"] == "true")

print("▶️  1. restore registers the tree")
check("restoreUserData succeeds", r["R1"] == "ok")
check("every restored directory and file has a row; the symlink has none",
      r["R1_PATHS"] == "/root,/root/.cache,/root/notes.txt,/root/proj,/root/proj/a.py,/root/proj/sub,/root/proj/sub/b.txt")
check("directories 0755, files 0644; the stale directory row now says file",
      r["R1_MODES"] == "40755,40755,100644,100644,100644,100644")
check("the image's /root row (0700) is kept", r["R1_ROOT_KEPT"] == "true")
check("the files are on the host", r["R1_HOST"] == "true")
check("no orphan stats rows", r["R1_ORPHANS"] == "0")
check("the counts are logged", logs.contains("info [Rootfs] restored /root registered in meta.db: inserted 5, corrected 1, kept 1"))

print("▶️  2. restoring again")
check("succeeds and changes nothing", r["R2"] == "ok" && r["R2_SAME"] == "true")
check("…all rows kept", logs.contains("info [Rootfs] restored /root registered in meta.db: inserted 0, corrected 0, kept 7"))

print("▶️  3. an SQLite error rolls back")
check("restoreUserData throws and says the files are not visible yet",
      r["R3"]?.hasPrefix("threw The files were restored but the Linux environment cannot see them yet: insert path /root/proj/sub") == true)
check("no row from that attempt is left", r["R3_ROLLED_BACK"] == "true" && r["R3_ORPHANS"] == "0")
check("the error is logged", logs.contains { $0.hasPrefix("error [Rootfs] restored /root could not be registered in meta.db (rolled back)") })
check("a retry registers everything", r["R3_RETRY"] == "ok" && r["R3_RETRY_ROWS"] == "true")

print("▶️  4. registrar")
check("missing ancestors registered too, parent first", r["R4"] == "true" && r["R4_ORDER"] == "true")
check("\"/\" is refused", r["R4_SLASH"] == "refused")

print("▶️  5. source guard")
let src = (try? String(contentsOf: manager, encoding: .utf8)) ?? ""
let restore = src.components(separatedBy: "func restoreUserData(from backupURL: URL) throws {").dropFirst().first?
    .components(separatedBy: "\n    }\n").first ?? ""
let copyAt = restore.range(of: "copyItem(at: backupURL, to: userDataPath)")
let registerAt = restore.range(of: "FakefsTreeRegistrar(rootfs: rootfsPath).register(linuxRoot: \"/root\")")
check("restoreUserData registers right after the copy", copyAt != nil && registerAt != nil && copyAt!.lowerBound < registerAt!.lowerBound)

print("")
print(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILURE(S)\n\(out)")
exit(failures == 0 ? 0 : 1)
