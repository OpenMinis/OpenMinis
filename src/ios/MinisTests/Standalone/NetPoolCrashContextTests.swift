#!/usr/bin/env swift
// [FEAT-261030-03] What the crash context and the network breadcrumbs say
// about the LLM pool at a crash (the recurring BoringSSL teardown abort).
//
//   [1] the crash handler's ring of recent failures (CrashSignalHandler.m
//       NetPoolFailRing, compiled with clang and run): line format, oldest
//       first, only the last 8 kept, a slot caught mid-write marked torn
//   [2] NetTrail's task labels: task id, request / attempt, Reused or New,
//       uses @ age, session tag
//   [3] source guards: the handler writes the ring after the counters, the
//       trace tags its task and notes its failure, net.fail on a failed task,
//       net.* never coalesced, net.pool on new / retired sessions
//
// Run: swift NetPoolCrashContextTests.swift   (needs clang and swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool, _ detail: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
func between(_ s: String, _ a: String, _ b: String) -> String? {
    guard let r0 = s.range(of: a), let r1 = s.range(of: b, range: r0.upperBound..<s.endIndex) else { return nil }
    return String(s[r0.upperBound..<r1.lowerBound])
}
func run(_ exe: String, _ args: [String]) -> (Int32, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    do { try p.run() } catch { return (-1, "\(error)") }
    let d = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus, String(decoding: d, as: UTF8.self))
}
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("netpoolctx-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

let handler = source("Diagnostics/CrashSignalHandler.m")
let trail = source("Agent/Network/NetTrail.swift")
let pool = source("Agent/Network/LLMStreamingSessionPool.swift")
let crumbs = source("Diagnostics/CrashBreadcrumbs.m")

print("[1] the crash handler's ring of recent failures")
guard let ring = between(handler, "// BEGIN NetPoolFailRing", "// END NetPoolFailRing") else {
    print("❌ NetPoolFailRing block not found"); exit(1)
}
// The block uses the file's own async-signal-safe helpers; these are copies.
let cHarness = """
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
typedef bool BOOL;
static char *itoa_safe(unsigned long val, char *buf, size_t bufLen) {
    char *p = buf + bufLen - 1; *p = '\\0';
    if (val == 0) { *--p = '0'; return p; }
    while (val > 0 && p > buf) { *--p = '0' + (val % 10); val /= 10; }
    return p;
}
static void write_str(int fd, const char *s) { if (s) write(fd, s, strlen(s)); }
\(ring)
int main(int argc, char **argv) {
    int mode = argc > 1 ? argv[1][0] - '0' : 0;
    if (mode == 0) {            // nothing failed
        write_netpool_fails(1);
    } else if (mode == 1) {     // two failures
        minis_netpool_note_fail(0x0a3f, 1, "url-1005", true, 3, 63250, 19350, false, 0x1a2b3c);
        minis_netpool_note_fail(0x0a40, 2, "url-1001", false, 1, 0, 60000, true, 0x00beef);
        write_netpool_fails(1);
    } else if (mode == 2) {     // twelve: only the last 8, oldest first
        for (int i = 0; i < 12; i++)
            minis_netpool_note_fail((uint32_t)(0x100 + i), 1, "url-1005", true, i, 1000 * i, 5, false, 0xabcdef);
        write_netpool_fails(1);
    } else if (mode == 3) {     // a slot caught mid-write
        minis_netpool_note_fail(0x0001, 1, "url-1005", true, 2, 1500, 2500, false, 0x123456);
        atomic_fetch_add(&g_netFails[0].seq, 1);   // odd again: a writer is copying
        write_netpool_fails(1);
    } else if (mode == 4) {     // an error longer than the slot keeps
        minis_netpool_note_fail(0x0002, 1, "other-123456789012345", false, 1, 10, 20, false, 0x1);
        write_netpool_fails(1);
    }
    return 0;
}
"""
let cFile = dir.appendingPathComponent("ring.c")
let cExe = dir.appendingPathComponent("ring").path
try! cHarness.write(to: cFile, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["clang", "-std=c11", "-Wall", "-Werror", "-Wno-unused-function", "-o", cExe, cFile.path])
check("the shipped block compiles on its own, -Wall -Werror", cc == 0, ccOut)
if cc == 0 {
    let none = run(cExe, ["0"]).1
    check("nothing failed: a header line and nothing else", none == "[net-fail] n=0 shown=0\n", none)

    let two = run(cExe, ["1"]).1.split(separator: "\n").map(String.init)
    check("header counts both", two.first == "[net-fail] n=2 shown=2", "\(two)")
    let l1 = two.count > 1 ? two[1] : ""
    check("request, attempt, error, reuse, uses, age, total, pooled, session",
          l1.hasPrefix("[net-fail] time=") && l1.hasSuffix(
            " req=0a3f try=1 err=url-1005 sess=reuse uses=3 age=63.25 total=19.35 pooled=0 s=1a2b3c torn=0"), l1)
    let t = Int(l1.split(separator: " ").first { $0.hasPrefix("time=") }?.dropFirst(5) ?? "") ?? 0
    check("the time is the wall clock (seconds)", abs(t - Int(Date().timeIntervalSince1970)) < 60, "\(t)")
    check("a new session, an attempt 2, a session tag padded to 6 digits",
          two.count > 2 && two[2].hasSuffix(" req=0a40 try=2 err=url-1001 sess=new uses=1 age=0.00 total=60.00 pooled=1 s=00beef torn=0"),
          two.count > 2 ? two[2] : "")

    let twelve = run(cExe, ["2"]).1.split(separator: "\n").map(String.init)
    check("twelve failures: all counted, the last 8 shown", twelve.first == "[net-fail] n=12 shown=8" && twelve.count == 9, "\(twelve.first ?? "")")
    check("…oldest first: 0104 to 010b",
          twelve.count == 9 && twelve[1].contains(" req=0104 ") && twelve[8].contains(" req=010b ")
          && twelve[8].contains(" uses=11 age=11.00 "), twelve.last ?? "")

    let torn = run(cExe, ["3"]).1
    check("a slot caught mid-write is still written, marked torn=1", torn.contains(" req=0001 ") && torn.contains(" torn=1\n"), torn)

    let long = run(cExe, ["4"]).1
    check("a long error is cut to 15 bytes, never past the slot", long.contains(" err=other-123456789 sess=new "), long)
}

print("[2] NetTrail's task labels")
guard let summary = between(trail, "    // BEGIN taskSummary\n", "    // END taskSummary") else {
    print("❌ taskSummary block not found"); exit(1)
}
let swiftHarness = """
import Foundation
import Network
enum CrashBreadcrumbs {
    static func hash8(_ value: String) -> String { String(format: "%08x", value.utf8.count) }
}
enum NetTrail {
\(summary)
}
var fails = 0
func CHECK(_ label: String, _ ok: Bool, _ got: String) { print("  \\(ok ? "✅" : "❌") \\(label)\\(ok ? "" : " got: " + got)"); if !ok { fails += 1 } }
let tag = NetTrail.requestTag(id: "0a3f", attempt: 1, reused: true, uses: 3, age: 63.9, session: 0x1a2b3c)
CHECK("a pooled request: id/attempt, R uses@age (whole s), session", tag == "r0a3f/1 R3@63s s1a2b3c", tag)
let fresh = NetTrail.requestTag(id: "0a40", attempt: 2, reused: false, uses: 1, age: 0, session: 0xbeef)
CHECK("a new session, attempt 2, tag padded", fresh == "r0a40/2 N1@0s s00beef", fresh)
let odd = NetTrail.requestTag(id: "0001", attempt: 1, reused: true, uses: 2, age: .nan, session: 0xFF123456)
CHECK("a bad age reads 0, the tag keeps 24 bits", odd == "r0001/1 R2@0s s123456", odd)
CHECK("a task with a tag", NetTrail.taskLabel(id: 12, tag: tag) == "t12 r0a3f/1 R3@63s s1a2b3c", NetTrail.taskLabel(id: 12, tag: tag))
CHECK("a task without one (not an LLM stream)", NetTrail.taskLabel(id: 7, tag: nil) == "t7" && NetTrail.taskLabel(id: 7, tag: "") == "t7", "")
// The end line at its longest still fits the breadcrumb (128 bytes with seq, ms and kind).
let conn = NetTrail.connectionSummary(protocolName: "h2", proxy: true, reused: true, tls: 0x0304, remote: "198.18.0.7")
let failLine = "18446744073709551615 1793341730123 net.fail h:1a2b3c4d \\(NetTrail.taskLabel(id: 12345, tag: tag)) err=-1005 1234.5s \\(conn)"
CHECK("the longest net.fail line fits in 127 bytes", failLine.utf8.count <= 127, "\\(failLine.utf8.count): \\(failLine)")
exit(fails == 0 ? 0 : 1)
"""
let swiftFile = dir.appendingPathComponent("main.swift")
try! swiftHarness.write(to: swiftFile, atomically: true, encoding: .utf8)
let (sc, sOut) = run("/usr/bin/env", ["swift", swiftFile.path])
print(sOut, terminator: "")
check("NetTrail label checks", sc == 0)

print("[3] source guards")
check("the handler writes the ring after the counters, to the context fd",
      handler.contains("    write_netpool(fd);\n    write_netpool_fails(fd);\n}"))
check("the ring is read with plain loads and write() only (no malloc / stdio / ObjC in it)",
      !ring.contains("malloc") && !ring.contains("printf") && !ring.contains("NSString") && !ring.contains("@\""))
check("the trace tags its task for NetTrail",
      pool.contains("final class LLMRequestTrace: NSObject, URLSessionTaskDelegate, NetTrailTagged, @unchecked Sendable {")
      // [FIX-261031-03] No pool: every request is on a new session, used once.
      && pool.contains("NetTrail.requestTag(id: id, attempt: attempt, reused: false, uses: 1, age: 0,"))
// [FIX-261031-03] The ring keeps its record layout; the pool fields are
// fixed now (new session, used once, never pooled).
check("…and notes a failure in the ring (fixed pool fields: new, used once, not pooled)",
      pool.contains("minis_netpool_note_fail(UInt32(id, radix: 16) ?? 0, Int32(attempt), err, false, 1,")
      && pool.contains("0, Self.millis(elapsed), false, NetTrail.sessionTag(session))"))
check("NetTrail reads the tag when the task is created",
      trail.contains("let label = taskLabel(id: task.taskIdentifier, tag: (task.delegate as? NetTrailTagged)?.trailTag)"))
check("a failed task gets a net.fail line (not for -999)",
      trail.contains("if code != 0 && code != NSURLErrorCancelled {\n            CrashBreadcrumbs.record(\"net.fail\""))
check("net.* breadcrumbs are never coalesced", crumbs.contains("strncmp(k, \"net.\", 4) != 0"))
check("[FIX-261031-03] the pool and its net.pool breadcrumbs are gone (one session per stream: StreamPerRequestSessionTests)",
      !pool.contains("\"net.pool\"") && !pool.contains("final class LLMStreamingSessionPool"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
