#!/usr/bin/env swift
// [FIX-261107-02] (INV-261107-01 RC1/RC2) Daily memory logs sync whatever their
// format, and merging never erases local text.
//
// RC1: a daily file without `<!-- ts -->` markers (plain markdown, or CRLF line
// ends) parsed to zero entries, the MemoryDailyV2 builder returned nil and
// SyncCore silently dropped the dirty row - the day never reached iCloud.
// RC2: the receiving merge rewrote the file from parsed entries only, erasing
// any local text outside a marker.
//
// Compiles the shipping MemoryDailyCodec block.
//
// Run: scripts/ios-unit-tests.sh --no-xctest --standalone 'MemoryDailyCodec*'
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let src = (try? String(contentsOf: iosRoot.appendingPathComponent("Agent/Sync/V2/ChatStoreSyncHydrators.swift"), encoding: .utf8)) ?? ""
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
guard let b = src.range(of: "// BEGIN MemoryDailyCodec\n"),
      let e = src.range(of: "// END MemoryDailyCodec", range: b.upperBound..<src.endIndex) else {
    print("❌ MemoryDailyCodec block not found"); exit(1)
}
let block = String(src[b.upperBound..<e.lowerBound])

let harness = #"""
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
typealias C = MemoryDailyCodec
typealias E = MemoryDailyCodec.Entry

print("▶️  1. parse (RC1)")
let tool = "<!-- 2026-11-06 10:00:00 -->\nUser prefers dark mode\n\n<!-- 2026-11-06 09:00:00 -->\nProject uses Swift\n"
check("memory_write format: 2 entries", C.parse(tool) == [E(timestamp: "2026-11-06 10:00:00", content: "User prefers dark mode"),
                                                       E(timestamp: "2026-11-06 09:00:00", content: "Project uses Swift")])
let plain = "# 2026-11-06\n\n- User prefers dark mode\n- Project uses Swift\n"
check("plain markdown: one preamble entry (was 0 → never pushed)",
      C.parse(plain) == [E(timestamp: "preamble", content: "# 2026-11-06\n\n- User prefers dark mode\n- Project uses Swift")])
let crlf = tool.replacingOccurrences(of: "\n", with: "\r\n")
check("CRLF memory_write file: same 2 entries (was 0)", C.parse(crlf) == C.parse(tool))
check("bare CR line ends too", C.parse(tool.replacingOccurrences(of: "\n", with: "\r")) == C.parse(tool))
let mixed = "# Notes\nintro line\n<!-- 2026-11-06 10:00:00 -->\nentry\n"
check("text before the first marker is kept as the preamble",
      C.parse(mixed) == [E(timestamp: "preamble", content: "# Notes\nintro line"), E(timestamp: "2026-11-06 10:00:00", content: "entry")])
check("whitespace-only file: no entries", C.parse(" \n\n\t\n").isEmpty)
check("empty markers: no entries", C.parse("<!-- 2026-11-06 10:00:00 -->\n\n").isEmpty)
check("marker with trailing spaces still a marker", C.parse("<!-- 2026-11-06 10:00:00 -->  \nx\n").first?.timestamp == "2026-11-06 10:00:00")

print("▶️  2. serialise round trip")
let rt = C.serialise(C.parse(mixed))
check("preamble at the top without a marker, then blocks", rt == "# Notes\nintro line\n\n<!-- 2026-11-06 10:00:00 -->\nentry\n")
check("round trip is stable", C.parse(rt) == C.parse(mixed) && C.serialise(C.parse(rt)) == rt)
check("plain file round-trips to the same text (no marker added)", C.serialise(C.parse(plain)) == "# 2026-11-06\n\n- User prefers dark mode\n- Project uses Swift\n")
check("an older peer's <!-- preamble --> block reads back as the preamble",
      C.parse("<!-- preamble -->\nhello\n") == [E(timestamp: "preamble", content: "hello")])

print("▶️  3. merge (RC2)")
let local = C.parse(mixed)
let remote = [E(timestamp: "2026-11-06 11:00:00", content: "from phone")]
let merged = C.merge(local: local, remote: remote)
check("remote entry added", merged.contains(E(timestamp: "2026-11-06 11:00:00", content: "from phone")))
check("local preamble survives the merge (was erased)", merged.contains(E(timestamp: "preamble", content: "# Notes\nintro line")))
let out = C.serialise(merged)
check("written file keeps the preamble on top", out.hasPrefix("# Notes\nintro line\n"))
check("plain local file + remote entry: plain text kept", C.serialise(C.merge(local: C.parse(plain), remote: remote)).hasPrefix("# 2026-11-06\n\n- User prefers dark mode"))
check("same entry again: nothing added", C.merge(local: merged, remote: remote).count == merged.count)
let other = [E(timestamp: "preamble", content: "the phone's own notes")]
let twice = C.merge(local: local, remote: other)
check("two different preambles: both kept, the remote under a hashed key",
      twice.count == local.count + 1 && twice.contains { $0.timestamp.hasPrefix("preamble#") && $0.content == "the phone's own notes" })
check("conflict variant merged again: no third copy", C.merge(local: twice, remote: other).count == twice.count)
check("stable hash is fixed (FNV-1a), not per launch", C.stableHash("abc") == 0xe71fa2190541574b)
let rtConflict = C.parse(C.serialise(twice))
check("conflict variants round-trip through the file", rtConflict.count == twice.count)
exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("memcodec-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! ("import Foundation\n" + block + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()
if p.terminationStatus != 0 { failures += 1 }

print("\n▶️  4. wiring")
check("builder and merge go through the codec",
      src.contains("MemoryDailyCodec.parse(text)") && src.contains("MemoryDailyCodec.serialise(entries)")
      && src.contains("let merged = MemoryDailyCodec.merge(local: localEntries, remote: remoteEntries)"))
check("no per-process hashValue suffix left", !src.contains("abs(e.content.hashValue)"))
// [FIX-261107-04] The builder pushes every day: no date window between its
// start and the codec parse (a 30-day check there dropped every older day).
if let bs = src.range(of: "private static func buildMemoryDaily(dateKey: String)"),
   let be = src.range(of: "let entries = parseMemoryEntries(from: text)", range: bs.upperBound..<src.endIndex) {
    let head = String(src[bs.upperBound..<be.lowerBound])
    check("buildMemoryDaily has no date cutoff (days older than 30 days produce a record)",
          !head.contains("byAdding") && !head.contains("cutoff") && !head.contains("value: -30"))
    check("…and logs why it returns nil", head.contains("file gone") && head.contains("file unreadable") && head.contains("file empty"))
} else {
    check("buildMemoryDaily found", false)
}
// [FIX-261107-02 part 4] RC5
check("daily records carry the push time as updatedAt", src.contains("SyncedMemoryDaily(id: dateKey, entriesJson: jsonStr, updatedAt: Date())"))
let transport = (try? String(contentsOf: iosRoot.appendingPathComponent("Agent/Sync/V2/ICloudSharedZoneTransport.swift"), encoding: .utf8)) ?? ""
check("memory types pull full history until anchored", transport.contains("\"SoulV2\", \"MemoryGlobalV2\", \"MemoryDailyV2\",\n    ]"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
