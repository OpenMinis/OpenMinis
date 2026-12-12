// [T-sync-sessionfile-changed-only] Field logs 2026-10-13/14: a scheduled chat
// re-marked its whole folder (1128 files, 28 MB) for iCloud at the end of
// every run, so every run re-uploaded all of it. The end-of-run scan now marks
// only files whose (size, mtime) moved since they were last marked.
//
// The SessionFileScan block is cut out of ChatStore+SyncDirty.swift and run
// against a real temporary directory.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift SessionFileScanChangedOnlyTests.swift`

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
let store = source("Agent/Chat/ChatStore.swift")
let schema = source("Agent/Chat/ChatStore+Schema.swift")
guard let block = between(dirty, "// BEGIN SessionFileScan", "// END SessionFileScan") else {
    print("❌ SessionFileScan block not found"); exit(1)
}

let harness = """
import Foundation
\(block)
func out(_ k: String, _ v: Any) { print("R \\(k)=\\(v)") }
let fm = FileManager.default
let dir = fm.temporaryDirectory.appendingPathComponent("sfscan_\\(UUID().uuidString)")
defer { try? fm.removeItem(at: dir) }
func write(_ rel: String, _ text: String) {
    let url = dir.appendingPathComponent(rel)
    try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try? text.write(to: url, atomically: true, encoding: .utf8)
}
for i in 0..<40 { write("offloads/tools/tool_\\(i).txt", "output \\(i)") }
for i in 0..<10 { write("attachments/shot_\\(i).png", String(repeating: "x", count: 100 + i)) }
write("workspace/notes.md", "hello")
write("workspace/node_modules/pkg/index.js", "junk")
write("workspace/.hidden", "hidden")
write("browser/big.bin", String(repeating: "y", count: 5000))
let skip: Set<String> = ["node_modules", ".git"]
var state: [String: SessionFileSignature] = [:]
func run(onlyChanged: Bool) -> [String] {
    let scan = SessionFileScan.enumerate(sessionDir: dir, maxFileSize: 4096, skipDirNames: skip)
    let marked = onlyChanged ? SessionFileScan.changed(scan.files, previous: state) : scan.files
    for f in marked { state[f.relativePath] = f.signature }
    out("oversize", scan.skippedOversize); out("junk", scan.skippedJunkDirs); out("seen", scan.files.count)
    return marked.map { $0.relativePath }.sorted()
}
// First run with no state: every file, exactly as before.
out("first", run(onlyChanged: true).count)
// Same folder again: nothing.
out("second", run(onlyChanged: true).count)
// Touch one file's content (same length, new mtime) and grow another.
Thread.sleep(forTimeInterval: 1.1)
write("offloads/tools/tool_7.txt", "OUTPUT 7")
write("attachments/shot_3.png", String(repeating: "x", count: 999))
out("third", run(onlyChanged: true).joined(separator: ","))
// A new file appears.
write("offloads/tools/tool_new.txt", "fresh")
out("fourth", run(onlyChanged: true).joined(separator: ","))
// Full mode (forced sync) still marks everything.
out("full", run(onlyChanged: false).count)
// A file whose mtime could not be read is always re-marked.
let unreadable = SessionFileScan.File(relativePath: "workspace/x", signature: SessionFileSignature(size: 1, mtime: 0))
out("zeroMtime", SessionFileScan.changed([unreadable], previous: ["workspace/x": SessionFileSignature(size: 1, mtime: 0)]).count)
"""
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sfscan_h_\(UUID().uuidString)")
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

print("1. Two scans of an unchanged folder")
check("first scan with no recorded state marks every eligible file (51), as before", r["first"] == "51")
check("hidden files, junk dirs and oversize files are still left out", r["junk"] == "1" && r["oversize"] == "1")
check("second scan of the same folder marks nothing", r["second"] == "0")

print("\n2. Only what changed")
check("rewriting one file and growing another marks exactly those two",
      r["third"] == "attachments/shot_3.png,offloads/tools/tool_7.txt")
check("a new file is marked on its own", r["fourth"] == "offloads/tools/tool_new.txt")
check("an unreadable mtime always counts as changed", r["zeroMtime"] == "1")

print("\n3. Full mode and wiring")
check("full mode (forced sync / migration) still marks everything", r["full"] == "52")
check("only the end-of-run flush asks for changed-only",
      store.contains("scanAndMarkSessionFiles(sessionId: sessionId, onlyChanged: true)")
      && dirty.components(separatedBy: "onlyChanged: true").count == 1)
check("the other callers keep the full default",
      dirty.contains("let fileCount = scanAndMarkSessionFiles(sessionId: sessionId, priority: priority)")
      && dirty.contains("scanAndMarkSessionFiles(sessionId: sessionId)\n")
      && dirty.contains("let fileCount = scanAndMarkSessionFiles(sessionId: sessionId, priority: 0)"))
// [T-sync-sessionfile-state-gated] Recorded only for files markDirty queued,
// which also covers Session Files turned off (see SessionFileStateGateTests).
check("state is not recorded while Session Files sync is turned off",
      dirty.contains("saveSessionFileSyncState(sessionId: sessionId, files: enqueued)")
      && dirty.contains("if !uploadAllowed { return .uploadPolicyDisabled }"))
check("the state table is created additively", schema.contains("CREATE TABLE IF NOT EXISTS session_file_sync_state"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
