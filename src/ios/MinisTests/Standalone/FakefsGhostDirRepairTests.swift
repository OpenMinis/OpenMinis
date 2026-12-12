#!/usr/bin/env swift
// [FIX-261027-06] FakefsGhostDirRepair (end of iSH/RootfsManager.swift): the
// one-off boot-time repair of host directories that fakefs meta.db has no
// `paths` row for. The type is cut out of RootfsManager.swift as shipped and
// compiled against a temp rootfs (data/ + meta.db with the fakefs schema).
//
//   [1] ghosts on several branches are registered with their whole subtree
//       (directories 40755, files 100644, root-owned); rows already there
//       (a file_write ghost's file) are kept; a file without a row in a
//       directory that has one is not touched; the state is written done
//   [2] no ghosts: nothing inserted, still marked done
//   [3] a multi-level ghost is one unit, registered parent first
//   [4] /var/minis (mounts, per-session binds), /proc, /sys, /dev and
//       symlinked directories are skipped
//   [5] once done, a later run does nothing (a new ghost stays)
//   [6] an SQLite error rolls back the current chunk only: in one chunk
//       nothing is left and no state written; in small chunks the earlier
//       ones stay, and the next run carries on and finishes
//   [7] the directory cap and the time budget are kept strictly (also for
//       the first work of a run, and inside a large directory): the run
//       stops at a chunk boundary, the cursor is saved, and later runs
//       finish; a large ghost subtree is completed over several boots; a
//       ghost root cut off part way still gets all its files next boot
//   [7c] a rootfs marked done by the directory-only version (state v1) is
//       checked again
//   [8] subtreeDone (the cursor order)
//   [9] source guards: installIfNeeded runs it before boot on an installed
//       rootfs only, never with the kernel up
//
// Run: swift FakefsGhostDirRepairTests.swift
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

let manager = (try? String(contentsOf: ios.appendingPathComponent("iSH/RootfsManager.swift"), encoding: .utf8)) ?? ""
guard let cut = manager.range(of: "// MARK: - [FIX-261027-06] Fakefs ghost directory repair") else {
    print("❌ FakefsGhostDirRepair not found in RootfsManager.swift"); exit(1)
}

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ghost-repair-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

let repairSource = tmp.appendingPathComponent("repair.swift")
try! ("import Foundation\nimport SQLite3\n\n" + String(manager[cut.lowerBound...])).write(to: repairSource, atomically: true, encoding: .utf8)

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

/// A rootfs whose `registered` directories (and the files in `files`) have
/// rows, and whose `ghosts` exist on the host only.
func makeRootfs(_ name: String, registered: [String], ghosts: [String], files: [String] = [],
                hostFiles: [String] = []) -> URL {
    let root = work.appendingPathComponent(name)
    try! fm.createDirectory(at: root.appendingPathComponent("data"), withIntermediateDirectories: true)
    exec(root, "create table stats (inode integer primary key, stat blob); create table paths (path blob primary key, inode integer references stats(inode));")
    for d in registered + ghosts {
        try! fm.createDirectory(at: root.appendingPathComponent("data" + d), withIntermediateDirectories: true)
    }
    for d in registered { addRow(root, d, mode: 0o040700) }
    for f in files {
        try! "x".write(to: root.appendingPathComponent("data" + f), atomically: true, encoding: .utf8)
        addRow(root, f, mode: 0o100644)
    }
    for f in hostFiles {  // on the host only, no row
        try! "x".write(to: root.appendingPathComponent("data" + f), atomically: true, encoding: .utf8)
    }
    return root
}

/// path -> "inode:mode(octal):uid"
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
        func u32(_ o: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | UInt32(stat[o + $1]) << (8 * UInt32($1)) } }
        result[path] = "\(sqlite3_column_int64(stmt, 1)):\(String(u32(0), radix: 8)):\(u32(4))"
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
func inode(_ r: [String: String], _ p: String) -> Int { r[p].map { Int($0.split(separator: ":")[0])! } ?? -1 }
func describe(_ o: FakefsGhostDirRepair.Outcome) -> String {
    switch o {
    case .alreadyDone: return "alreadyDone"
    case let .completed(r, i, v): return "completed r=\(r) i=\(i) v=\(v)"
    case let .paused(r, i, v, c): return "paused r=\(r) i=\(i) v=\(v) c=\(c)"
    case let .failed(m): return "failed \(m)"
    }
}
func state(_ root: URL) -> String {
    guard let s = FakefsGhostDirRepair(rootfs: root).loadState() else { return "none" }
    return "done=\(s.done) cursor=\(s.cursor ?? "nil")"
}

// [1] ghosts on several branches: a file_write ghost (its file has a row),
// a restore ghost (nothing has a row), plain ones; and a file without a row
// in a directory that has one.
let a = makeRootfs("a", registered: ["/root", "/usr", "/usr/lib", "/etc"],
                   ghosts: ["/root/mcp", "/usr/lib/py", "/etc/conf.d2", "/root/restored/deep"],
                   files: ["/root/mcp/echo_server.py", "/etc/hosts"],
                   hostFiles: ["/root/restored/notes.txt", "/root/restored/deep/x.txt", "/usr/lib/py/mod.py", "/etc/stray"])
let beforeA = rows(a)
out("A_RUN", describe(FakefsGhostDirRepair(rootfs: a).run()))
let afterA = rows(a)
let newA = Set(afterA.keys).subtracting(beforeA.keys).sorted()
out("A_NEW", newA.joined(separator: ","))
out("A_MODES", newA.map { mode(afterA, $0) + ":" + String(afterA[$0]!.split(separator: ":")[2]) }.joined(separator: ","))
out("A_KEPT", beforeA.allSatisfy { afterA[$0.key] == $0.value })
out("A_STATE", state(a))

// [2] no ghosts
let b = makeRootfs("b", registered: ["/root", "/etc"], ghosts: [], files: ["/etc/hosts"])
let beforeB = rows(b)
out("B_RUN", describe(FakefsGhostDirRepair(rootfs: b).run()))
out("B_SAME", rows(b) == beforeB)
out("B_STATE", state(b))

// [3] multi-level ghost
let c = makeRootfs("c", registered: ["/root"], ghosts: ["/root/g1/g2/g3"])
out("C_RUN", describe(FakefsGhostDirRepair(rootfs: c).run()))
let rc = rows(c)
out("C_ORDER", inode(rc, "/root/g1") < inode(rc, "/root/g1/g2") && inode(rc, "/root/g1/g2") < inode(rc, "/root/g1/g2/g3"))
out("C_MODES", ["/root/g1", "/root/g1/g2", "/root/g1/g2/g3"].map { mode(rc, $0) }.joined(separator: ","))

// [4] skipped trees and symlinks
let d = makeRootfs("d", registered: ["/root", "/var"],
                   ghosts: ["/var/minis/mounts/ext/sub", "/var/minis/workspace/x", "/proc/1", "/sys/k", "/dev/pts", "/var/lib"])
let outside = work.appendingPathComponent("outside/inner")
try! fm.createDirectory(at: outside, withIntermediateDirectories: true)
try! fm.createSymbolicLink(at: d.appendingPathComponent("data/root/link"), withDestinationURL: outside.deletingLastPathComponent())
out("D_RUN", describe(FakefsGhostDirRepair(rootfs: d).run()))
let rd = rows(d)
out("D_NEW", Set(rd.keys).subtracting(["/root", "/var"]).sorted().joined(separator: ","))

// [5] done means done
let e = makeRootfs("e", registered: ["/root"], ghosts: ["/root/first"])
_ = FakefsGhostDirRepair(rootfs: e).run()
try! fm.createDirectory(at: e.appendingPathComponent("data/root/later"), withIntermediateDirectories: true)
out("E_RUN", describe(FakefsGhostDirRepair(rootfs: e).run()))
out("E_LATER", rows(e)["/root/later"] == nil)

// [6] rollback on an SQLite error mid-run
let f = makeRootfs("f", registered: ["/root"], ghosts: ["/root/a1", "/root/b2", "/root/c3"])
exec(f, "create trigger boom before insert on paths when cast(new.path as text) = '/root/b2' begin select raise(abort, 'injected'); end;")
let beforeF = rows(f)
out("F_RUN1", describe(FakefsGhostDirRepair(rootfs: f).run()))
out("F_ROLLED_BACK", rows(f) == beforeF)
var orphanStats = 0
do {
    var db: OpaquePointer?
    sqlite3_open(f.appendingPathComponent("meta.db").path, &db)
    var s: OpaquePointer?
    sqlite3_prepare_v2(db, "select count(*) from stats where inode not in (select inode from paths)", -1, &s, nil)
    if sqlite3_step(s) == SQLITE_ROW { orphanStats = Int(sqlite3_column_int64(s, 0)) }
    sqlite3_finalize(s); sqlite3_close(db)
}
out("F_NO_ORPHAN_STATS", orphanStats == 0)
out("F_STATE1", state(f))
exec(f, "drop trigger boom;")
out("F_RUN2", describe(FakefsGhostDirRepair(rootfs: f).run()))
out("F_FIXED", ["/root/a1", "/root/b2", "/root/c3"].allSatisfy { rows(f)[$0] != nil })

// [6b] chunks of one row: the error loses only its own chunk
let f2 = makeRootfs("f2", registered: ["/root"], ghosts: ["/root/a1", "/root/b2", "/root/c3"], hostFiles: ["/root/a1/x"])
exec(f2, "create trigger boom before insert on paths when cast(new.path as text) = '/root/b2' begin select raise(abort, 'injected'); end;")
var small = FakefsGhostDirRepair(rootfs: f2)
small.chunkRows = 1
out("F2_RUN1", describe(small.run()))
out("F2_KEPT", rows(f2)["/root/a1"] != nil && rows(f2)["/root/a1/x"] != nil && rows(f2)["/root/b2"] == nil)
out("F2_ORPHANS", count(f2, "select count(*) from stats where inode not in (select inode from paths)"))
out("F2_STATE1", state(f2))
exec(f2, "drop trigger boom;")
out("F2_RUN2", describe(small.run()))
out("F2_FIXED", ["/root/a1", "/root/a1/x", "/root/b2", "/root/c3"].allSatisfy { rows(f2)[$0] != nil })

// [7a] directory cap 2, kept strictly: runs until done.
let ghostsG = ["/root/p/q", "/root/p/r", "/root/s", "/usr/t/u/v", "/usr/w"]
let g = makeRootfs("g", registered: ["/root", "/usr"], ghosts: ghostsG, hostFiles: ["/root/p/q/f.txt"])
let allG = ["/root/p", "/root/p/q", "/root/p/q/f.txt", "/root/p/r", "/root/s", "/usr/t", "/usr/t/u", "/usr/t/u/v", "/usr/w"]
var runsG: [String] = []
var overCap = false
for _ in 0..<20 {
    var repair = FakefsGhostDirRepair(rootfs: g)
    repair.maxDirectories = 2
    let o = repair.run()
    runsG.append(describe(o))
    if case let .paused(_, _, v, _) = o { overCap = overCap || v > 2; continue }
    if case let .completed(_, _, v) = o { overCap = overCap || v > 2 }
    break
}
out("G_RUNS", runsG.joined(separator: " | "))
out("G_FIRST_PAUSED", runsG.first?.hasPrefix("paused ") == true)
out("G_NEVER_OVER_CAP", !overCap)
out("G_PROGRESS", runsG.dropLast().allSatisfy { $0.hasPrefix("paused") } && runsG.count <= 8)
out("G_FINISHED", runsG.last?.hasPrefix("completed") == true && state(g) == "done=true cursor=nil")
out("G_ALL", allG.allSatisfy { rows(g)[$0] != nil })

// [7a'] a large ghost subtree (a restored project) over several boots: four
// levels, 40 files each, a 1 s tick per clock read and a 3 s budget.
var bigFiles: [String] = []
var bigDirs = ["/root/proj"]
for level in ["a", "b", "c"] { bigDirs.append(bigDirs.last! + "/" + level) }
for d in bigDirs { for i in 0..<40 { bigFiles.append("\(d)/f\(i).txt") } }
let big = makeRootfs("big", registered: ["/root"], ghosts: [bigDirs.last!], hostFiles: bigFiles)
var tick = Date(timeIntervalSince1970: 0)
var bigRuns: [String] = []
var bigStates: [String] = []
for _ in 0..<20 {
    var repair = FakefsGhostDirRepair(rootfs: big)
    repair.timeBudget = 3
    repair.chunkRows = 25
    repair.now = { tick = tick.addingTimeInterval(1); return tick }
    let o = repair.run()
    bigRuns.append(describe(o))
    bigStates.append(state(big))
    if case .paused = o { continue }
    break
}
out("BIG_RUNS", bigRuns.count)
out("BIG_LAST", bigRuns.last ?? "")
out("BIG_STATES", bigStates.dropLast().allSatisfy { $0.hasPrefix("done=false cursor=") })
out("BIG_ALL", (bigDirs + bigFiles).allSatisfy { rows(big)[$0] != nil })
out("BIG_TOTAL", count(big, "select count(*) from paths") - 1)

// [7a''] the ghost root itself cut off inside its file loop: next boot still
// registers its remaining files although the directory has a row by then.
let wide = makeRootfs("wide", registered: ["/root"], ghosts: ["/root/wide"], hostFiles: (0..<200).map { "/root/wide/f\($0)" })
var tickW = Date(timeIntervalSince1970: 0)
var cut = FakefsGhostDirRepair(rootfs: wide)
cut.timeBudget = 4
cut.chunkRows = 50
cut.now = { tickW = tickW.addingTimeInterval(1); return tickW }
out("W_RUN1", describe(cut.run()))
out("W_PART", count(wide, "select count(*) from paths where cast(path as text) like '/root/wide/%'"))
out("W_STATE1", "\(FakefsGhostDirRepair(rootfs: wide).loadState()?.ghostRoot ?? "nil")")
out("W_RUN2", describe(FakefsGhostDirRepair(rootfs: wide).run()))
out("W_ALL", count(wide, "select count(*) from paths where cast(path as text) like '/root/wide/%'"))

// [7b] time budget
let h = makeRootfs("h", registered: ["/root"], ghosts: ["/root/x1", "/root/x2", "/root/x3"])
var clock = Date(timeIntervalSince1970: 0)
var timed = FakefsGhostDirRepair(rootfs: h)
timed.timeBudget = 5
timed.now = { clock = clock.addingTimeInterval(2); return clock }
out("H_RUN1", describe(timed.run()))
out("H_STATE1", state(h))
out("H_RUN2", describe(FakefsGhostDirRepair(rootfs: h).run()))
out("H_ALL", ["/root/x1", "/root/x2", "/root/x3"].allSatisfy { rows(h)[$0] != nil })

// [7c] a v1 state (directory-only build) marked done is not trusted
let v1 = makeRootfs("v1", registered: ["/root"], ghosts: ["/root/old"], hostFiles: ["/root/old/f.txt"])
try! #"{"version":1,"done":true}"#.write(to: v1.appendingPathComponent(".ghost-dir-repair.json"), atomically: true, encoding: .utf8)
out("V1_RUN", describe(FakefsGhostDirRepair(rootfs: v1).run()))
out("V1_STATE", state(v1))

// [8] cursor order
func done(_ d: String, _ c: String) -> Bool {
    FakefsGhostDirRepair.subtreeDone(FakefsGhostDirRepair.components(d), cursor: FakefsGhostDirRepair.components(c))
}
out("ORDER", [done("/root/a", "/root/b"), !done("/root/c", "/root/b"), !done("/root", "/root/b"),
              !done("/root/b", "/root/b"), !done("/root/b/x", "/root/b"), done("/etc/z", "/root/a"),
              !done("/usr", "/root/a")].map { $0 ? "1" : "0" }.joined())
"""#.write(to: main, atomically: true, encoding: .utf8)

let bin = tmp.appendingPathComponent("t").path
let (cs, co) = run("/usr/bin/xcrun", ["swiftc", "-swift-version", "5", "-o", bin, repairSource.path, main.path])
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

print("▶️  1. ghosts on several branches")
check("completed: four ghosts, eight rows", r["A_RUN"]?.hasPrefix("completed r=4 i=8 ") == true)
check("the ghosts and everything under them got rows",
      r["A_NEW"] == "/etc/conf.d2,/root/mcp,/root/restored,/root/restored/deep,/root/restored/deep/x.txt,/root/restored/notes.txt,/usr/lib/py,/usr/lib/py/mod.py")
check("root-owned 0755 directories and 0644 files",
      r["A_MODES"] == "40755:0,40755:0,40755:0,40755:0,100644:0,100644:0,40755:0,100644:0")
check("existing rows untouched (the file_write ghost's file kept)", r["A_KEPT"] == "true")
check("a file without a row in a directory that has one is left alone", r["A_NEW"]?.contains("/etc/stray") == false)
check("state written done", r["A_STATE"] == "done=true cursor=nil")

print("▶️  2. no ghosts")
check("completed, nothing repaired", r["B_RUN"]?.hasPrefix("completed r=0 i=0 ") == true)
check("meta.db unchanged", r["B_SAME"] == "true")
check("still marked done", r["B_STATE"] == "done=true cursor=nil")

print("▶️  3. multi-level ghost")
check("one ghost, all three levels registered", r["C_RUN"]?.hasPrefix("completed r=1 i=3 ") == true && r["C_MODES"] == "40755,40755,40755")
check("parent registered before child", r["C_ORDER"] == "true")

print("▶️  4. skipped trees")
check("only /var/lib repaired; /var/minis, /proc, /sys, /dev and the symlink left alone", r["D_NEW"] == "/var/lib")

print("▶️  5. once done")
check("a later run does nothing", r["E_RUN"] == "alreadyDone" && r["E_LATER"] == "true")

print("▶️  6. rollback")
check("the injected error fails the run", r["F_RUN1"]?.hasPrefix("failed insert path /root/b2") == true)
check("in one chunk nothing from that run is left (not even /root/a1)", r["F_ROLLED_BACK"] == "true" && r["F_NO_ORPHAN_STATS"] == "true")
check("…and no state written", r["F_STATE1"] == "none")
check("the next run repairs all three", r["F_RUN2"]?.hasPrefix("completed r=3 i=3 ") == true && r["F_FIXED"] == "true")
check("in small chunks only the failing chunk is lost", r["F2_RUN1"]?.hasPrefix("failed insert path /root/b2") == true
      && r["F2_KEPT"] == "true" && r["F2_ORPHANS"] == "0")
check("…the state points at the last commit", r["F2_STATE1"]?.hasPrefix("done=false cursor=") == true)
check("…and the next run finishes the rest", r["F2_RUN2"]?.hasPrefix("completed r=2 ") == true && r["F2_FIXED"] == "true")

print("▶️  7. limits")
check("the directory cap pauses the first run", r["G_FIRST_PAUSED"] == "true")
check("no run looks at more directories than the cap", r["G_NEVER_OVER_CAP"] == "true")
check("every run makes progress until done", r["G_PROGRESS"] == "true")
check("later runs finish and mark done", r["G_FINISHED"] == "true")
check("every ghost and its contents registered", r["G_ALL"] == "true")
check("a large ghost subtree takes several boots", (Int(r["BIG_RUNS"] ?? "") ?? 0) >= 3 && r["BIG_STATES"] == "true")
check("…and in the end every directory and file is registered",
      r["BIG_LAST"]?.hasPrefix("completed") == true && r["BIG_ALL"] == "true" && r["BIG_TOTAL"] == "164")
check("the budget stops a run inside the ghost root's own files", r["W_RUN1"]?.hasPrefix("paused r=1 ") == true
      && (Int(r["W_PART"] ?? "") ?? 0) > 0 && (Int(r["W_PART"] ?? "") ?? 0) < 200 && r["W_STATE1"] == "/root/wide")
check("…and the next boot still registers the rest of them", r["W_RUN2"]?.hasPrefix("completed r=0 ") == true && r["W_ALL"] == "200")
check("the time budget pauses a run", r["H_RUN1"]?.hasPrefix("paused ") == true && r["H_STATE1"]?.hasPrefix("done=false cursor=/root") == true)
check("…and the next run finishes", r["H_RUN2"]?.hasPrefix("completed") == true && r["H_ALL"] == "true")

check("a rootfs marked done by the directory-only version is checked again",
      r["V1_RUN"]?.hasPrefix("completed r=1 i=2 ") == true && r["V1_STATE"] == "done=true cursor=nil")

print("▶️  8. cursor order")
check("earlier siblings done; later, ancestors, the cursor and its children not", r["ORDER"] == "1111111")

print("▶️  9. source guards")
let install = manager.components(separatedBy: "func installIfNeeded()").dropFirst().first?
    .components(separatedBy: "/// [FIX-261027-06] Register host directories").first ?? ""
let installedBranch = install.components(separatedBy: "guard !isInstalled else {").dropFirst().first?
    .components(separatedBy: "return").first ?? ""
check("an installed rootfs is repaired before installIfNeeded returns (callers boot right after)",
      installedBranch.contains("repairGhostDirectoriesBeforeBoot()"))
check("a fresh install is not checked in the same call", install.components(separatedBy: "repairGhostDirectoriesBeforeBoot()").count == 2)
let method = manager.components(separatedBy: "private func repairGhostDirectoriesBeforeBoot()").dropFirst().first ?? ""
check("never while the kernel is up", method.contains("guard !ISHKernel.shared.isBooted else { return }"))
check("shorter budget on the main thread", method.contains("repair.timeBudget = Thread.isMainThread ? 1.5 : 5"))
check("logs repaired count, rows and time", method.contains("[GhostDirRepair] done: repaired") && method.contains("rows with their contents") && method.contains("in \\(ms)ms"))
for caller in ["Agent/Chat/AIChatViewModel+Misc.swift", "Views/Rootfs/ISHTerminalView.swift", "../macos/Terminal/ISHTerminalSource.swift"] {
    let src = (try? String(contentsOf: ios.appendingPathComponent(caller), encoding: .utf8)) ?? ""
    let i = src.range(of: "installIfNeeded()"), b = src.range(of: ".boot(withRootPath:")
    check("\(caller.split(separator: "/").last!) installs before it boots", i != nil && b != nil && i!.lowerBound < b!.lowerBound)
}

print("")
print(failures == 0 ? "✅ ALL PASSED" : "❌ \(failures) FAILURE(S)\n\(out)")
exit(failures == 0 ? 0 : 1)
