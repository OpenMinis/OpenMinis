#!/usr/bin/env swift
// [FIX-261027-19] Before the kernel boots, RootfsManager.installIfNeeded()
// registers /var/minis and the directories the host made directly under it
// in fakefs meta.db (FakefsTreeRegistrar.registerMountPoints). Until now only
// ISHExecutionCoordinator.performMount registered /var/minis, and only when a
// chat session mounts: on a fresh data directory the Mac's Terminal window
// (not a chat's) saw `ls /var/minis` fail with ENOENT although
// data/var/minis/{attachments,offloads,workspace,skills,shared,mounts,...}
// were on the host; the ghost repair skips /var/minis on purpose.
//
// The harness compiles iSH/RootfsManager.swift as shipped with minimal stubs
// and calls the real installIfNeeded() on an installed temp rootfs.
//
//   [1] /var, /var/minis and every real directory directly under it get a
//       directory row; host symlinks (a bind mount in place) and anything
//       deeper (bound or routed per session) are left alone; an existing
//       row is kept exactly (no kind correction)
//   [1b] /var/minis/mounts missing on the host (the mount code makes it
//       after the boot): it is made first, so the same boot registers it
//   [2] a second boot changes nothing
//   [3] never while the kernel is up
//   [4] source guards: both install branches call it, after the buckets
//       are created
//
// Run: swift MinisBaseRegistrationTests.swift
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
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("minis-base-\(UUID().uuidString)")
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

// An installed rootfs as a fresh Mac data directory leaves it: the install's
// buckets and the mounts / mcp-servers directories on the host, /root in
// meta.db but no /var row; mcp-servers already registered by the guest (as
// a symlink row, to check it is kept as is); memory a host symlink, as a
// bind mount leaves it; a file inside workspace.
let docs = work.appendingPathComponent("Documents")
AppDirectories.documents = docs
let rm = RootfsManager.shared
let rootfs = rm.rootfsPath
let data = rootfs.appendingPathComponent("data")
for d in ["root", "var/minis/attachments", "var/minis/offloads", "var/minis/workspace", "var/minis/skills",
          "var/minis/shared", "var/minis/mounts", "var/minis/mcp-servers"] {
    try! fm.createDirectory(at: data.appendingPathComponent(d), withIntermediateDirectories: true)
}
try! "x".write(to: data.appendingPathComponent("var/minis/workspace/notes.txt"), atomically: true, encoding: .utf8)
let elsewhere = work.appendingPathComponent("persist/memory")
try! fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
try! fm.createSymbolicLink(at: data.appendingPathComponent("var/minis/memory"), withDestinationURL: elsewhere)
try! "aarch64".write(to: rootfs.appendingPathComponent(".arch"), atomically: true, encoding: .utf8)
exec(rootfs, "create table stats (inode integer primary key, stat blob); create table paths (path blob primary key, inode integer references stats(inode));")
addRow(rootfs, "/root", mode: 0o040700)
addRow(rootfs, "/var/minis/mcp-servers", mode: 0o120777)
let mcpRow = rows(rootfs)["/var/minis/mcp-servers"]

// [1]
do { try rm.installIfNeeded(); out("I1", "ok") } catch { out("I1", "threw \(error)") }
let r1a = rows(rootfs)
out("I1_DIRS", ["/var", "/var/minis", "/var/minis/attachments", "/var/minis/mounts", "/var/minis/offloads",
                "/var/minis/shared", "/var/minis/skills", "/var/minis/workspace"].map { r1a[$0].map { String($0.split(separator: ":")[1]) } ?? "-" }.joined(separator: ","))
out("I1_LEFT", r1a["/var/minis/memory"] == nil && r1a["/var/minis/workspace/notes.txt"] == nil)
out("I1_MCP_KEPT", r1a["/var/minis/mcp-servers"] == mcpRow)

// [1b] mounts not there yet: drop it (host and row), boot again
try! fm.removeItem(at: data.appendingPathComponent("var/minis/mounts"))
exec(rootfs, "delete from paths where cast(path as text) = '/var/minis/mounts'; delete from stats where inode not in (select inode from paths);")
do { try rm.installIfNeeded(); out("I1B", "ok") } catch { out("I1B", "threw \(error)") }
var isDirB: ObjCBool = false
out("I1B_HOST", fm.fileExists(atPath: data.appendingPathComponent("var/minis/mounts").path, isDirectory: &isDirB) && isDirB.boolValue)
out("I1B_ROW", rows(rootfs)["/var/minis/mounts"].map { String($0.split(separator: ":")[1]) } ?? "-")
let r1 = rows(rootfs)

// [2]
do { try rm.installIfNeeded(); out("I2", "ok") } catch { out("I2", "threw \(error)") }
out("I2_SAME", rows(rootfs) == r1)

// [3]
try! fm.createDirectory(at: data.appendingPathComponent("var/minis/browser"), withIntermediateDirectories: true)
ISHKernel.shared.isBooted = true
do { try rm.installIfNeeded(); out("I3", "ok") } catch { out("I3", "threw \(error)") }
out("I3_UNTOUCHED", rows(rootfs)["/var/minis/browser"] == nil)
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

print("▶️  1. first boot of an installed rootfs")
check("installIfNeeded succeeds", r["I1"] == "ok")
check("/var, /var/minis and each real directory under it are 0755 directories",
      r["I1_DIRS"] == "40755,40755,40755,40755,40755,40755,40755,40755")
check("a host symlink (bind mount) and the files under the buckets are left alone", r["I1_LEFT"] == "true")
check("an existing row is kept exactly (the guest's mcp-servers row)", r["I1_MCP_KEPT"] == "true")
// The ghost repair runs first and registers /var (a ghost; it skips
// /var/minis), so this step adds the other seven.
check("the ghost repair took /var; this step logs the other seven",
      logs.contains { $0.hasPrefix("info [GhostDirRepair] done: repaired 1 ") }
      && logs.contains("info [Rootfs] registered 7 /var/minis directories in meta.db"))

print("▶️  1b. /var/minis/mounts not made yet")
check("made on the host before registering", r["I1B"] == "ok" && r["I1B_HOST"] == "true")
check("…and registered in the same boot", r["I1B_ROW"] == "40755"
      && logs.contains("info [Rootfs] registered 1 /var/minis directories in meta.db"))

print("▶️  2. second boot")
check("nothing changes, nothing logged", r["I2"] == "ok" && r["I2_SAME"] == "true"
      && logs.filter { $0.contains("/var/minis directories") }.count == 2)

print("▶️  3. kernel up")
check("nothing is written while the kernel runs", r["I3"] == "ok" && r["I3_UNTOUCHED"] == "true")

print("▶️  4. source guards")
let src = (try? String(contentsOf: manager, encoding: .utf8)) ?? ""
let install = src.components(separatedBy: "func installIfNeeded()").dropFirst().first?
    .components(separatedBy: "/// [FIX-261027-06] Register host directories").first ?? ""
let installed = install.components(separatedBy: "guard !isInstalled else {").dropFirst().first?
    .components(separatedBy: "return").first ?? ""
check("the installed branch registers before returning", installed.contains("registerMinisBaseBeforeBoot()"))
let fresh = install.components(separatedBy: "let minisSubdirs").dropFirst().first ?? ""
check("the fresh install registers after creating the buckets, mounts among them",
      fresh.contains("registerMinisBaseBeforeBoot()") && install.contains("Self.minisMountsDataSubpath]"))
let method = src.components(separatedBy: "private func registerMinisBaseBeforeBoot()").dropFirst().first ?? ""
check("never while the kernel is up", method.contains("guard !ISHKernel.shared.isBooted else { return }"))

print("")
print(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILURE(S)\n\(out)")
exit(failures == 0 ? 0 : 1)
