// [T-sync-sessionfile-state-gated] On-device check 2026-10-14 (iPhone 11,
// sync off): the end-of-run session file scan recorded 5 new files in
// session_file_sync_state although markDirty had dropped every row
// ("markDirty SKIP … reason=zoneEmpty(syncNotInitialized)"). Once sync came
// up, the changed-only scan would have treated them as already sent and never
// uploaded them. markDirty now reports whether it queued a row, and the scan
// records only those files.
//
// The SessionFileScan and SyncDirtyEnqueue blocks are cut out of
// ChatStore+SyncDirty.swift and run against a real temporary folder with a
// stand-in markDirty that follows the same skip rules.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift SessionFileStateGateTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool) {
    if ok { print("  ✅ \(label)") } else { print("  ❌ \(label)"); failures += 1 }
}

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}

let dirty = source("Agent/Chat/ChatStore+SyncDirty.swift")
guard let scanBlock = between(dirty, "// BEGIN SessionFileScan", "// END SessionFileScan"),
      let gateBlock = between(dirty, "// BEGIN SyncDirtyEnqueue", "// END SyncDirtyEnqueue") else {
    print("❌ SessionFileScan / SyncDirtyEnqueue block not found"); exit(1)
}

let harness = """
import Foundation
\(scanBlock)
\(gateBlock)
func out(_ k: String, _ v: Any) { print("R \\(k)=\\(v)") }
let fm = FileManager.default
// The device states the scan can meet.
struct Env { var syncEnabled: Bool; var engineStarted: Bool; var sessionFilesOn: Bool }
var env = Env(syncEnabled: true, engineStarted: true, sessionFilesOn: true)
var queue: [String] = []                       // dirty rows actually written
// Stand-in for ChatStore.markDirty: same skip rules, returns whether it queued.
func markDirty(_ id: String) -> Bool {
    let zone = (env.syncEnabled && env.engineStarted) ? "minis-shared" : ""
    if SyncDirtyEnqueue.skipReason(zoneName: zone, uploadAllowed: env.sessionFilesOn) != nil { return false }
    queue.append(id)
    return SyncDirtyEnqueue.enqueued(v1Written: false, v2Written: true)
}
// The changed-only scan exactly as scanAndMarkSessionFiles does it.
func scan(_ dir: URL, _ state: inout [String: SessionFileSignature]) -> (marked: Int, notQueued: Int) {
    let r = SessionFileScan.enumerate(sessionDir: dir, maxFileSize: 1 << 20, skipDirNames: [])
    let toMark = SessionFileScan.changed(r.files, previous: state)
    var enqueued: [SessionFileScan.File] = []
    for f in toMark where markDirty(f.relativePath) { enqueued.append(f) }
    for f in enqueued { state[f.relativePath] = f.signature }
    return (enqueued.count, toMark.count - enqueued.count)
}
func folder() -> URL {
    let dir = fm.temporaryDirectory.appendingPathComponent("sfgate_\\(UUID().uuidString)")
    for i in 1...5 {
        let url = dir.appendingPathComponent("workspace/c\\(i).txt")
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "line \\(i)".write(to: url, atomically: true, encoding: .utf8)
    }
    return dir
}
for (name, off) in [("flagOff", Env(syncEnabled: false, engineStarted: false, sessionFilesOn: true)),
                    ("zoneEmpty", Env(syncEnabled: true, engineStarted: false, sessionFilesOn: true)),
                    ("typeOff", Env(syncEnabled: true, engineStarted: true, sessionFilesOn: false))] {
    let dir = folder(); defer { try? fm.removeItem(at: dir) }
    var state: [String: SessionFileSignature] = [:]
    queue = []
    env = off
    let a = scan(dir, &state)
    out("\\(name).skipped", "\\(a.marked)/\\(a.notQueued)/\\(state.count)/\\(queue.count)")
    let a2 = scan(dir, &state)                         // still off: still nothing recorded
    out("\\(name).skippedAgain", "\\(a2.marked)/\\(a2.notQueued)/\\(state.count)")
    env = Env(syncEnabled: true, engineStarted: true, sessionFilesOn: true)
    let b = scan(dir, &state)
    out("\\(name).ready", "\\(b.marked)/\\(b.notQueued)/\\(state.count)/\\(queue.count)")
    let c = scan(dir, &state)
    out("\\(name).again", "\\(c.marked)/\\(c.notQueued)")
}
out("reason.none", SyncDirtyEnqueue.skipReason(zoneName: "z", uploadAllowed: true) == nil)
out("reason.zone", SyncDirtyEnqueue.skipReason(zoneName: "", uploadAllowed: false) == .syncNotInitialized)
out("reason.policy", SyncDirtyEnqueue.skipReason(zoneName: "z", uploadAllowed: false) == .uploadPolicyDisabled)
out("enq", "\\(SyncDirtyEnqueue.enqueued(v1Written: false, v2Written: false))/\\(SyncDirtyEnqueue.enqueued(v1Written: true, v2Written: false))/\\(SyncDirtyEnqueue.enqueued(v1Written: false, v2Written: true))")
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sfgate_h_\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let mainFile = tmp.appendingPathComponent("main.swift")
try? harness.write(to: mainFile, atomically: true, encoding: .utf8)
let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/env"); p.arguments = ["swift", mainFile.path]
let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
try? p.run()
let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
p.waitUntilExit()
guard p.terminationStatus == 0 else { print("❌ harness failed\n\(output)"); exit(1) }
var r: [String: String] = [:]
for line in output.split(separator: "\n") where line.hasPrefix("R ") {
    let kv = line.dropFirst(2).split(separator: "=", maxSplits: 1)
    if kv.count == 2 { r[String(kv[0])] = String(kv[1]) }
}

for (name, label) in [("flagOff", "sync off (v2 flag off, no zone)"),
                      ("zoneEmpty", "sync on, engine not started (zoneEmpty)"),
                      ("typeOff", "Session Files turned off")] {
    print("\n\(label)")
    check("scan while skipped: 0 queued, 5 not queued, state table empty",
          r["\(name).skipped"] == "0/5/0/0")
    check("a second skipped scan still records nothing", r["\(name).skippedAgain"] == "0/5/0")
    check("once sync is ready the next scan marks all 5 and records them",
          r["\(name).ready"] == "5/0/5/5")
    check("the scan after that marks 0", r["\(name).again"] == "0/0")
}

print("\nGate rules")
check("ready: no skip reason", r["reason.none"] == "true")
check("no zone wins over the policy (sync not initialized)", r["reason.zone"] == "true")
check("zone present, category off: uploadPolicyDisabled", r["reason.policy"] == "true")
check("queued when either the v1 or the v2 row was written", r["enq"] == "false/true/true")

print("\nWiring in ChatStore+SyncDirty.swift")
let md = between(dirty, "func markDirty(recordType: String, recordId: String, operation: String = \"upsert\", priority: Int = 0) -> Bool {", "/// Map a v1 record type name") ?? ""
check("markDirty returns Bool (@discardableResult) and false on both skip paths",
      dirty.contains("@discardableResult\n    func markDirty(recordType: String, recordId: String, operation: String = \"upsert\", priority: Int = 0) -> Bool {")
      && md.components(separatedBy: "return false").count == 3)
check("markDirty uses SyncDirtyEnqueue for the skip decision and the result",
      md.contains("SyncDirtyEnqueue.skipReason(zoneName: syncZoneName,")
      && md.contains("return SyncDirtyEnqueue.enqueued(v1Written: writeV1Row && stepRC == SQLITE_DONE,"))
let sc = between(dirty, "func scanAndMarkSessionFiles(sessionId: String, priority: Int = 0, onlyChanged: Bool = false) -> Int {", "private func loadSessionFileSyncState") ?? ""
check("the scan keeps only files markDirty queued and saves only those",
      sc.contains("guard markDirty(recordType: \"SessionFile\"") && sc.contains("enqueued.append(file)")
      && sc.contains("saveSessionFileSyncState(sessionId: sessionId, files: enqueued)")
      && !sc.contains("files: toMark"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
