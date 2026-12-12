#!/usr/bin/env swift
// [FIX-261030-14] The composer's VoiceOver-only landing strip appears only
// while VoiceOver runs. Debug builds also accept MINIS_UITEST_FORCE_VOICEOVER=1
// so the UI tests (VoiceOver cannot run in the Simulator) can switch it on;
// Release builds must ignore that variable. Compiles the REAL
// composer-voiceover-runtime block of Views/Chat/ChatInputBar.swift twice,
// with and without -DDEBUG, and checks:
//   [1] the injection priority: system flag, forced flag, other values
//   [2] Release ignores the forced flag
//   [3] source guards: the strip is VoiceOver-gated, hit-test transparent,
//       labelled, in an overlay of the row's spacer, and the focus requests
//       use the same runtime check
//
// Run: swift ComposerVoiceOverRuntimeTests.swift   (needs swiftc)
import Foundation

let iosRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func source(_ rel: String) -> String {
    (try? String(contentsOf: iosRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let inputSrc = source("Views/Chat/ChatInputBar.swift")
guard let a = inputSrc.range(of: "// BEGIN composer-voiceover-runtime"),
      let b = inputSrc.range(of: "// END composer-voiceover-runtime") else {
    print("❌ composer-voiceover-runtime markers not found"); exit(1)
}
let block = String(inputSrc[a.lowerBound..<b.upperBound])

var guardFailures = 0
var guardPasses = 0
func guardCheck(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if cond { guardPasses += 1 } else { guardFailures += 1 }
}
func body(_ src: String, from start: String, length: Int) -> String {
    guard let r = src.range(of: start) else { return "" }
    return String(src[r.lowerBound...].prefix(length))
}
print("▶️  3. source guards")
let stripFull = body(inputSrc, from: "struct ComposerLandingStrip: View", length: 4000)
let strip = stripFull.components(separatedBy: "struct PastableTextView").first ?? ""
guardCheck("the strip's state starts from the runtime check",
           strip.contains("@State private var voiceOverRunning = ComposerVoiceOverRuntime.isRunning()"))
guardCheck("the strip follows VoiceOver turning on and off",
           strip.contains("UIAccessibility.voiceOverStatusDidChangeNotification")
           && strip.contains("voiceOverRunning = ComposerVoiceOverRuntime.isRunning()"))
guardCheck("the strip exists only while VoiceOver runs", strip.contains("if voiceOverRunning {"))
guardCheck("ordinary touches pass through the strip", strip.contains(".allowsHitTesting(false)"))
guardCheck("the strip is labelled, hinted, activatable and identified",
           strip.contains(".accessibilityLabel(Text(\"Message field\"")
           && strip.contains(".accessibilityHint(Text(\"Double-tap to start typing\"")
           && strip.contains(".accessibilityAction { onActivate() }")
           && strip.contains(".accessibilityIdentifier(\"composerLandingStrip\")"))
guardCheck("the strip adds no UIKit view", !strip.contains("addSubview") && !strip.contains("UIViewRepresentable"))
let controls = source("Views/Chat/AIChatView/AIChatView+ComposerControls.swift")
let row = body(controls, from: "var inputBottomRow: AnyView", length: 1400)
guardCheck("the strip sits in an overlay of the row's spacer",
           row.contains("Spacer()\n") && row.contains(".overlay {\n                    // Captures the focus binding")
           && row.contains("ComposerLandingStrip(minHeight: Self.composerRowControlSize)"))
guardCheck("activating the strip focuses the composer through ComposerVoiceOverFocus",
           row.contains("focus.wrappedValue = true")
           && row.contains("ComposerVoiceOverFocus.request(sessionId: vm.sessionId, activation: true)"))
let request = body(inputSrc, from: "static func request(sessionId: String?, activation: Bool = false)", length: 300)
guardCheck("focus requests use the same runtime check", request.contains("guard ComposerVoiceOverRuntime.isRunning() else { return }"))
for key in ["Message field", "Double-tap to start typing"] {
    let catalog = source("Localizable.xcstrings")
    let entry = body(catalog, from: "\"\(key)\" : {", length: 900)
    guardCheck("\"\(key)\" is translated (zh-Hans, zh-Hant)",
               entry.contains("\"zh-Hans\"") && entry.contains("\"zh-Hant\""))
}

let main = #"""
import Foundation
var passes = 0
var failures = 0
func check(_ label: String, _ cond: Bool) {
    print(cond ? "  ✅ \(label)" : "  ❌ \(label)")
    if cond { passes += 1 } else { failures += 1 }
}
let key = ComposerVoiceOverRuntime.forceEnvironmentKey
check("key is MINIS_UITEST_FORCE_VOICEOVER", key == "MINIS_UITEST_FORCE_VOICEOVER")
check("system on -> on", ComposerVoiceOverRuntime.isRunning(environment: [:], systemRunning: true))
check("system off, no flag -> off", !ComposerVoiceOverRuntime.isRunning(environment: [:], systemRunning: false))
check("system off, flag 0 -> off", !ComposerVoiceOverRuntime.isRunning(environment: [key: "0"], systemRunning: false))
check("system off, flag empty -> off", !ComposerVoiceOverRuntime.isRunning(environment: [key: ""], systemRunning: false))
check("system on, flag 0 -> still on", ComposerVoiceOverRuntime.isRunning(environment: [key: "0"], systemRunning: true))
check("default arguments read the process and the system flag (off here)",
      ComposerVoiceOverRuntime.isRunning() == (ProcessInfo.processInfo.environment[key] == "1" && DEBUG_BUILD))
#if DEBUG
let DEBUG_BUILD = true
check("Debug: flag 1 forces on", ComposerVoiceOverRuntime.isRunning(environment: [key: "1"], systemRunning: false))
#else
let DEBUG_BUILD = false
check("Release: flag 1 is ignored", !ComposerVoiceOverRuntime.isRunning(environment: [key: "1"], systemRunning: false))
#endif
print("RESULT pass=\(passes) fail=\(failures)")
exit(failures == 0 ? 0 : 1)
"""#
// Stand-in for UIKit's flag: the block's default argument reads it.
let stub = "import Foundation\nenum UIAccessibility { static var isVoiceOverRunning: Bool { false } }\n"

let dir = FileManager.default.temporaryDirectory.appendingPathComponent("composer-vo-runtime-\(getpid())")
try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: dir) }
let files: [(String, String)] = [("Runtime.swift", stub + block), ("main.swift", main)]
for (n, c) in files { try! c.write(to: dir.appendingPathComponent(n), atomically: true, encoding: .utf8) }

func run(_ exe: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    try! p.run()
    p.waitUntilExit()
    return p.terminationStatus
}
var allPassed = true
for (name, flags) in [("1-2. Debug build", ["-DDEBUG"]), ("1-2. Release build", [])] {
    print("▶️  \(name)")
    let bin = dir.appendingPathComponent("t\(flags.count)").path
    let compile = run("/usr/bin/xcrun", ["swiftc", "-target", "arm64-apple-macos15"] + flags
                      + files.map { dir.appendingPathComponent($0.0).path } + ["-o", bin])
    guard compile == 0 else { print("❌ compile failed"); exit(1) }
    if run(bin, []) != 0 { allPassed = false }
}
print("GUARDS pass=\(guardPasses) fail=\(guardFailures)")
exit(allPassed && guardFailures == 0 ? 0 : 1)
