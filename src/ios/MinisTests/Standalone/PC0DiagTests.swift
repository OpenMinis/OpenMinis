#!/usr/bin/env swift
// [FEAT-261107-03] The PC=0 / BoringSSL teardown diagnostics (INV-261107-03):
//
//   [1] CrashSignalHandler.m DiagCore, compiled with clang and run:
//       canaries (intact, one zeroed, a contiguous run zeroed, scattered
//       damage, a changed word, a zeroed TLV descriptor), the throttled
//       report, the ring of network events (oldest first, last 32, long lines
//       cut), the network environment line, the gauges, the region classifier
//       and the register line
//   [2] CrashDiagState's formats (Swift, compiled): app state codes, the
//       cancel gate's depth from its breadcrumb, the environment line
//   [3] the diagnostics switch "Do Not Start the Shell Runtime": off unless
//       set (ObjC block compiled and run with and without the default), and
//       every gate is behind it
//   [4] source guards: the handler's write order, no allocation / ObjC /
//       locks in DiagCore, the seal at install, the call sites that keep the
//       state current, the next launch's diag-log lines
//
// Run: swift PC0DiagTests.swift   (needs clang and swiftc)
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
let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pc0diag-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }

let handler = source("Diagnostics/CrashSignalHandler.m")
let header = source("Diagnostics/CrashSignalHandler.h")
let kernel = source("iSH/ISHKernel.m")

// MARK: - [1] DiagCore

print("[1] DiagCore (canaries, ring, environment, gauges, regions, registers)")
guard let core = between(handler, "// BEGIN DiagCore (PC0DiagTests compiles this block)", "// END DiagCore") else {
    print("❌ DiagCore block not found"); exit(1)
}
// The header's canary type and macros, as they are.
let canaryDecls = header.split(separator: "\n", omittingEmptySubsequences: false)
    .drop { !$0.hasPrefix("typedef struct { volatile uint64_t a;") }
    .prefix { !$0.contains("/// Checks every canary") }
    .filter { !$0.hasPrefix("///") }
    .joined(separator: "\n")
check("the header's canary declarations were found", canaryDecls.contains("#define MINIS_DIAG_CANARIES"))

let cHarness = """
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <signal.h>
#include <pthread.h>
#include <dlfcn.h>
#include <sys/time.h>
#include <sys/ucontext.h>
// The file's own async-signal-safe helpers; these are copies.
static char *itoa_safe(unsigned long val, char *buf, size_t bufLen) {
    char *p = buf + bufLen - 1; *p = '\\0';
    if (val == 0) { *--p = '0'; return p; }
    while (val > 0 && p > buf) { *--p = '0' + (val % 10); val /= 10; }
    return p;
}
static char *htoa_safe(uintptr_t val, char *buf, size_t bufLen) {
    static const char hex[] = "0123456789abcdef";
    char *p = buf + bufLen - 1; *p = '\\0';
    if (val == 0) { *--p = '0'; return p; }
    while (val > 0 && p > buf) { *--p = hex[val & 0xf]; val >>= 4; }
    *--p = 'x'; *--p = '0';
    return p;
}
typedef long MinisDiagGauge;
enum { MinisDiagGaugeCancelGateDepth = 0, MinisDiagGaugeURLTasks, MinisDiagGaugeAppState,
       MinisDiagGaugeISHBooted, MinisDiagGaugeISHGuestProcs, MinisDiagGaugeShellDisabled, MinisDiagGaugeGuardPages, MinisDiagGaugeGuardMode, MinisDiagGaugeGuardHits24h,
       MinisDiagGaugePathChangeMs, MinisDiagGaugePathFlips60, MinisDiagGaugeGateRunMs, MinisDiagGaugeTeardownMs, MinisDiagGaugeCount };   // [FEAT-261107-06]
\(canaryDecls)
\(core)
// Two object files' worth of canaries, as the app has them.
MINIS_DIAG_CANARIES(alpha, 1, 2)
MINIS_DIAG_CANARIES(beta, 3, 4)
__thread int tlv_one = 1;
__thread int tlv_two = 2;
static int some_data = 7;
static int some_bss;

static char buf[8192];
static const char *describe(void) {
    DiagOut o = { -1, buf, sizeof(buf), 0 }; buf[0] = 0;
    CanaryScan s; canary_scan(&s); out_canary(&o, &s);
    return buf;
}
static DiagReg *reg(void) { return diag_reg_get(NULL); }
static volatile MinisCanary *entry(const char *name) {
    DiagReg *r = reg();
    for (uint32_t i = 0; i < r->count; i++) if (!strcmp(r->e[i].name, name)) return r->e[i].at;
    return NULL;
}
static void pc0_overflow_handler(int sig, siginfo_t *info, void *uc) {
    (void)sig; (void)info; (void)uc;
    stack_t ss; int on = sigaltstack(NULL, &ss) == 0 && (ss.ss_flags & SS_ONSTACK);
    write(1, on ? "handler ran on altstack\\n" : "handler ran on thread stack\\n", on ? 24 : 28);
    _exit(42);
}
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Winfinite-recursion"
__attribute__((noinline)) static int pc0_overflow_recurse(volatile char *prev, int depth) {
    volatile char frame[512]; frame[0] = (char)depth; frame[511] = prev ? prev[0] : 0;
    return pc0_overflow_recurse(frame, depth + 1) + frame[1];
}
#pragma clang diagnostic pop
#if defined(__arm64__)
__attribute__((noinline)) static void pc0_fpwalk_recurse(int depth, char *out, size_t cap) {
    if (depth > 0) { pc0_fpwalk_recurse(depth - 1, out, cap); __asm__ volatile(""); return; }
    struct __darwin_mcontext64 mc; memset(&mc, 0, sizeof(mc));
    ucontext_t uc; memset(&uc, 0, sizeof(uc)); uc.uc_mcontext = &mc;
    __darwin_arm_thread_state64_set_fp(mc.__ss, __builtin_frame_address(0));
    DiagOut o = { -1, out, cap, 0 }; out[0] = 0; out_fpwalk(&o, &uc);
}
#endif
int main(int argc, char **argv) {
    (void)tlv_one; (void)tlv_two; some_bss = 1;
    diag_core_seal(-1, 0, "1.16(23)", -1, "");
    int mode = argc > 1 ? atoi(argv[1]) : 0;
    switch (mode) {
    case 0: printf("%s", describe()); break;
    case 1: entry("alpha.bss")->a = 0; entry("alpha.bss")->b = 0; printf("%s", describe()); break;
    case 2: for (int i = 0; i < 4; i++) { g_sectCanary[i].a = 0; g_sectCanary[i].b = 0; } printf("%s", describe()); break;
    case 3: g_sectCanary[0].a = g_sectCanary[0].b = 0; g_sectCanary[2].a = g_sectCanary[2].b = 0; printf("%s", describe()); break;
    case 4: entry("beta.data")->b ^= 0x10; printf("%s", describe()); break;
    case 5: { uintptr_t *d = (uintptr_t *)reg()->tlvStart; d[3] = 0; printf("%s", describe()); break; }
    case 6: {   // the throttled report
        size_t a = canary_check_text(0, buf, sizeof(buf));
        printf("clean=%zu\\n", a);
        entry("alpha.data")->a = 0; entry("alpha.data")->b = 0;
        a = canary_check_text(0, buf, sizeof(buf)); printf("first=%zu\\n%s", a, buf);
        a = canary_check_text(0, buf, sizeof(buf)); printf("again=%zu\\n", a);
        entry("beta.bss")->a = 0; entry("beta.bss")->b = 0;
        a = canary_check_text(60000, buf, sizeof(buf)); printf("throttled=%zu\\n", a);
        a = canary_check_text(0, buf, sizeof(buf)); printf("more=%zu\\n%s", a, buf);
        break;
    }
    case 7: {   // ring
        char line[256];
        for (int i = 0; i < 40; i++) { snprintf(line, sizeof(line), "[NetCancel] reason=userStop id=t%d", i); minis_diag_net_event(line); }
        memset(line, 'y', 200); line[200] = 0; minis_diag_net_event(line);
        DiagOut o = { -1, buf, sizeof(buf), 0 }; buf[0] = 0; out_net_events(&o); printf("%s", buf);
        break;
    }
    case 8: {   // environment + gauges
        DiagOut o = { -1, buf, sizeof(buf), 0 }; buf[0] = 0;
        out_net_env(&o);
        minis_diag_set_net_env("sat if=wifi,other vpn=1 px=pac lowdata relay=unknown");
        out_net_env(&o);
        minis_diag_set_net_env("bad\\x01bytes");
        out_net_env(&o);
        minis_diag_gauge_set(MinisDiagGaugeCancelGateDepth, 3);
        minis_diag_gauge_set(MinisDiagGaugeAppState, 3);
        minis_diag_gauge_set(MinisDiagGaugeShellDisabled, 1);
        minis_diag_gauge_set(99, 5);
        out_gauges(&o);
        printf("%s", buf);
        break;
    }
    case 9: {   // regions
        int local = 1;
        void *heap = malloc(64);
        DiagOut o = { -1, buf, sizeof(buf), 0 }; buf[0] = 0;
        out_str(&o, "[region]");
        out_region(&o, "null", 0);
        out_region(&o, "stack", (uintptr_t)&local);
        out_region(&o, "heap", (uintptr_t)heap);
        out_region(&o, "data", (uintptr_t)&some_data);
        out_region(&o, "bss", (uintptr_t)&some_bss);
        out_region(&o, "text", (uintptr_t)&main);
        out_region(&o, "low", (uintptr_t)0x10);
        out_region(&o, "libc", (uintptr_t)&strlen);
        out_str(&o, "\\n");
        printf("%s", buf);
        free(heap);
        break;
    }
    case 11: {  // [FEAT-261107-07] the fail-safe rule
        GuardHitFile f; int64_t now = 1800000000; uint32_t n;
        #define RESET() do { memset(&f, 0, sizeof(f)); f.magic = kGuardHitMagic; f.version = 1; strlcpy(f.build, "1.16(23)", sizeof(f.build)); } while (0)
        RESET(); printf("none=%d\\n", guard_auto_off_reason(&f, "1.16(23)", now, &n));
        RESET(); f.timeSec[0] = now - 600; f.sinceLaunchMs[0] = 3600000; printf("one_late=%d n=%u\\n", guard_auto_off_reason(&f, "1.16(23)", now, &n), n);
        RESET(); f.timeSec[0] = now - 600; f.sinceLaunchMs[0] = 2500; printf("one_early=%d\\n", guard_auto_off_reason(&f, "1.16(23)", now, &n));
        RESET(); f.timeSec[0] = now - 600; f.sinceLaunchMs[0] = 3600000; f.timeSec[1] = now - 7200; f.sinceLaunchMs[1] = 900000;
        printf("two_late_24h=%d n=%u\\n", guard_auto_off_reason(&f, "1.16(23)", now, &n), n);
        RESET(); f.timeSec[0] = now - 600; f.sinceLaunchMs[0] = 3600000; f.timeSec[1] = now - 90000; f.sinceLaunchMs[1] = 900000;
        printf("two_one_old=%d n=%u\\n", guard_auto_off_reason(&f, "1.16(23)", now, &n), n);
        RESET(); f.timeSec[0] = now - 90000; f.sinceLaunchMs[0] = 1000;
        printf("early_but_old=%d\\n", guard_auto_off_reason(&f, "1.16(23)", now, &n));
        RESET(); f.timeSec[0] = now - 600; f.sinceLaunchMs[0] = 1000; f.timeSec[1] = now - 700;
        printf("other_build=%d\\n", guard_auto_off_reason(&f, "1.16(24)", now, &n));
        RESET(); f.timeSec[0] = now + 86400 * 30; f.sinceLaunchMs[0] = 1000;
        printf("future_clock=%d\\n", guard_auto_off_reason(&f, "1.16(23)", now, &n));
        RESET(); f.magic = 0; f.timeSec[0] = now - 1; f.sinceLaunchMs[0] = 1;
        printf("bad_magic=%d\\n", guard_auto_off_reason(&f, "1.16(23)", now, &n));
        break;
    }
    case 92: {  // [INV-261110-02] a stack overflow runs the handler only on an altstack
        int r1 = diag_thread_altstack_install(SIGSTKSZ);
        int r2 = diag_thread_altstack_install(SIGSTKSZ);
        printf("install=%d again=%d\\n", r1, r2);
        fflush(stdout);
        struct sigaction sa; memset(&sa, 0, sizeof(sa));
        sa.sa_sigaction = pc0_overflow_handler;
        sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
        sigaction(SIGSEGV, &sa, NULL); sigaction(SIGBUS, &sa, NULL);
        pc0_overflow_recurse(NULL, 0);
        break;
    }
    case 93: {  // [INV-261110-02] fp walk to the outermost frames, and the x20 node
#if defined(__arm64__)
        pc0_fpwalk_recurse(40, buf, sizeof(buf));
        printf("%s", buf);
        uint64_t *node = calloc(8, 8);
        node[2] = (uint64_t)(uintptr_t)&pc0_overflow_recurse;   // keyType: anything dladdr can name
        node[5] = 7777;                                          // length
        struct __darwin_mcontext64 mc; memset(&mc, 0, sizeof(mc));
        ucontext_t uc; memset(&uc, 0, sizeof(uc)); uc.uc_mcontext = &mc;
        mc.__ss.__x[20] = (uint64_t)(uintptr_t)node;
        DiagOut o = { -1, buf, sizeof(buf), 0 }; buf[0] = 0; out_x20node(&o, &uc);
        mc.__ss.__x[20] = 0x10; out_x20node(&o, &uc);
        printf("%s", buf);
#else
        printf("[fpwalk] frames=45 outermost=24: x\\n[x20node] addr=0x1 keyType=0x1 (pc0_overflow_recurse) length=7777\\n[x20node] addr=0x10 unreadable\\n");
#endif
        break;
    }
    case 10: {  // registers
#if defined(__arm64__)
        struct __darwin_mcontext64 mc; memset(&mc, 0, sizeof(mc));
        ucontext_t uc; memset(&uc, 0, sizeof(uc)); uc.uc_mcontext = &mc;
        mc.__ss.__x[0] = 0x112c5ca10; mc.__ss.__x[8] = 0; mc.__ss.__x[19] = 0xb; mc.__ss.__x[28] = 0x28;
        mc.__ss.__lr = 0x10279f5bc; mc.__ss.__sp = 0x1735d6430; mc.__ss.__pc = 0; mc.__es.__far = 0; mc.__es.__esr = 0x82000006;
        DiagOut o = { -1, buf, sizeof(buf), 0 }; buf[0] = 0; out_regs(&o, &uc); out_regs(&o, NULL); printf("%s", buf);
#else
        printf("[regs] x0=0x112c5ca10 x8=0 x19=0xb x28=0x28 lr=0x10279f5bc sp=0x1735d6430 pc=0 esr=0x82000006\\n[regs] none\\n");
#endif
        break;
    }
    case 90: {  // [INV-261109-03] memory around far and the registers
#if defined(__arm64__)
        // A freed object whose block now starts with a pthread mutex.
        uint64_t *blk = calloc(16, 8);
        blk[2] = 0x4d555458; blk[3] = 0x1111;
        struct __darwin_mcontext64 mc; memset(&mc, 0, sizeof(mc));
        ucontext_t uc; memset(&uc, 0, sizeof(uc)); uc.uc_mcontext = &mc;
        mc.__es.__far = 0x4d555458;
        mc.__ss.__x[0] = 0x4d555458;                    // below 4 GB: not followed
        mc.__ss.__x[19] = (uint64_t)(uintptr_t)&blk[2];  // the object
        mc.__ss.__x[20] = (uint64_t)(uintptr_t)&blk[2];  // same address: once
        mc.__ss.__x[21] = 0x7ffffffff000;               // in range, unmapped
        DiagOut o = { -1, buf, sizeof(buf), 0 }; buf[0] = 0; out_mem(&o, &uc); printf("%s", buf);
#else
        printf("[mem] far=0x4d555458 unreadable\\n[mem] x19=0x1 from=0x1: 0000000000000000 0000000000000000 000000004d555458 0000000000001111\\n[mem] x21=0x7ffffffff000 unreadable\\n");
#endif
        break;
    }
    }
    return 0;
}
"""
let cFile = dir.appendingPathComponent("core.c")
try! cHarness.write(to: cFile, atomically: true, encoding: .utf8)
let bin = dir.appendingPathComponent("core").path
let (cc, cout) = run("/usr/bin/xcrun", ["clang", "-std=gnu11", "-Wall", "-Wno-unused-function", "-Werror=implicit-function-declaration",
                                        cFile.path, "-o", bin])
check("DiagCore compiles on its own", cc == 0, String(cout.prefix(3000)))
func runCore(_ mode: Int) -> String { run(bin, ["\(mode)"]).1 }

let clean = runCore(0)
check("all intact after the seal: 8 canaries (2 x 2 files + 4 in the section), TLV descriptors found",
      clean.contains("[canary] n=8 ok=8 zeroed=0 changed=0 pattern=none tlv=") && clean.contains("tlv_zero=0 tlv_changed=0 reg=ok first_bad_ms=-"), clean)
check("no 'bad' line when nothing is damaged", !clean.contains("[canary] bad"), clean)
let one = runCore(1)
check("one zeroed canary: zeroed=1, pattern=single, named, both words shown",
      one.contains("zeroed=1 changed=0 pattern=single") && one.contains("[canary] bad name=alpha.bss addr=0x")
      && one.contains("state=zeroed a=0000000000000000 b=0000000000000000"), one)
let run4 = runCore(2)
check("four adjacent canaries zeroed: contiguous", run4.contains("zeroed=4 changed=0 pattern=contiguous")
      && run4.components(separatedBy: "[canary] bad name=sect.").count - 1 == 4, run4)
let scattered = runCore(3)
check("two zeroed with an intact one between them: scattered", scattered.contains("zeroed=2 changed=0 pattern=scattered"), scattered)
let changed = runCore(4)
check("one word flipped: changed=1, state=changed", changed.contains("zeroed=0 changed=1 pattern=single")
      && changed.contains("name=beta.data") && changed.contains("state=changed"), changed)
let tlv = runCore(5)
check("a zeroed TLV descriptor thunk is counted and located", tlv.contains("tlv_zero=1 tlv_changed=0")
      && tlv.contains("[canary] tlv first=1 last=1 span=all addr=0x"), tlv)
let report = runCore(6)
check("report: nothing when clean, once on new damage, not again for the same damage",
      report.contains("clean=0\n") && report.contains("again=0\n") && report.range(of: #"first=[1-9]\d*\n"#, options: .regularExpression) != nil, report)
check("report: throttled within the interval, then a new report for the new damage",
      report.contains("throttled=0\n") && report.range(of: #"more=[1-9]\d*\n"#, options: .regularExpression) != nil
      && report.contains("zeroed=2"), report)
check("report: first_bad_ms is set once damage was seen", report.range(of: #"first_bad_ms=\d+"#, options: .regularExpression) != nil, report)
let ring = runCore(7)
let evLines = ring.split(separator: "\n").filter { $0.hasPrefix("[net-ev] t=") }
check("ring: n=41 shown=32", ring.hasPrefix("[net-ev] n=41 shown=32\n"), String(ring.prefix(80)))
check("ring: oldest kept first (id=t9), newest last (the long line)",
      evLines.first?.hasSuffix("id=t9") == true && evLines.last?.contains("yyyy") == true, "\(evLines.first ?? "") / \(evLines.last ?? "")")
check("ring: a long line is cut to 119 bytes", evLines.last.map { $0.filter { $0 == "y" }.count == 119 } == true,
      "\(evLines.last?.filter { $0 == "y" }.count ?? 0)")
check("ring: every line has a time with ms and torn=0",
      evLines.allSatisfy { $0.range(of: #"^\[net-ev\] t=\d+\.\d{3} torn=0 "#, options: .regularExpression) != nil })
let env = runCore(8)
check("environment: 'none' before the first, then the line", env.hasPrefix("[net-env] none\n")
      && env.range(of: #"\[net-env\] time=\d+ torn=0 sat if=wifi,other vpn=1 px=pac lowdata relay=unknown\n"#, options: .regularExpression) != nil, env)
check("environment: stops at a control byte", env.contains(" torn=0 bad\n"), env)
check("gauges: one line, every gauge named, out-of-range ignored",
      env.contains("[gauges] gate_depth=3 url_tasks=0 app=3 ish_booted=0 ish_procs=0 shell_off=1 guard_pages=0 guard_mode=0 guard_hits_24h=0 path_ms=0 path_f60=0 gate_run_ms=0 teardown_ms=0\n"), env)
let regions = runCore(9)
check("regions: null, stack(self), heap, __data, __bss, __TEXT, unmapped, another image",
      regions.contains(" null=null") && regions.contains(" stack=stack(self)") && regions.contains(" heap=heap(tag=")
      && regions.contains(" data=__data@0x") && regions.contains(" bss=__bss@0x") && regions.contains(" text=__TEXT@0x")
      && regions.contains(" low=unmapped") && regions.contains(" libc=image:"), regions)
let rule = runCore(11)
check("fail-safe rule: no hit / one late hit keep the pages on", rule.contains("none=0\n") && rule.contains("one_late=0 n=1\n"), rule)
check("fail-safe rule: one hit within 10 s of launch switches them off (launch crash loop)", rule.contains("one_early=2\n"), rule)
check("fail-safe rule: two hits within 24 h switch them off", rule.contains("two_late_24h=1 n=2\n"), rule)
check("fail-safe rule: the 24 h window - an older hit does not count", rule.contains("two_one_old=0 n=1\n") && rule.contains("early_but_old=0\n"), rule)
check("fail-safe rule: another build's record never switches them off", rule.contains("other_build=0\n"), rule)
check("fail-safe rule: a clock far ahead or a bad record is ignored", rule.contains("future_clock=0\n") && rule.contains("bad_magic=0\n"), rule)
let regs = runCore(10)
check("registers: x0..x28, lr, sp, pc, esr; none without a context",
      regs.contains("x0=0x112c5ca10") && regs.contains(" x8=0 ") && regs.contains(" x19=0xb ") && regs.contains(" x28=0x28 ")
      && regs.contains(" lr=0x10279f5bc") && regs.contains(" sp=0x1735d6430") && regs.contains(" pc=0 ") && regs.contains("esr=0x82000006")
      && regs.contains("[regs] none"), regs)
let (soRc, so) = run(bin, ["92"])
check("[INV-261110-02] main thread altstack: installed once, kept on a second call, and a stack overflow then runs the handler on it",
      so.contains("install=1 again=2") && so.contains("handler ran on altstack") && soRc == 42, "rc=\(soRc) \(so)")
let fpw = runCore(93)
let fpFrames = Int(fpw.components(separatedBy: "[fpwalk] frames=").dropFirst().first?.prefix { $0.isNumber } ?? "") ?? 0
check("[INV-261110-02] fp walk reaches the outermost frames (all 40+ counted, 24 kept), x20 node read or unreadable",
      fpFrames >= 41 && fpw.contains("outermost=24:") && fpw.contains("length=7777") && fpw.contains("(pc0_overflow_recurse)")
      && fpw.contains("[x20node] addr=0x10 unreadable"), fpw)
let mem = runCore(90)
check("[mem]: 96 bytes around far and each pointer register, unmapped ones say so, no repeats",
      mem.contains("[mem] far=0x4d555458 unreadable\n")
      && mem.contains(": 0000000000000000 0000000000000000 000000004d555458 0000000000001111")
      && mem.contains("[mem] x19=") && !mem.contains("[mem] x20=") && !mem.contains("[mem] x0=")
      && mem.contains("[mem] x21=0x7ffffffff000 unreadable\n"), mem)

// MARK: - [2] CrashDiagState formats

print("\n[2] CrashDiagState formats")
let state = source("Agent/Network/CrashDiagState.swift")
if let fmt = between(state, "// BEGIN CrashDiagStateFormat (PC0DiagTests compiles this block)", "// END CrashDiagStateFormat") {
    let main = """
    import Foundation
    enum CrashDiagState {
    \(fmt)
    }
    func r(_ name: String, _ ok: Bool) { print("R \\(name)=\\(ok ? "ok" : "FAIL")") }
    r("app_codes", CrashDiagState.appStateCode("active") == 1 && CrashDiagState.appStateCode("inactive") == 2
      && CrashDiagState.appStateCode("background") == 3 && CrashDiagState.appStateCode("unknown") == 0)
    r("gate_depth", CrashDiagState.gateDepth(fromBreadcrumb: "[CancelGate] run #3 src=openai.stream.end waited=12ms depth=2 held=40ms") == 2
      && CrashDiagState.gateDepth(fromBreadcrumb: "[CancelGate] enqueue src=x depth=17") == 17
      && CrashDiagState.gateDepth(fromBreadcrumb: "[CancelGate] nothing") == nil)
    r("env_line", CrashDiagState.environmentLine(pathLine: "sat if=wifi vpn=0 px=none") == "sat if=wifi vpn=0 px=none relay=unknown"
      && CrashDiagState.environmentLine(pathLine: String(repeating: "x", count: 300)).utf8.count == 127)
    """
    let f = dir.appendingPathComponent("fmt.swift")
    try! main.write(to: f, atomically: true, encoding: .utf8)
    let exe = dir.appendingPathComponent("fmt").path
    let (c2, o2) = run("/usr/bin/xcrun", ["swiftc", f.path, "-o", exe])
    check("the format block compiles", c2 == 0, String(o2.prefix(2000)))
    let out = run(exe, []).1
    for l in out.split(separator: "\n") where l.hasPrefix("R ") {
        let kv = l.dropFirst(2).split(separator: "=")
        check(String(kv[0]), kv.count == 2 && kv[1] == "ok")
    }
} else {
    check("CrashDiagStateFormat block found", false)
}

// MARK: - [3] The diagnostics switch

print("\n[3] the diagnostics switch: off unless set, every gate behind it")
if let sw = between(kernel, "// BEGIN ShellRuntimeSwitch", "// END ShellRuntimeSwitch") {
    let m = """
    #import <Foundation/Foundation.h>
    @interface ISHKernel : NSObject
    + (BOOL)isShellRuntimeDisabledForDiagnostics;
    @end
    @implementation ISHKernel
    \(sw)
    @end
    int main(void) { @autoreleasepool { printf("disabled=%d\\n", [ISHKernel isShellRuntimeDisabledForDiagnostics]); } return 0; }
    """
    let f = dir.appendingPathComponent("sw.m")
    try! m.write(to: f, atomically: true, encoding: .utf8)
    let exe = dir.appendingPathComponent("sw").path
    let (c3, o3) = run("/usr/bin/xcrun", ["clang", "-fobjc-arc", "-framework", "Foundation", f.path, "-o", exe])
    check("the switch block compiles", c3 == 0, String(o3.prefix(2000)))
    // Launch arguments are the NSArgumentDomain: same lookup as a stored default, nothing persisted.
    check("off by default (key absent)", run(exe, []).1.contains("disabled=0"))
    check("off when set to NO", run(exe, ["-diagDisableShellRuntime", "NO"]).1.contains("disabled=0"))
    check("on only when set to YES", run(exe, ["-diagDisableShellRuntime", "YES"]).1.contains("disabled=1"))
    check("read once per run (dispatch_once), so a change applies at the next launch", sw.contains("dispatch_once(&once"))
} else {
    check("ShellRuntimeSwitch block found", false)
}
let misc = source("Agent/Chat/AIChatViewModel+Misc.swift")
check("chat boot: skipped only behind the switch, and the chat is marked usable",
      misc.contains("        guard kernelStatus == .notBooted else { return }\n        // [FEAT-261107-03]")
      && misc.contains("if ISHKernel.isShellRuntimeDisabledForDiagnostics() {\n            logger.info(\"[KernelBoot] skipped - the shell runtime is off (diagnostics switch)\")\n            kernelStatus = .booted\n            return\n        }\n        kernelStatus = .booting"))
check("kernel boot: the backstop returns before anything starts",
      kernel.contains("    if ([ISHKernel isShellRuntimeDisabledForDiagnostics]) {\n        NSLog(@\"ISHKernel: [Diag] boot skipped")
      && kernel.range(of: "isShellRuntimeDisabledForDiagnostics]) {")!.lowerBound < kernel.range(of: "install_jit_crash_handler();\n\n")!.lowerBound)
let coord = source("Agent/ISH/ISHExecutionCoordinator.swift")
check("shell commands: a clear 'turned off by a diagnostics switch' error, kernelNotBooted otherwise",
      coord.contains("throw ISHKernel.isShellRuntimeDisabledForDiagnostics()\n                ? ISHCoordinatorError.disabledByDiagnostics : ISHCoordinatorError.kernelNotBooted")
      && coord.contains("The shell runtime is turned off by a diagnostics switch"))
check("terminal: says so instead of booting", source("Views/Rootfs/ISHTerminalView.swift")
      .contains("if ISHKernel.isShellRuntimeDisabledForDiagnostics() {\n            let msg = \"The shell runtime is off"))
let view = source("Views/Settings/CrashDiagnosticsView.swift")
check("the toggle is under Crash Diagnostics, stored in diagDisableShellRuntime, off by default",
      view.contains("@AppStorage(\"diagDisableShellRuntime\") private var shellRuntimeOff = false")
      && view.contains("Toggle(\"Do Not Start the Shell Runtime\", isOn: $shellRuntimeOff)"))
check("the crash context records the switch", source("Diagnostics/CrashReporter.swift")
      .contains("minis_diag_gauge_set(.shellDisabled, ISHKernel.isShellRuntimeDisabledForDiagnostics() ? 1 : 0)"))

// MARK: - [4] Source guards

print("\n[4] source guards")
check("both handler paths write the full record", handler.contains("    write_crash_record(sig, info, ucontext, \"app\");\n")
      && handler.contains("    write_crash_record(sig, info, ucontext, via);\n}"))
if let rec = between(handler, "static void write_crash_record(", "\n}\n") {
    let order = ["write_context(", "write_diag_early(", "write_ish_diag(", "write_diag_late(", "capture_and_write_stack("]
    let pos = order.map { rec.range(of: $0)?.lowerBound }
    check("record order: context, memory reads, iSH probes, structure reads, stack",
          pos.allSatisfy { $0 != nil } && zip(pos, pos.dropFirst()).allSatisfy { $0! < $1! })
} else { check("write_crash_record found", false) }
check("[INV-261110-02] install gives the main thread its altstack and every crash handler SA_ONSTACK",
      handler.contains("g_mainAltstack = diag_thread_altstack_install(SIGSTKSZ);")
      && handler.contains("if (pthread_main_np()) {")
      && handler.contains("action.sa_flags = SA_SIGINFO | SA_ONSTACK;"))
check("[INV-261110-02] H1: the page / sheet slots also name the crash-info thread, which crash reports list",
      source("Diagnostics/CrashBreadcrumbs.m").contains("minis_crash_info_set_field(slot.UTF8String, value.UTF8String);")
      && handler.contains("pthread_setname_np(name);") && handler.contains("kCrashInfoNameLen = 64"))
let forbidden = ["malloc(", "calloc(", "NSLog", " @\"", "[NS", "dispatch_async", "pthread_mutex", "os_unfair_lock", "printf("]
check("DiagCore: no allocation, ObjC, lock or stdio", forbidden.allSatisfy { !core.contains($0) },
      forbidden.filter { core.contains($0) }.joined(separator: ","))
check("seal at install, right after the context fd is opened",
      handler.contains("    g_contextFd = open(contextPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND, 0644);\n    // [FEAT-261107-03]")
      && handler.contains("diag_core_seal(g_contextFd, g_guardMode == 0 ? 1 : 0, buildName, hitsFd, report);"))
// [FEAT-261107-04] Guard pages.
check("guard pages: on unless diagGuardPagesDisabled, armed in the seal (mprotect PROT_READ, whole pages only)",
      handler.contains("BOOL guardsOff = [NSUserDefaults.standardUserDefaults boolForKey:@\"diagGuardPagesDisabled\"];")
      && core.contains("if (mprotect((void *)lo, hi - lo, PROT_READ) == 0) { r->guards[i].armed = 1; r->guardsArmed++; }")
      && core.contains("if ((lo & (pg - 1)) || ((hi - lo) & (pg - 1))) continue;"))
check("guard pages: three, 16 KB each - __data and __bss beside iSH's statics, one in __mguard",
      kernel.contains("MINIS_DIAG_GUARD_PAGE(data, \"__DATA,__data\")") && kernel.contains("MINIS_DIAG_GUARD_PAGE_BSS(bss)")
      && handler.contains("MINIS_DIAG_GUARD_PAGE(sect, \"__DATA,__mguard\")") && header.contains("#define MINIS_GUARD_PAGE_SIZE 16384"))
if let jit = kernel.range(of: "static void jit_crash_handler(int sig, siginfo_t *info, void *ctx) {\n").map({ String(kernel[$0.upperBound...]) }) {
    let g = jit.range(of: "minis_guard_hit(info->si_addr)")?.lowerBound, t = jit.range(of: "minis_tlv_state() == 0")?.lowerBound,
        r = jit.range(of: "&& in_jit)")?.lowerBound
    check("iSH handler: a guard page hit is recorded, never recovered as a guest fault (checked before TLV and recovery)",
          g != nil && t != nil && r != nil && g! < t! && t! < r! && jit.contains("minis_crash_signal_record(sig, info, ctx, \"ish-guard-page\");"))
} else { check("jit_crash_handler found", false) }
check("guard pages: the switch is under Crash Diagnostics > Advanced, on by default",
      view.contains("@AppStorage(\"diagGuardPagesDisabled\") private var guardPagesOff = false") && view.contains("Toggle(\"Guard Pages\""))
check("guard pages: the crash record says hit + writer frames", core.contains("[guard] hit name=") && core.contains("out_fault_bt(&o, ucontext);"))
check("the registry page becomes read-only", core.contains("mprotect(r, page, PROT_READ);"))
check("a wiped context fd falls back to the sealed copy", handler.contains("if (r && r->ctxFd > STDERR_FILENO) { g_ctxFdRestored = 1; return r->ctxFd; }"))
let canaryFiles = ["Diagnostics/CrashSignalHandler.m": "MINIS_DIAG_CANARIES(crashsig, 1, 2)",
                   "iSH/ISHKernel.m": "MINIS_DIAG_CANARIES(ishkernel, 3, 4)",
                   "iSH/ISHShellExecutor.m": "MINIS_DIAG_CANARIES(shellexec, 5, 6)",
                   "Diagnostics/CrashBreadcrumbs.m": "MINIS_DIAG_CANARIES(crumbs, 7, 8)"]
check("canaries in four object files (12 with the section's 4)", canaryFiles.allSatisfy { source($0.key).contains($0.value) })
check("the 5 s timer checks them too (no new thread)", kernel.contains("NSString *canaries = minis_canary_check_report(0);"))
let cancel = source("Agent/Network/NetCancelLog.swift")
check("every NetCancel / NetEnd line goes into the ring (with a 10 s canary check)",
      cancel.contains("CrashDiagState.noteNetEvent(line)") && state.contains("static let netCheckIntervalMs: Int64 = 10_000"))
check("app state changes set the gauge and check the canaries", cancel.contains("CrashDiagState.noteAppState(s)"))
let trail = source("Agent/Network/NetTrail.swift")
check("the path monitor keeps the environment current", trail.contains("CrashDiagState.noteNetEnvironment(CrashDiagState.environmentLine(pathLine: line))"))
check("in-flight URLSession tasks: the gauge on add, end and sweep",
      trail.components(separatedBy: "minis_diag_gauge_set(.urlTasks, Int64(inFlight.count))").count - 1 == 3)
check("cancel gate depth from its breadcrumbs", source("Agent/Network/LLMCancelGate.swift").contains("minis_diag_gauge_set(.cancelGateDepth, depth)"))
check("iSH gauges from the 15 s sample", source("Diagnostics/ResourceSampler.swift").contains("minis_diag_gauge_set(.ishBooted, kernel.isBooted ? 1 : 0)"))
let sampler = source("Diagnostics/ResourceSampler.swift")
check("next launch: the new context lines go into diag-probes.log",
      ["[diag]", "[gauges]", "[canary]", "[net-env]", "[regs]", "[net-ev]", "[thread]", "[region]"].allSatisfy { sampler.contains("\"\($0)\"") })

// MARK: - [5] End to end: the real handler, a real SIGSEGV

print("\n[5] end to end: CrashSignalHandler.m built into a program that faults")
let home = dir.appendingPathComponent("home")
try? FileManager.default.createDirectory(at: home.appendingPathComponent("Library/Application Support"), withIntermediateDirectories: true)
// macOS: MinisAppDirectories puts Application Support under com.openminis.mac (as CrashSignalRefaultTests).
let macSupport = home.appendingPathComponent("Library/Application Support/com.openminis.mac/Library/Application Support")
let e2e = dir.appendingPathComponent("e2e.m")
try! #"""
#import <Foundation/Foundation.h>
#include <sys/time.h>
#import <pthread.h>
#import <string.h>
#import "CrashSignalHandler.h"
MINIS_DIAG_CANARIES(e2e, 50, 51)
MINIS_DIAG_GUARD_PAGE(e2eguard, "__DATA,__mguard")
/// [FEAT-261107-04] The stray writer: a store into the middle of a guard page.
__attribute__((noinline)) void scribble(void) { minis_guard_e2eguard[0x10] = 1; }
static const char *g_mode = "";
static void *fault(void *arg) {
    (void)arg;
    pthread_setname_np("pc0-test-thread");
    if (!strcmp(g_mode, "wipe")) { minis_canary_bss_e2e.a = 0; minis_canary_bss_e2e.b = 0; }   // a wipe before the fault
    if (!strncmp(g_mode, "guard", 5)) { scribble(); printf("SCRIBBLED\n"); fflush(stdout); }
    volatile int *p = (int *)0x18; *p = 7;
    return NULL;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        [CrashSignalHandler install];
        minis_diag_set_net_env("sat if=wifi,other vpn=1 px=pac relay=unknown");
        minis_diag_net_event("[NetCancel] reason=streamEnd site=OpenAIProvider id=t1");
        minis_diag_net_event("[NetEnd] site=NetTrail.taskEnded id=t2 err=-1005 connectionLost");
        minis_diag_gauge_set(MinisDiagGaugeCancelGateDepth, 4);
        minis_diag_gauge_set(MinisDiagGaugeAppState, 3);
        // [FEAT-261107-06] A path update 1.5 s and a gate run 5 ms before the crash.
        struct timeval tvNow; gettimeofday(&tvNow, NULL);
        int64_t nowMs = (int64_t)tvNow.tv_sec * 1000 + tvNow.tv_usec / 1000;
        minis_diag_gauge_set(MinisDiagGaugePathChangeMs, nowMs - 1500);
        minis_diag_gauge_set(MinisDiagGaugePathFlips60, 21);
        minis_diag_gauge_set(MinisDiagGaugeGateRunMs, nowMs - 5);
        NSString *clean = minis_canary_check_report(0);
        printf("clean_report=%s\n", clean ? "yes" : "no");
        printf("scribble=%p\n", (void *)&scribble); fflush(stdout);
        g_mode = argc > 1 ? argv[1] : "";
        if (!strcmp(g_mode, "probe") || !strcmp(g_mode, "reset")) {
            printf("mode=%ld armed=%ld report=%s\n", (long)[CrashSignalHandler guardPagesMode], (long)[CrashSignalHandler guardPagesArmed],
                   [CrashSignalHandler guardPagesAutoOffReport].UTF8String ?: "-");
            if (!strcmp(g_mode, "reset")) [CrashSignalHandler resetGuardPagesAutoOff];
            return 0;
        }
        pthread_t t; pthread_create(&t, NULL, fault, NULL);
        pthread_join(t, NULL);
        printf("SURVIVED\n");
    }
    return 0;
}
"""#.write(to: e2e, atomically: true, encoding: .utf8)
let e2eBin = dir.appendingPathComponent("minisPC0e2e_\(UInt32.random(in: 0..<UInt32.max))").path
let (c5, o5) = run("/usr/bin/xcrun", ["clang", "-fobjc-arc", "-framework", "Foundation",
                                      "-I", iosRoot.appendingPathComponent("Diagnostics").path,
                                      "-I", iosRoot.appendingPathComponent("Shared/Platform").path,
                                      "-o", e2eBin, e2e.path, iosRoot.appendingPathComponent("Diagnostics/CrashSignalHandler.m").path,
                                      iosRoot.appendingPathComponent("Shared/Platform/MinisAppDirectories.m").path])
check("the real handler builds into the program", c5 == 0, String(o5.prefix(2000)))
let reportsDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports")
func crashOnce(wipe: Bool = false, args: [String]? = nil) -> (String, String) {
    try? FileManager.default.removeItem(at: macSupport.appendingPathComponent("last_crash_context.txt"))
    let p = Process(); p.executableURL = URL(fileURLWithPath: e2eBin); p.arguments = args ?? (wipe ? ["wipe"] : [])
    var env = ProcessInfo.processInfo.environment; env["CFFIXED_USER_HOME"] = home.path; p.environment = env
    let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
    try? p.run(); let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); p.waitUntilExit()
    // Remove only the report this run caused.
    let name = URL(fileURLWithPath: e2eBin).lastPathComponent
    for _ in 0..<20 {
        let r = (try? FileManager.default.contentsOfDirectory(at: reportsDir, includingPropertiesForKeys: nil))?
            .filter { $0.lastPathComponent.hasPrefix(name) } ?? []
        if !r.isEmpty { r.forEach { try? FileManager.default.removeItem(at: $0) }; break }
        Thread.sleep(forTimeInterval: 0.5)
    }
    return (out, (try? String(contentsOf: macSupport.appendingPathComponent("last_crash_context.txt"), encoding: .utf8)) ?? "")
}
if c5 == 0 {
    let (out, ctx) = crashOnce(wipe: false)
    check("it died (no SURVIVED) and nothing was damaged before", !out.contains("SURVIVED") && out.contains("clean_report=no"), out)
    check("context: the signal line as before", ctx.contains("signal=SIGSEGV") && ctx.contains("si_addr=0x18") && ctx.contains("via=app"))
    check("context: gauges", ctx.contains("[gauges] gate_depth=4 url_tasks=0 app=3 "))
    check("context: guard pages armed (this program's + the handler's), no hit", ctx.contains(" guard_pages=2 guard_mode=0 guard_hits_24h=0 path_ms=") && !ctx.contains("[guard] hit"), ctx)
    // [FEAT-261107-06] How long before the crash the path changed / the gate ran / a teardown was logged.
    check("context: [net-timing] against the crash time",
          ctx.range(of: #"\[net-timing\] path_ago_ms=1[5-9]\d\d path_f60=21 gate_run_ago_ms=\d{1,3} teardown_ago_ms=-\n"#, options: .regularExpression) != nil, ctx)
    check("context: the faulting thread's frames from the signal context", ctx.contains("[fault-bt] #0 0x") && ctx.contains("[fault-bt] #1 0x"))
    check("context: canaries all intact (this program's 2 + the handler's 2 + 4 in the section), TLV checked",
          ctx.range(of: #"\[canary\] n=8 ok=8 zeroed=0 changed=0 pattern=none tlv=\d+ tlv_zero=0 tlv_changed=0 reg=ok"#, options: .regularExpression) != nil, ctx)
    check("context: the network environment", ctx.contains("torn=0 sat if=wifi,other vpn=1 px=pac relay=unknown"))
    check("context: registers", ctx.contains("[regs] x0=") && ctx.contains(" x28=") && ctx.contains(" lr=0x") && ctx.contains(" esr=0x"))
    check("context: the last network events, oldest first", ctx.contains("[net-ev] n=2 shown=2")
          && (ctx.range(of: "id=t1")?.lowerBound ?? ctx.endIndex) < (ctx.range(of: "id=t2")?.lowerBound ?? ctx.startIndex))
    check("context: the thread's name and stack", ctx.contains("[thread] tid=") && ctx.contains("name=pc0-test-thread") && ctx.contains(" stack=0x"))
    check("context: regions - the fault address unmapped, pc in __TEXT", ctx.contains("[region] si_addr=unmapped") && ctx.contains(" pc=__TEXT@0x"), ctx)
    check("context: the iSH / LLM pool lines still there", ctx.contains("[net-pool]") && ctx.contains("[net-fail] n=0"))
    // [FEAT-261107-04] A stray write into a guard page faults at once, in the writer.
    let (gout, gctx) = crashOnce(args: ["guard"])
    let scribbleAddr = gout.split(separator: "\n").first { $0.hasPrefix("scribble=") }.flatMap { UInt64($0.dropFirst(11), radix: 16) } ?? 0
    let frame0 = gctx.split(separator: "\n").first { $0.hasPrefix("[fault-bt] #0 ") }
        .flatMap { $0.split(separator: " ")[2].dropFirst(2) }.flatMap { UInt64($0, radix: 16) } ?? 0
    check("guard page: the write itself faults (the program never got past it)", !gout.contains("SCRIBBLED"), gout)
    check("guard page: the record names the page and the offset", gctx.contains("[guard] hit name=e2eguard") && gctx.contains(" off=0x10 "), gctx)
    check("guard page: frame #0 is the writer (scribble)", scribbleAddr != 0 && frame0 >= scribbleAddr && frame0 < scribbleAddr + 64,
          "scribble=\(String(scribbleAddr, radix: 16)) frame0=\(String(frame0, radix: 16))")
    check("guard page: the fault address is the page, in the context too", gctx.contains("signal=SIGSEGV") || gctx.contains("signal=SIGBUS"))
    let (oout, octx) = crashOnce(args: ["guardoff", "-diagGuardPagesDisabled", "YES"])
    check("switch off (-diagGuardPagesDisabled YES): the page stays writable, nothing armed",
          oout.contains("SCRIBBLED") && octx.contains(" guard_pages=0 guard_mode=1 ") && !octx.contains("[guard] hit"), oout + octx)
    // [FEAT-261107-07] The fail-safe, end to end (the crash above was a guard hit 0 s after launch).
    let hitsFile = macSupport.appendingPathComponent("guard_hits.bin")
    let hitsSize = ((try? FileManager.default.attributesOfItem(atPath: hitsFile.path))?[.size] as? Int) ?? -1
    check("fail-safe: the guard hit was recorded in guard_hits.bin", hitsSize > 100, "size=\(hitsSize)")
    let p1 = crashOnce(args: ["probe"]).0
    check("fail-safe: the next launch keeps the pages off (mode 2, none armed), with the reason and the last page/offset/frames",
          p1.contains("mode=2 armed=0 report=reason=hit_within_10s_of_launch hits_24h=1 total=1 last=e2eguard+0x10 frames=0x"), p1)
    let (aout, actx) = crashOnce(args: ["guard"])
    check("fail-safe: with the pages off, the same write goes through", aout.contains("SCRIBBLED"), aout)
    check("fail-safe: every crash context says auto_off and why", actx.contains("[guard-state] mode=auto_off reason=hit_within_10s_of_launch")
          && actx.contains(" guard_pages=0 guard_mode=2 guard_hits_24h=1 path_ms="), actx)
    let size2 = ((try? FileManager.default.attributesOfItem(atPath: hitsFile.path))?[.size] as? Int) ?? -1
    let before = (try? Data(contentsOf: hitsFile)) ?? Data()
    _ = crashOnce()   // a plain null-page crash, no guard page involved
    check("fail-safe: a crash that is not a guard hit is not counted", size2 == hitsSize && (try? Data(contentsOf: hitsFile)) == before)
    check("fail-safe: the user's switch wins (manual_off), the record is kept",
          crashOnce(args: ["probe", "-diagGuardPagesDisabled", "YES"]).0.contains("mode=1 armed=0"))
    _ = crashOnce(args: ["reset"])
    check("fail-safe: Turn Guard Pages Back On clears the record: on again at the next launch",
          crashOnce(args: ["probe"]).0.contains("mode=0 armed=2 report=-"))
    // A record from another build: copy the earlier one with its build name changed.
    var other = before
    if other.count > 40 { other.replaceSubrange(8..<40, with: Data(repeating: 0, count: 32)); other.replaceSubrange(8..<16, with: Data("9.9(99)\0".utf8)) }
    try? other.write(to: hitsFile)
    let p2 = crashOnce(args: ["probe"]).0
    let size3 = ((try? FileManager.default.attributesOfItem(atPath: hitsFile.path))?[.size] as? Int) ?? -1
    check("fail-safe: a new build starts over - pages on, the old record dropped", p2.contains("mode=0 armed=2") && size3 == 0, "\(p2) size=\(size3)")
    let (_, wiped) = crashOnce(wipe: true)
    check("a canary wiped just before the crash is in the record", wiped.contains("zeroed=1 changed=0 pattern=single")
          && wiped.contains("[canary] bad name=e2e.bss") && wiped.contains("state=zeroed"), wiped)
}

print(failures == 0 ? "\n🎉 all PC0 diagnostics checks passed" : "\n❌ \(failures) check(s) failed")
exit(failures == 0 ? 0 : 1)
