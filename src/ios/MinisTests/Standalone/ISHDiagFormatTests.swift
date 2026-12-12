#!/usr/bin/env swift
// [FEAT-261027-15] The always-on iSH probe log (diag-probes.log): counter
// text from kernel/diag.c turned into deltas, the network failure tally and
// the launch line about the previous run.
//
//   [1] parse / delta: gauges as values, counters as growth, nothing when
//       nothing moved, junk tokens skipped
//   [2] network: domain shortened, handshake codes recognised, no host
//   [3] launch line and the crashed-thread verdict from the crash context
//   [4] source guards: hooks compile out without the probes, the crash handler
//       writes after the context, the borrow brackets close on every path
//
// Run: swift ISHDiagFormatTests.swift   (needs swiftc)
import Foundation

var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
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

let sampler = source("Diagnostics/ResourceSampler.swift")
guard let block = between(sampler, "// BEGIN ISHDiagFormat", "// END ISHDiagFormat") else {
    print("❌ ISHDiagFormat block not found"); exit(1)
}

let harness = """
import Foundation
\(block)
var fails = 0
func CHECK(_ label: String, _ ok: Bool) { print("  \\(ok ? "✅" : "❌") \\(label)"); if !ok { fails += 1 } }

print("[1] parse / delta")
let a = ISHDiagFormat.parse("procs=3 peak_procs=5 node=1 peak_node=2 execs=10 unmap_calls=4 junk x=y =3 mem_changed=-1\\n")
CHECK("parses key=integer pairs, skips junk", a["procs"] == 3 && a["execs"] == 10 && a["x"] == nil && a["mem_changed"] == -1 && a.count == 7)
let b = ISHDiagFormat.parse("procs=3 peak_procs=6 node=0 peak_node=2 execs=14 unmap_calls=4 mem_changed=-1 valve_leaked=2")
CHECK("gauges as values when changed, counters as growth, unchanged left out",
      ISHDiagFormat.delta(old: a, new: b) == "execs=+4 node=0 peak_procs=6 valve_leaked=+2")
CHECK("nothing moved: empty", ISHDiagFormat.delta(old: b, new: b).isEmpty)
CHECK("first snapshot: every counter from zero",
      ISHDiagFormat.delta(old: [:], new: ["execs": 2, "procs": 0]) == "execs=+2 procs=0")

print("[2] network")
CHECK("domains shortened", ISHDiagFormat.netKey(domain: NSURLErrorDomain, code: -1005) == "url-1005"
      && ISHDiagFormat.netKey(domain: "kCFErrorDomainCFNetwork", code: 310) == "cf310"
      && ISHDiagFormat.netKey(domain: "com.example.private", code: 1) == "other1")
CHECK("TLS handshake codes", ISHDiagFormat.isHandshake(domain: NSURLErrorDomain, code: -1200)
      && ISHDiagFormat.isHandshake(domain: NSURLErrorDomain, code: -1206)
      && ISHDiagFormat.isHandshake(domain: NSOSStatusErrorDomain, code: -9806))
CHECK("…and not others", !ISHDiagFormat.isHandshake(domain: NSURLErrorDomain, code: -1005)
      && !ISHDiagFormat.isHandshake(domain: NSURLErrorDomain, code: -1199)
      && !ISHDiagFormat.isHandshake(domain: NSURLErrorDomain, code: -1207))
CHECK("net line: sorted counts, handshakes, most guest processes",
      ISHDiagFormat.netLine(counts: ["url-1200": 1, "url-1005": 3], handshakes: 1, handshakeProcsMax: 4)
        == "net url-1005=3 url-1200=1 hs=1 hs_procs_max=4")
CHECK("no failures: no net line", ISHDiagFormat.netLine(counts: [:], handshakes: 0, handshakeProcsMax: 0).isEmpty)

print("[2b] previous crash lines (FEAT-261030-03)")
let ctx = "signal=SIGABRT sig=6 thread=9 via=app\\n[ish-diag] thread=9 in_kernel=no\\n[net-pool] acq=12 hit=10 req_fail=1 size=1 inuse=0\\n[net-fail] n=1 shown=1\\n[net-fail] time=1793341730 req=0a3f try=1 err=url-1005 sess=reuse uses=3 age=63.25 total=19.35 pooled=0 s=1a2b3c torn=0\\n"
let pl = ISHDiagFormat.previousCrashLines(context: ctx)
CHECK("signal, pool counters and recent failures, prefixed; the iSH lines left out",
      pl.count == 4 && pl.allSatisfy { $0.hasPrefix("prev_crash ") } && pl[0] == "prev_crash signal=SIGABRT sig=6 thread=9 via=app"
      && pl[3].contains(" req=0a3f ") && !pl.contains { $0.contains("[ish-diag]") })
CHECK("no context: nothing", ISHDiagFormat.previousCrashLines(context: "").isEmpty)

print("[3] launch line")
let run = ISHDiagFormat.LastRun(build: "1.16(12)", os: "iOS 27.0.1", machine: "iPhone18,2", startedAt: 1000, lastAt: 4600,
                                counters: ["node_default": 7, "node_jitless": 0, "peak_procs": 11, "peak_node": 7],
                                aot: true, thermal: 2)
CHECK("previous run summarised",
      ISHDiagFormat.launchLine(previous: run, abnormal: true, crashedInKernel: "no")
        == "launch prev_build=1.16(12) prev_os=iOS 27.0.1 machine=iPhone18,2 abnormal=true crash_thread_in_kernel=no ran_s=3600 node_default=7 node_jitless=0 aot=true peak_procs=11 peak_node=7 thermal=2")
CHECK("no previous run", ISHDiagFormat.launchLine(previous: nil, abnormal: false, crashedInKernel: "n/a") == "launch prev=none abnormal=false")
let ctxNo = "sig=6 ...\\n[ish-diag] thread=\\"sh-7894\\" tid=1 role=app in_kernel=no borrow_depth=0\\n[ish-diag] procs=3\\n"
let ctxYes = "[ish-diag] thread=\\"sh-7854\\" tid=2 role=app in_kernel=yes borrow_depth=1\\n"
CHECK("crash thread verdict from the context", ISHDiagFormat.crashedInKernel(context: ctxNo) == "no"
      && ISHDiagFormat.crashedInKernel(context: ctxYes) == "yes"
      && ISHDiagFormat.crashedInKernel(context: "sig=6\\n") == "n/a")
print("[3b] snapshot sections  [FEAT-261027-20]")
CHECK("ish and pool sections, then net",
      ISHDiagFormat.snapshotLine(reason: "5min", thermal: 1, ish: "execs=+4", pool: "acq=+12 hit=+10 size=1", net: "net url-1005=1 hs=0 hs_procs_max=0")
        == "snap why=5min thermal=1 ish: execs=+4 | pool: acq=+12 hit=+10 size=1 | net url-1005=1 hs=0 hs_procs_max=0")
CHECK("a section that did not move is left out",
      ISHDiagFormat.snapshotLine(reason: "background", thermal: 0, ish: "", pool: "acq=+1 hit=+1", net: "")
        == "snap why=background thermal=0 pool: acq=+1 hit=+1")
CHECK("nothing moved: no line", ISHDiagFormat.snapshotLine(reason: "5min", thermal: 0, ish: "", pool: "", net: "") == nil)
CHECK("pool gauges shown as values",
      ISHDiagFormat.delta(old: ["acq": 3, "size": 1, "inuse": 0], new: ["acq": 5, "size": 1, "inuse": 2]) == "acq=+2 inuse=2")
let encoded = try! JSONEncoder().encode(run)
CHECK("last run round-trips", (try? JSONDecoder().decode(ISHDiagFormat.LastRun.self, from: encoded)) == run)
exit(fails == 0 ? 0 : 1)
"""

print("[1–3] ISHDiagFormat")
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ish-diag-\(UUID().uuidString)")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }
let src = tmp.appendingPathComponent("main.swift"), bin = tmp.appendingPathComponent("h").path
try? harness.write(to: src, atomically: true, encoding: .utf8)
let (cc, ccOut) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", bin])
check("format block compiles standalone", cc == 0)
if cc != 0 { print(ccOut) } else {
    let (status, out) = run(bin, [])
    print(out, terminator: "")
    check("format checks all pass", status == 0 && !out.contains("❌"))
}

print("[4] source guards")
let handler = source("Diagnostics/CrashSignalHandler.m")
check("probes built in only when iSH's headers have them",
      handler.contains("#if __has_include(\"kernel/diag.h\")") && handler.contains("#define MINIS_ISH_DIAG 0"))
// [FEAT-261107-03] Both paths write one record (write_crash_record).
let signalPath = between(handler, "static void write_crash_record(", "\n}\n") ?? ""
func at(_ s: String) -> String.Index? { signalPath.range(of: s)?.lowerBound }
check("the crash handler writes the iSH lines after the context, before the stack",
      at("write_context(sig, info, ucontext, via);") != nil && at("write_ish_diag(fd, tlvDamaged);") != nil && at("capture_and_write_stack(sig);") != nil
      && at("write_context(sig, info, ucontext, via);")! < at("write_ish_diag(fd, tlvDamaged);")!
      && at("write_ish_diag(fd, tlvDamaged);")! < at("capture_and_write_stack(sig);")!
      && (between(handler, "static void crash_signal_handler(", "minis_signal_finish(sig, info, ucontext);\n}") ?? "")
        .contains("write_crash_record(sig, info, ucontext, \"app\");"))
check("…and for signals handed over by iSH's handler too",
      (between(handler, "void minis_crash_signal_record(", "}") ?? "").contains("write_crash_record(sig, info, ucontext, via);"))
let executor = source("iSH/ISHShellExecutor.m")
let spawn = between(executor, "struct task *saved_current = current;", "// Register context") ?? ""
check("every restore of current in the spawn path closes the borrow",
      spawn.components(separatedBy: "current = saved_current;").count - 1
        == spawn.components(separatedBy: "minis_ish_diag_borrow_end();").count - 1
      && spawn.components(separatedBy: "current = saved_current;").count - 1 >= 8
      && spawn.contains("minis_ish_diag_borrow_begin();"))
let kernel = source("iSH/ISHKernel.m")
check("ISHKernel's lent scopes close on every return (cleanup attribute)",
      kernel.components(separatedBy: "int diagBorrow __attribute__((cleanup(diag_borrow_scope_end))) = diag_borrow_scope_begin();").count - 1 == 2)
check("network failures are counted by domain and code only",
      source("Agent/Network/NetTrail.swift").contains("ISHDiagLog.shared.noteNetworkFailure(error)")
      && { let code = block.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
           return !code.contains(".host") && !code.contains("URL(") && !code.contains(".url") && !code.contains("absoluteString") }())
check("the pool section comes from the same counters the crash handler writes, with or without iSH probes",
      sampler.contains("let pool = ISHDiagFormat.parse(minis_netpool_counters())")
      && sampler.contains("let now = minis_ish_diag_counters().map(ISHDiagFormat.parse) ?? [:]")
      && !sampler.contains("guard minis_ish_diag_counters() != nil else { return }"))
check("[FEAT-261030-03] the launch writes the previous crash's pool lines after the launch line",
      sampler.contains("let crashLines = ISHDiagFormat.previousCrashLines(context: context)")
      && sampler.contains("self.append(line)\n            for l in crashLines { self.append(l) }"))
check("the probe log is part of the Crash Diagnostics export",
      source("Diagnostics/CrashDiagnostics.swift").contains("ISHDiagLog.logURL"))

print(failures == 0 ? "\n✅ ALL PASSED" : "\n❌ \(failures) FAILED")
exit(failures == 0 ? 0 : 1)
