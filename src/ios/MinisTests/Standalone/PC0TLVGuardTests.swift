#!/usr/bin/env swift
// [FIX-261107-06] A crash on a thread whose TLV descriptors were wiped is
// reported at its REAL fault, not as "PC 0 / NO_CRASH_STACK".
//
// INV-261107-03: jit_crash_handler (installed on top of the app's handler)
// read the thread-local `in_jit` on a non-main thread; the descriptor's thunk
// had been zeroed, the read jumped to 0x0 inside the handler, and the kernel
// ended the app there, hiding the SIGSEGV in UnsafeContinuation.resume.
//
//   [1] end to end, macOS: the real CrashSignalHandler.m in a program with a
//       handler on top shaped like jit_crash_handler (TLV guard first, then a
//       thread-local read). Every TLV thunk of the program is zeroed on a
//       background thread, then it writes to 0x18.
//       - guarded: dies by SIGSEGV with the system report at 0x18 (the real
//         fault), the context records tlv_zero, via=ish-tlv-damaged, the
//         real pc in __TEXT, and the skipped iSH probes
//       - control (no guard, the old order): dies at 0x0 - proves the test
//         tells the two apart
//   [2] source guards: jit_crash_handler checks minis_tlv_state() before its
//       first thread-local read, records directly, and the forward path no
//       longer depends on g_prev_crash_actions
//
// Writes go to a temp home; the crash reports this test causes are deleted.
// Run: swift PC0TLVGuardTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "  ✅ \(label)" : "  ❌ \(label) \(detail)")
    if !ok { failures += 1 }
}
let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String { (try? String(contentsOf: ios.appendingPathComponent(rel), encoding: .utf8)) ?? "" }
/// Runs a program; one that is still alive after `limit` seconds is killed
/// (`timedOut`).
var timedOut = false
func run(_ exe: String, _ args: [String], env: [String: String]? = nil, limit: TimeInterval = 120) -> (Int32, Process.TerminationReason, String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = args
    if let env { p.environment = env }
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("tlvguard-out-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: out.path, contents: nil)
    let fh = try! FileHandle(forWritingTo: out); p.standardOutput = fh; p.standardError = fh
    do { try p.run() } catch { return (-1, .exit, "\(error)") }
    let deadline = Date().addingTimeInterval(limit)
    timedOut = false
    while p.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
    if p.isRunning { timedOut = true; kill(p.processIdentifier, SIGKILL) }
    p.waitUntilExit(); try? fh.close()
    let text = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
    try? FileManager.default.removeItem(at: out)
    return (p.terminationStatus, p.terminationReason, text)
}
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("tlvguard-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let home = tmp.appendingPathComponent("home")
try! FileManager.default.createDirectory(at: home.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
let macSupport = home.appendingPathComponent("Library/Application Support/com.openminis.mac/Library/Application Support")

print("[1] end to end: a fault on a thread with wiped TLV descriptors")
let harness = tmp.appendingPathComponent("main.m")
try! #"""
#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <pthread.h>
#import <signal.h>
#import <string.h>
#import "CrashSignalHandler.h"
#import "CrashSignalPolicy.h"

__thread int in_jit_like = 0;
static int guarded = 1;

/// Shaped like jit_crash_handler: the guard (when on), then a thread-local read.
static void on_top(int sig, siginfo_t *info, void *ctx) {
    if (guarded && minis_tlv_state() == 0) {
        minis_crash_signal_record(sig, info, ctx, "ish-tlv-damaged");
        minis_signal_finish(sig, info, ctx);
        return;
    }
    if (in_jit_like) { _exit(3); }   // would be the JIT recovery
    minis_crash_signal_record(sig, info, ctx, "ish-chained");
    minis_signal_finish(sig, info, ctx);
}
static void wipe_tlv_thunks(void) {
    unsigned long size = 0;
    uintptr_t *d = (uintptr_t *)getsectiondata((const struct mach_header_64 *)_dyld_get_image_header(0),
                                                "__DATA", "__thread_vars", &size);
    for (unsigned long i = 0; d && i < size / 24; i++) d[i * 3] = 0;
}
__attribute__((noinline)) static void fault_here(void) {
    volatile int *p = (int *)0x18; *p = 7;
}
static void *worker(void *arg) {
    (void)arg;
    in_jit_like = 0;            // the thread-local is set up before the wipe
    wipe_tlv_thunks();
    fault_here();
    return NULL;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        guarded = strcmp(argv[1], "guarded") == 0;
        [CrashSignalHandler install];
        struct sigaction sa; memset(&sa, 0, sizeof(sa));
        sa.sa_sigaction = on_top; sa.sa_flags = SA_SIGINFO; sigemptyset(&sa.sa_mask);
        sigaction(SIGSEGV, &sa, NULL); sigaction(SIGBUS, &sa, NULL);
        pthread_t t; pthread_create(&t, NULL, worker, NULL);
        pthread_join(t, NULL);
        printf("SURVIVED\n");
    }
    return 0;
}
"""#.write(to: harness, atomically: true, encoding: .utf8)

let reports = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
struct Outcome { var signal: Int32; var exception: String; var subtype: String; var context: String; var faultingPCzero: Bool; var hung: Bool }
func crash(_ mode: String) -> Outcome? {
    let name = "minisTLVGuard_\(mode)_\(UInt32.random(in: 0..<UInt32.max))"
    let bin = tmp.appendingPathComponent(name).path
    let (c, _, o) = run("/usr/bin/xcrun", ["clang", "-fobjc-arc", "-framework", "Foundation",
                                           "-I", ios.appendingPathComponent("Diagnostics").path,
                                           "-I", ios.appendingPathComponent("Shared/Platform").path,
                                           "-o", bin, harness.path, ios.appendingPathComponent("Diagnostics/CrashSignalHandler.m").path,
                                           ios.appendingPathComponent("Shared/Platform/MinisAppDirectories.m").path])
    guard c == 0 else { print("❌ build failed:\n\(o)"); return nil }
    try? FileManager.default.removeItem(at: macSupport.appendingPathComponent("last_crash_context.txt"))
    var env = ProcessInfo.processInfo.environment
    env["CFFIXED_USER_HOME"] = home.path
    let (status, reason, _) = run(bin, [mode], env: env, limit: 15)
    let hung = timedOut
    var report: URL?
    for _ in 0..<40 {
        report = (try? FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil))?
            .first { $0.lastPathComponent.hasPrefix(name) && $0.pathExtension == "ips" }
        if report != nil { break }
        Thread.sleep(forTimeInterval: 0.5)
    }
    var exc = "(no report)", sub = "", pcZero = false
    if let report, let text = try? String(contentsOf: report, encoding: .utf8) {
        let body = text.split(separator: "\n", maxSplits: 1).last.map(String.init) ?? ""
        if let json = try? JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any] {
            if let e = json["exception"] as? [String: Any] {
                exc = e["type"] as? String ?? "?"
                sub = e["subtype"] as? String ?? ""
            }
            if let threads = json["threads"] as? [[String: Any]], let ft = json["faultingThread"] as? Int, ft < threads.count,
               let st = threads[ft]["threadState"] as? [String: Any], let pc = st["pc"] as? [String: Any] {
                pcZero = (pc["value"] as? NSNumber)?.uint64Value == 0
            }
        }
        try? FileManager.default.removeItem(at: report)
    }
    let ctx = (try? String(contentsOf: macSupport.appendingPathComponent("last_crash_context.txt"), encoding: .utf8)) ?? ""
    return Outcome(signal: reason == .uncaughtSignal ? status : 0, exception: exc, subtype: sub, context: ctx, faultingPCzero: pcZero, hung: hung)
}

if let o = crash("guarded") {
    check("guarded: dies by SIGSEGV, at once", o.signal == SIGSEGV && !o.hung, "\(o.signal) hung=\(o.hung)")
    check("guarded: the system report is at the REAL fault address 0x18 (\(o.subtype))",
          o.exception == "EXC_BAD_ACCESS" && o.subtype.contains("0x0000000000000018"))
    check("guarded: the faulting thread's pc is not 0", !o.faultingPCzero)
    check("guarded: context written by the TLV branch", o.context.contains("via=ish-tlv-damaged") && o.context.contains("si_addr=0x18"), o.context)
    check("guarded: the wiped descriptors are on record", o.context.range(of: #"tlv_zero=[1-9]"#, options: .regularExpression) != nil
          && o.context.contains("[canary] tlv first="))
    check("guarded: the real pc is in __TEXT", o.context.contains(" pc=__TEXT@0x"), o.context)
    check("guarded: the iSH probes were skipped (they read thread-locals)", o.context.contains("[diag] tlv_damaged=1"))
}
if let o = crash("control") {
    // The old order reads the thread-local first and jumps to 0 inside the
    // handler: on iOS the kernel ends the app there ("PC 0"); on macOS the
    // process spins re-faulting at 0 until it is killed. Either way the real
    // fault is never recorded - which is what the guard fixes.
    check("control (the old order: TLV read first) never records the real fault - the test tells the two apart",
          (o.hung || o.subtype.contains("0x0000000000000000") || o.faultingPCzero) && !o.context.contains("si_addr=0x18"),
          "hung=\(o.hung) \(o.exception) \(o.subtype)")
}

print("\n[2] source guards")
let kernel = source("iSH/ISHKernel.m")
if let body = kernel.range(of: "static void jit_crash_handler(int sig, siginfo_t *info, void *ctx) {\n").map({ String(kernel[$0.upperBound...]) }) {
    let guardAt = body.range(of: "if (!jit_handler_tlv_intact() || minis_tlv_state() == 0) {")?.lowerBound
    let firstTLV = body.range(of: "&& in_jit)")?.lowerBound
    let fastmem = body.range(of: "jit_fastmem_fault(ctx)")?.lowerBound
    check("jit_crash_handler: the full TLV check comes before the first thread-local read",
          guardAt != nil && firstTLV != nil && guardAt! < firstTLV!)
    check("…and before the Mac fastmem path (libish reads thread-locals there)", guardAt != nil && fastmem != nil && guardAt! < fastmem!)
    check("…and records directly, then ends with the real exception",
          body.contains("minis_crash_signal_record(sig, info, ctx, \"ish-tlv-damaged\");\n        minis_signal_finish(sig, info, ctx);"))
} else { check("jit_crash_handler found", false) }
check("the forward path records even when g_prev_crash_actions was wiped",
      kernel.contains("        if (prev->sa_sigaction != jit_crash_handler) {\n            minis_crash_signal_record(sig, info, ctx, \"ish-chained\");"))
let handler = source("Diagnostics/CrashSignalHandler.m")
check("the crash record skips iSH's probe when TLV is damaged",
      handler.contains("if (fd >= 0 && !tlvDamaged) ish_diag_write_crash(fd);") && handler.contains("int tlvDamaged = minis_tlv_state() == 0;"))
check("minis_tlv_state checks every descriptor against the thunk recorded at install",
      handler.contains("for (uint32_t i = 0; i < r->tlvCount; i++) {\n        if (d[i * 3] != r->tlvThunk) return 0;"))

print(failures == 0 ? "\n🎉 all TLV guard checks passed" : "\n❌ \(failures) check(s) failed")
exit(failures == 0 ? 0 : 1)
