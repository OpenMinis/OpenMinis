#!/usr/bin/env swift
// [T-crash-jetsam-not-tight]
//
// Tester report 2026-10-13 19:02 (iPhone18,2, iOS 27.2, 1.16 (1)) was filed as
// "Background Jetsam (high memory: 706MB)". The app had 2669 MB of headroom,
// no memory-pressure event all day, and had survived 946 MB earlier; it died
// 1 s after entering the app switcher and was relaunched 4 s later - the user
// swiped it away. The label came from "background + footprint >= 300 MB"
// alone.
//
// This compiles the shipping CrashTypeClassifier and BackgroundKillClassifier
// blocks from CrashReporter.swift and runs a table of cases, including the
// fields of the four reports from that tester.
//
// Run: swift CrashMemoryVerdictTests.swift
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let reporter = (try? String(contentsOf: iosRoot.appendingPathComponent("Diagnostics/CrashReporter.swift"), encoding: .utf8)) ?? ""

func block(_ name: String) -> String? {
    guard let b = reporter.range(of: "// BEGIN \(name)\n"),
          let e = reporter.range(of: "// END \(name)", range: b.upperBound..<reporter.endIndex) else { return nil }
    return String(reporter[b.upperBound..<e.lowerBound])
}
guard let classifier = block("CrashTypeClassifier"), let keepAlive = block("BackgroundKillClassifier") else {
    print("❌ CrashTypeClassifier / BackgroundKillClassifier block not found in CrashReporter.swift")
    exit(1)
}

let harness = #"""
import Foundation
var failures = 0
func check(_ label: String, _ cond: Bool, _ got: String = "") {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)\n       got: \(got)")
    if !cond { failures += 1 }
}
typealias I = CrashTypeClassifier.Input

print("▶️  Luca's four reports")
// 10-07 / 10-08: builds before d292cea29 rewrote the marker with the NEW
// process (inactive, 16-18 MB). Same input, same label as before.
var r1007 = I(phase: "inactive"); r1007.memoryMB = 18; r1007.freeMB = 3357
let t1007 = CrashTypeClassifier.classify(r1007)
check("10-07 stays a plain foreground SIGKILL", t1007 == "⚠️ FOREGROUND CRASH (SIGKILL — app was in use)", t1007)

var r1009 = I(phase: "background"); r1009.memoryMB = 169; r1009.freeMB = 3206
r1009.hbFootprintMB = 259; r1009.hbAvailMB = 3116; r1009.governorWindow = 26.5; r1009.heartbeatCPU = 62
r1009.activeSessionCount = 1; r1009.bgTaskGrants = 1; r1009.bgSilentAudioLeg = false
let t1009 = CrashTypeClassifier.classify(r1009)
check("10-09 (no keep-alive field on that build) is not Jetsam and stays undetermined",
      !t1009.contains("Jetsam") && t1009.contains("cause undetermined") && t1009.contains("sessions=1"), t1009)

var r1013 = I(phase: "background"); r1013.memoryMB = 706; r1013.freeMB = 2669
r1013.hbFootprintMB = 706; r1013.hbAvailMB = 2669; r1013.heartbeatCPU = 13
r1013.runningShell = true; r1013.activeSessionCount = 2; r1013.bgTaskGrants = 2; r1013.bgSilentAudioLeg = false
r1013.bgTaskRemaining = 6.0
r1013.keepAlive = ["configured": true, "audioPlaying": false, "continued": true, "bgRemaining": 5]
let t1013 = CrashTypeClassifier.classify(r1013)
check("10-13 (706 MB, 2669 MB free, no pressure) is NOT labelled Jetsam", !t1013.contains("Jetsam"), t1013)
check("…it names the footprint, the headroom and what it cannot tell apart",
      t1013.contains("footprint 706 MB") && t1013.contains("memory not tight (free 2669 MB)")
      && t1013.contains("user swipe") && t1013.contains("shell=running"), t1013)

print("\n▶️  memory evidence decides Jetsam")
var low = I(phase: "background"); low.memoryMB = 900; low.freeMB = 380
check("background, free < 500 MB → Jetsam (high memory)",
      CrashTypeClassifier.classify(low) == "Background Jetsam (high memory: 900MB)", CrashTypeClassifier.classify(low))
var lowHB = I(phase: "background"); lowHB.memoryMB = 700; lowHB.freeMB = 2000; lowHB.hbAvailMB = 300
check("the heartbeat's newer, lower headroom counts too",
      CrashTypeClassifier.classify(lowHB).hasPrefix("Background Jetsam (high memory"), CrashTypeClassifier.classify(lowHB))
var staleLowMarker = I(phase: "background"); staleLowMarker.memoryMB = 700; staleLowMarker.freeMB = 300; staleLowMarker.hbAvailMB = 2400
check("an old low reading in the marker does not beat the newer, roomy heartbeat",
      !CrashTypeClassifier.classify(staleLowMarker).contains("Jetsam"), CrashTypeClassifier.classify(staleLowMarker))
var pressured = I(phase: "background"); pressured.memoryMB = 700; pressured.freeMB = 2000; pressured.memPressureAgoS = 40
check("a memory-pressure event shortly before → Jetsam",
      CrashTypeClassifier.classify(pressured).hasPrefix("Background Jetsam (high memory"), CrashTypeClassifier.classify(pressured))
var stalePressure = pressured; stalePressure.memPressureAgoS = 3600
check("a pressure event an hour earlier does not count",
      !CrashTypeClassifier.classify(stalePressure).contains("Jetsam"), CrashTypeClassifier.classify(stalePressure))
var smallTight = I(phase: "background"); smallTight.memoryMB = 120; smallTight.freeMB = 450
check("small footprint but system tight → Jetsam (system memory pressure)",
      CrashTypeClassifier.classify(smallTight) == "Background Jetsam (system memory pressure)", CrashTypeClassifier.classify(smallTight))
var idleBig = I(phase: "background"); idleBig.memoryMB = 650; idleBig.freeMB = 2500
let tIdleBig = CrashTypeClassifier.classify(idleBig)
check("idle, big but not tight → undetermined, not Jetsam, not 'normal reclaim'",
      tIdleBig.hasPrefix("Background termination — footprint 650 MB, memory not tight (free 2500 MB)"), tIdleBig)
var idleSmall = I(phase: "background"); idleSmall.memoryMB = 90; idleSmall.freeMB = 2500
check("idle, small, not tight → normal reclaim (unchanged)",
      CrashTypeClassifier.classify(idleSmall) == "Background Termination (idle app reclaimed — normal)", CrashTypeClassifier.classify(idleSmall))

print("\n▶️  foreground uses the same rule")
var fgTight = I(phase: "active"); fgTight.memoryMB = 1200; fgTight.freeMB = 200
check("foreground, high and tight → FOREGROUND CRASH (high memory)",
      CrashTypeClassifier.classify(fgTight) == "⚠️ FOREGROUND CRASH (high memory: 1200MB)", CrashTypeClassifier.classify(fgTight))
var fgLoose = I(phase: "inactive"); fgLoose.memoryMB = 706; fgLoose.freeMB = 2669
let tFgLoose = CrashTypeClassifier.classify(fgLoose)
check("foreground, high but not tight → SIGKILL with the footprint, not 'high memory'",
      tFgLoose.hasPrefix("⚠️ FOREGROUND CRASH (SIGKILL — app was in use") && !tFgLoose.contains("high memory")
      && tFgLoose.contains("memory not tight (free 2669 MB)"), tFgLoose)
var fgShell = fgTight; fgShell.runningShell = true
check("foreground with a shell running keeps its own label (unchanged order)",
      CrashTypeClassifier.classify(fgShell) == "⚠️ FOREGROUND CRASH during shell execution", CrashTypeClassifier.classify(fgShell))

print("\n▶️  earlier branches keep precedence")
var cpu = I(phase: "background"); cpu.governorWindow = 41; cpu.heartbeatCPU = 95; cpu.memoryMB = 900; cpu.freeMB = 100
check("CPU limit (governor) beats a tight-memory Jetsam",
      CrashTypeClassifier.classify(cpu).hasPrefix("Background CPU limit kill (likely)"), CrashTypeClassifier.classify(cpu))
var cpu80 = I(phase: "background"); cpu80.heartbeatCPU = 85; cpu80.memoryMB = 900; cpu80.freeMB = 100
check("CPU ≥ 80% → possible CPU kill",
      CrashTypeClassifier.classify(cpu80).hasPrefix("Background CPU limit kill (possible)"), CrashTypeClassifier.classify(cpu80))
var timeLost = I(phase: "background"); timeLost.memoryMB = 900; timeLost.freeMB = 100
timeLost.keepAlive = ["configured": true, "audioPlaying": false, "continued": false, "bgRemaining": 4,
                      "audioInterruption": "began", "audioInterruptionAgoS": 40]
check("background time ran out beats Jetsam",
      CrashTypeClassifier.classify(timeLost).hasPrefix("Background time ran out (likely)"), CrashTypeClassifier.classify(timeLost))
var task = I(phase: "background"); task.bgTaskRemaining = 3; task.memoryMB = 900; task.freeMB = 100
check("bgTask timeout beats Jetsam",
      CrashTypeClassifier.classify(task).hasPrefix("Background Task Timeout"), CrashTypeClassifier.classify(task))
check("unknown phase stays Unknown Termination",
      CrashTypeClassifier.classify(I(phase: "?")) == "Unknown Termination")

// [GH #460] 10-22 02:36:45 (1.16 (8)): last heartbeat 87% CPU in the
// background, but the res samples went on to 02:37:19 - the main thread was
// blocked in snapshotMinisFiles, and the same run died 10 s after the user
// came back. Not a CPU kill.
var stuck = I(phase: "background"); stuck.heartbeatCPU = 87; stuck.mainSilentS = 34
check("main silent 34 s beats the 87% CPU verdict",
      CrashTypeClassifier.classify(stuck).hasPrefix("Main thread stuck (likely watchdog kill)"), CrashTypeClassifier.classify(stuck))
var stuckFG = I(phase: "active"); stuckFG.runningShell = true; stuckFG.mainSilentS = 40
check("…and in the foreground it says so too",
      CrashTypeClassifier.classify(stuckFG).hasPrefix("⚠️ FOREGROUND CRASH (main thread stuck"), CrashTypeClassifier.classify(stuckFG))
var beat = I(phase: "background"); beat.heartbeatCPU = 87; beat.mainSilentS = 9
check("one late beat (9 s) is not stuck",
      CrashTypeClassifier.classify(beat).hasPrefix("Background CPU limit kill (possible)"), CrashTypeClassifier.classify(beat))
let rendered = """
crumbs v1 pid=92315 launchMs=1792607013118 events=156
[page] 1792607479339 chat:feefaf3d
[res] 1792607839236 fp=224MB vm=456281MB thr=22 gp=4 gmem=0MB why=tick
154 1792607824156 res fp=224MB vm=456282MB thr=23 gp=4 gmem=0MB why=tick
151 1792607788169 tool.start shell_execute
155 1792607839236 res fp=224MB vm=456281MB thr=22 gp=4 gmem=0MB why=tick
"""
check("last res sample read from a rendered breadcrumbs file",
      CrashTypeClassifier.lastResSampleMs(rendered) == 1792607839236, "\(String(describing: CrashTypeClassifier.lastResSampleMs(rendered)))")
check("no res lines → nil", CrashTypeClassifier.lastResSampleMs("crumbs v1\n1 2 life active") == nil)

exit(failures == 0 ? 0 : 1)
"""#

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("crash-verdict-\(getpid())")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let main = tmp.appendingPathComponent("main.swift")
try! (keepAlive + "\n" + classifier + "\n" + harness).write(to: main, atomically: true, encoding: .utf8)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
p.arguments = ["swift", main.path]
try! p.run(); p.waitUntilExit()

var failures = p.terminationStatus == 0 ? 0 : 1
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if !cond { failures += 1 }
}
print("\n▶️  wiring (source guards)")
check("the launch classification goes through CrashTypeClassifier.classify",
      reporter.contains("let crashType = CrashTypeClassifier.classify("))
check("the heartbeat records memory-pressure events",
      reporter.contains("hb[\"memPressureAgoS\"]") && reporter.contains("MemoryPressureRecorder.shared.start()"))
check("an undetermined report carries the 'cannot tell apart' note",
      reporter.contains("cannot tell them apart"))
check("the launch classification measures main-thread silence from the breadcrumbs",
      reporter.contains("classifierInput.mainSilentS = Int(Double(lastRes) / 1000 - hbAt)"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
