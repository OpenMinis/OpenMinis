#!/usr/bin/env swift
// [T-shortcut-speech-mode] OpenMinis#463: the Shortcuts actions get a
// "Read Replies" choice — Automatic (follow the app's Read replies switch, the
// old behaviour), Off (this run is not spoken), On (this run is spoken even
// with the switch off). The choice belongs to one prompt's turn and must never
// touch the persisted global switch.
//
//   [1] the shipping TurnSpeechGate block (BEGIN/END in
//       Agent/Chat/AIChatViewModel+Speech.swift), compiled standalone:
//       the full mode × switch × mute × capture table, and how a queued batch
//       picks its mode
//   [2] source guards: every speech path goes through the gate, the choice is
//       scoped to one turn, queued prompts carry their own, the global switch
//       is never written, and all four intents expose and pass the parameter
//
// Run: swift ShortcutSpeechModeTests.swift   (needs swiftc)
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

let speech = source("Agent/Chat/AIChatViewModel+Speech.swift")
let sse = source("Agent/Chat/AIChatViewModel+SSEStream.swift")
let vmFile = source("Agent/Chat/AIChatViewModel.swift")
let prog = source("Agent/Chat/AIChatViewModel+ProgrammaticPrompt.swift")
let player = source("Providers/Voice/VoiceOutputPlayer.swift")
let intents = ["SendPromptIntent", "QuickTaskIntent", "FollowUpSessionIntent", "AskMinisIntent"]
    .map { ($0, source("Agent/Intents/\($0).swift")) }

print("[1] decision table")
if let block = between(speech, "// BEGIN TurnSpeechGate", "// END TurnSpeechGate") {
    // The harness prints `R <name> <0|1>` for every case.
    let harness = #"""
    import Foundation
    \#(block)

    for mode in [TurnSpeechOverride.auto, .off, .on] {
        for g in [false, true] { for m in [false, true] { for c in [false, true] {
            let v = TurnSpeechGate.canSpeak(mode, globalEnabled: g, muted: m, capturing: c)
            print("R can.\(mode.rawValue).g\(g ? 1 : 0)m\(m ? 1 : 0)c\(c ? 1 : 0) \(v ? 1 : 0)")
        }}}
        for g in [false, true] {
            print("R want.\(mode.rawValue).g\(g ? 1 : 0) \(TurnSpeechGate.wantsSpeech(mode, globalEnabled: g) ? 1 : 0)")
        }
    }
    func batch(_ name: String, _ modes: [TurnSpeechOverride]) {
        print("R batch.\(name) \(TurnSpeechOverride.forBatch(modes).rawValue)")
    }
    batch("on", [.on])
    batch("off", [.off])
    batch("auto", [.auto])
    batch("on_on", [.on, .on])
    batch("off_user", [.off, .auto])
    batch("on_off", [.on, .off])
    batch("empty", [])
    """#
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("speechmode-\(getpid())")
    try? FileManager.default.removeItem(at: dir)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let src = dir.appendingPathComponent("main.swift"), exe = dir.appendingPathComponent("h")
    try! harness.write(to: src, atomically: true, encoding: .utf8)
    let (cs, cout) = run("/usr/bin/xcrun", ["swiftc", src.path, "-o", exe.path])
    check("block compiles standalone", cs == 0)
    if cs != 0 { print(cout) }
    let (rs, out) = cs == 0 ? run(exe.path, []) : (-1, "")
    check("harness ran", rs == 0)
    var r: [String: String] = [:]
    for line in out.split(separator: "\n") where line.hasPrefix("R ") {
        let kv = line.dropFirst(2).split(separator: " ", maxSplits: 1).map(String.init)
        if kv.count == 2 { r[kv[0]] = kv[1] }
    }

    // Automatic == the pre-#463 rule: isEnabled && !isMuted && !isCapturing.
    var autoMatchesOld = true, offNeverSpeaks = true, onIgnoresSwitchOnly = true
    for g in [0, 1] { for m in [0, 1] { for c in [0, 1] {
        let key = "g\(g)m\(m)c\(c)"
        let old = (g == 1 && m == 0 && c == 0) ? "1" : "0"
        if r["can.auto.\(key)"] != old { autoMatchesOld = false }
        if r["can.off.\(key)"] != "0" { offNeverSpeaks = false }
        let onExpected = (m == 0 && c == 0) ? "1" : "0"
        if r["can.on.\(key)"] != onExpected { onIgnoresSwitchOnly = false }
    }}}
    check("Automatic gives exactly the old canSpeakNow for all 8 switch/mute/capture states", autoMatchesOld)
    check("Off never speaks (8 states)", offNeverSpeaks)
    check("On speaks with Read replies off, but mute and capture still win (8 states)", onIgnoresSwitchOnly)
    check("On + switch off + not muted + not capturing → speaks", r["can.on.g0m0c0"] == "1")
    check("On while recording → silent (capture exclusivity kept)", r["can.on.g0m0c1"] == "0" && r["can.on.g1m0c1"] == "0")
    check("Off + switch on → silent", r["can.off.g1m0c0"] == "0")
    check("wantsSpeech: auto follows switch, off=false, on=true",
          r["want.auto.g0"] == "0" && r["want.auto.g1"] == "1"
          && r["want.off.g0"] == "0" && r["want.off.g1"] == "0"
          && r["want.on.g0"] == "1" && r["want.on.g1"] == "1")
    check("queued batch of one keeps its mode", r["batch.on"] == "on" && r["batch.off"] == "off" && r["batch.auto"] == "auto")
    check("queued batch with matching modes keeps it", r["batch.on_on"] == "on")
    check("Shortcut 'off' delivered with a typed follow-up → auto (typed message not silenced)", r["batch.off_user"] == "auto")
    check("conflicting modes → auto", r["batch.on_off"] == "auto")
    check("empty batch → auto", r["batch.empty"] == "auto")
} else {
    check("// BEGIN TurnSpeechGate block present in AIChatViewModel+Speech.swift", false)
}

print("[2] source guards")
let canSpeak = between(speech, "private var canSpeakNow: Bool {", "\n    }") ?? ""
check("canSpeakNow goes through TurnSpeechGate with the turn's override",
      canSpeak.contains("TurnSpeechGate.canSpeak(turnSpeechOverride,"))
let speakQueuedBody = between(speech, "func speakQueued(_ rawText: String) {", "\n    }") ?? ""
check("speakQueued is gated by canSpeakNow", speakQueuedBody.contains("guard canSpeakNow"))
check("cloud enqueue bypasses the persisted switch only for an 'on' turn",
      speakQueuedBody.contains("ignoreGlobalSwitch: turnSpeechOverride == .on"))
check("feedDynamicTTS (stream + end flush) is gated by canSpeakNow",
      (between(speech, "func feedDynamicTTS(", "// System path") ?? "").contains("guard canSpeakNow else"))
check("player keeps its global check unless told otherwise",
      player.contains("ignoreGlobalSwitch: Bool = false")
      && player.contains("guard ignoreGlobalSwitch || VoiceOutputPreferences.isEnabled"))
check("streaming TTS entry reads the per-turn decision, not the raw switch",
      sse.contains("let liveSpeak = await MainActor.run { self.turnWantsReplySpeech }")
      && !sse.contains("let liveSpeak = await MainActor.run { self.speakEnabled }"))
check("tool announcement is spoken through speakQueued (so it is gated)",
      sse.contains("self.speakQueued(Self.makeToolSpeech("))

let didSetEnd = between(vmFile, "turnWasSilentProgrammatic = programmaticSilentTurn", "publishContextUsage()") ?? ""
check("turn end (isProcessing → false) resets the choice to .auto", didSetEnd.contains("turnSpeechOverride = .auto"))
check("switching Read replies off mid-turn downgrades an 'on' turn (user asked for silence)",
      (between(vmFile, "voiceStateCancellable = VoiceOutputState.shared.$isEnabled", "deinit") ?? "")
        .contains("if self.turnSpeechOverride == .on { self.turnSpeechOverride = .auto }"))
let take = between(prog,"func removeQueueTake(_ take: QueueTake) -> [QueuedPrompt] {", "\n    }") ?? ""
check("delivering queued prompts sets the turn's mode from THOSE prompts",
      take.contains("turnSpeechOverride = TurnSpeechOverride.forBatch(")
      && take.contains("delivered.map { queuedSpeechOverrides[$0.id] ?? .auto }"))
check("taken / coalesced prompts drop their stored choice",
      take.contains("for id in taken { queuedSpeechOverrides.removeValue(forKey: id) }"))
let submit = between(prog, "func submitProgrammaticPrompt(", "// MARK: - Read-aloud choice for intent sends") ?? ""
check("a queued Shortcut prompt stores its choice by prompt id (running turn untouched)",
      submit.contains("queuedSpeechOverrides[queuedId] = speech"))
check("an idle Shortcut prompt applies its choice to the turn it starts",
      submit.contains("turnSpeechOverride = speech"))
check("a rejected idle send does not leave the choice armed",
      (between(submit, "guard isProcessing else {", "return .rejected(reason: reason)") ?? "").contains("turnSpeechOverride = .auto"))
let sendHelper = between(prog, "func send(overrideText text: String, attachments files: [InputAttachment] = [], speech: TurnSpeechOverride) {", "// MARK: - Preset first step") ?? ""
check("intent send helper never sets the choice on a busy session",
      sendHelper.contains("guard speech != .auto, !isProcessing else"))
check("intent send helper clears the choice when no turn started",
      sendHelper.contains("if !isProcessing { turnSpeechOverride = .auto }"))

// The global switch is persisted and stops all playback; #463 must not write it.
let newCode = [between(speech, "// BEGIN TurnSpeechGate", "// END TurnSpeechGate") ?? "", sendHelper, take]
check("new code never writes VoiceOutputState.isEnabled / speakEnabled / the preference",
      newCode.allSatisfy { !$0.contains("isEnabled =") && !$0.contains("speakEnabled =") })

for (name, src) in intents {
    check("\(name): optional 'Read Replies' parameter defaulting to .auto",
          src.contains("@Parameter(title: \"Read Replies\"") && src.contains("default: .auto)")
          && src.contains("var speechMode: ShortcutSpeechMode"))
    check("\(name): parameter listed under Show More", src.contains("\\.$speechMode"))
    check("\(name): choice is passed to the send", src.contains("speechMode.turnOverride"))
}
let sendPrompt = intents[0].1
check("AppEnum raw values are auto/off/on (stored in saved shortcuts)",
      sendPrompt.contains("enum ShortcutSpeechMode: String, AppEnum {\n    case auto\n    case off\n    case on"))

// [T-shortcut-speech-silence] With Read replies already off, closing or
// stopping the capsule changes nothing in `isEnabled`, so the sink above never
// fires: the capsule itself must drop a running "On" turn back to auto.
let resolver = source("Providers/Voice/VoiceProviderResolver.swift")
check("view model: silenceCurrentTurn drops an On turn to auto",
      speech.contains("func silenceCurrentTurn() {\n        if turnSpeechOverride == .on { turnSpeechOverride = .auto }"))
check("capsule stop silences the turn before stopping", (between(resolver, "func stop() {", "\n    }\n") ?? "")
      .contains("activeController?.silenceCurrentTurn()\n        if let c = activeController { c.stopSpeech() }"))
check("capsule close silences the turn even when isEnabled is already false", (between(resolver, "func disable() {", "\n    }\n") ?? "")
      .contains("activeController?.silenceCurrentTurn()\n        activeController?.disableSpeech(resetSpeed: false)"))
check("stopSpeech itself does NOT reset the choice (internal stops keep an On turn)",
      !(between(speech, "func stopSpeech()", "\n    }\n") ?? "x").contains("turnSpeechOverride"))
print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
