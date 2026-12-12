#!/usr/bin/env swift
// [T-ish-freeze-watch]
//
// Field case 2026-10-13 (1.16 (1), iPhone18,2): the iSH guest made no fork and
// no syscall from 18:32 for 30 minutes while shell spawns waited; nothing in
// the log said so, and the crash report could not either.
//
// 1. Builds and runs deps/ish/tests/regress/regress_freeze_watch.c (the
//    detector's decision table, against the shipping header).
// 2. Source guards on the app wiring: lock-free inputs, the tick before any
//    early return, the sampler-stall slot ticking before it samples, and the
//    heartbeat / report fields.
//
// Run: swift IshFreezeWatchWiringTests.swift
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let ishRoot = iosRoot.appendingPathComponent("../../deps/ish").standardized
func read(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
let kernelM = read(iosRoot.appendingPathComponent("iSH/ISHKernel.m"))
let executorM = read(iosRoot.appendingPathComponent("iSH/ISHShellExecutor.m"))
let resDiag = read(iosRoot.appendingPathComponent("Diagnostics/ResourceDiagnostics.swift"))
let reporter = read(iosRoot.appendingPathComponent("Diagnostics/CrashReporter.swift"))
let header = read(ishRoot.appendingPathComponent("kernel/freeze_watch.h"))
let calls = read(ishRoot.appendingPathComponent("kernel/calls.c"))

print("▶️  1. detector decision table (deps/ish regress test)")
let exe = FileManager.default.temporaryDirectory.appendingPathComponent("t_freeze_\(getpid())").path
let cc = Process()
cc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
cc.arguments = ["cc", "-O1", "-Wall", "-I", ishRoot.path, "-o", exe,
                ishRoot.appendingPathComponent("tests/regress/regress_freeze_watch.c").path]
try! cc.run(); cc.waitUntilExit()
check("regress_freeze_watch.c builds", cc.terminationStatus == 0)
if cc.terminationStatus == 0 {
    let run = Process(); run.executableURL = URL(fileURLWithPath: exe)
    let pipe = Pipe(); run.standardOutput = pipe
    try! run.run(); run.waitUntilExit()
    let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    print(out.split(separator: "\n").map { "     " + $0 }.joined(separator: "\n"))
    check("regress_freeze_watch.c: ALL PASSED", run.terminationStatus == 0 && out.contains("ALL PASSED"))
}

print("\n▶️  2. lock-free inputs")
check("detector constants: 3 min to enter, 5 min reminders",
      header.contains("#define ISH_FREEZE_ENTER_S 180") && header.contains("#define ISH_FREEZE_REMIND_S 300"))
check("the header takes no lock", !header.contains("lock("))
check("every syscall bumps a process-wide relaxed counter",
      calls.contains("atomic_fetch_add_explicit(&ish_guest_syscalls, 1, memory_order_relaxed);"))
let tickBody: String = {
    guard let s = kernelM.range(of: "static void freeze_watch_tick("),
          let e = kernelM.range(of: "static void cputop_tick(void) {", range: s.upperBound..<kernelM.endIndex) else { return "" }
    return String(kernelM[s.lowerBound..<e.lowerBound])
}()
check("freeze_watch_tick found", !tickBody.isEmpty)
check("a suspended app's gap does not read as a freeze or a silent sampler",
      header.contains("#define ISH_FREEZE_MIN_QUIET_SAMPLES 6")
      && header.contains("&& w->quiet_samples >= ISH_FREEZE_MIN_QUIET_SAMPLES")
      && tickBody.contains("now - g_freeze_prev_tick_ns > 3 * CPUTOP_INTERVAL_NS")
      && tickBody.contains("uint64_t since = last > g_freeze_resumed_ns ? last : g_freeze_resumed_ns;"))
check("…reads only atomics and the spawn clock (no pids_lock, no trylock)",
      !tickBody.contains("pids_lock") && !tickBody.contains("trylock")
      && tickBody.contains("atomic_load_explicit(&ish_guest_syscalls")
      && tickBody.contains("atomic_load_explicit(&ish_live_guest_procs")
      && tickBody.contains("ISHShellSpawnPendingSinceNs()"))
if let call = kernelM.range(of: "freeze_watch_tick(now, forks,"),
   let early = kernelM.range(of: "if (threads_kr != KERN_SUCCESS) return;") {
    check("the detector runs before cputop_tick's early return", call.lowerBound < early.lowerBound)
} else {
    check("cputop_tick wiring found", false)
}
check("every executeExecutable return path is counted (cleanup attribute)",
      executorM.contains("__attribute__((cleanup(spawn_pending_leave))) int spawnPending = spawn_pending_enter();"))

print("\n▶️  3. log lines")
check("entered / still / recovered lines, without command text",
      tickBody.contains("[iSH][FREEZE] no guest progress for")
      && tickBody.contains("[iSH][FREEZE] still frozen for")
      && tickBody.contains("[iSH][FREEZE] recovered after")
      // No guest comm / command text is read into these lines.
      && !tickBody.contains("->comm") && !tickBody.contains("->command"))
check("sampler stall: 2x period, reminder, and 'ticking again'",
      tickBody.contains("silent >= 2 * k_sampler_period_ns[i]")
      && tickBody.contains("[iSH][SAMPLER-STALL] %s silent for")
      && tickBody.contains("[iSH][SAMPLER-STALL] %s ticking again"))
if let note = resDiag.range(of: "ISHKernel.noteSamplerTick(0)"),
   let snap = resDiag.range(of: "let s = snapshot()") {
    check("PortMonitor ticks BEFORE it samples (a blocked snapshot reads as silent)", note.lowerBound < snap.lowerBound)
} else {
    check("PortMonitor tick wiring found", false)
}

print("\n▶️  4. heartbeat + report")
check("heartbeat writes iSHFrozenForSec / iSHGuestProcs",
      reporter.contains("hb[\"iSHFrozenForSec\"] = kernel.guestFrozenForSeconds()")
      && reporter.contains("hb[\"iSHGuestProcs\"] = kernel.liveGuestProcessCount()"))
check("the report's heartbeat section shows them",
      reporter.contains("FROZEN for \\(frozen) s"))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
