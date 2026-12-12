// [T-tts-rate-after-relaunch] The read-aloud capsule showed the saved speed
// (e.g. 1.5x) while replies were read at 1.0x; the first tap on the speed
// chip then went 1.0 -> 1.25, not 1.5 -> 2.0.
//
// Field log (iPhone, v1.16, 2026-10-17 17:13): read-aloud switched back on,
// plays #0-#4 at rate=1.00, then the first speed tap gave rate=1.25.
//
// Every engine reads the PERSISTED speed when a unit / utterance starts, while
// the capsule shows VoiceOutputState.speechSpeed, a copy pushed by the active
// chat VM. Two things let them drift apart:
//   1. Closing the capsule (VoiceOutputState.disable) reset the persisted speed
//      to 1.0 AFTER stopSpeech() had already pushed the old speed, and nothing
//      pushed the new one. The toolbar's off/on toggle, meanwhile, keeps the
//      speed ("resume last speed"), so the two "off" paths also disagreed.
//   2. A chat VM pushes its own `speechSpeed`, captured when it was created,
//      so a VM older than the last speed change pushed a stale value.
// And with no chat reading yet (right after a relaunch) the speed chip did
// nothing at all.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift TTSRateShownVsPlayedTests.swift`

import Foundation

var failures = 0
func check(_ label: String, _ actual: Bool, _ expected: Bool = true) {
    if actual == expected { print("  ✅ \(label)") }
    else { print("  ❌ \(label) — expected \(expected), got \(actual)"); failures += 1 }
}

let root = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
func src(_ rel: String) -> String {
    (try? String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)) ?? ""
}
let state = src("Providers/Voice/VoiceProviderResolver.swift")
let speech = src("Agent/Chat/AIChatViewModel+Speech.swift")
let player = src("Providers/Voice/VoiceOutputPlayer.swift")
check("sources found", !state.isEmpty && !speech.isEmpty && !player.isEmpty)

let steps: [Float] = [1.0, 1.25, 1.5, 2.0]
func next(_ s: Float) -> Float { steps[((steps.firstIndex(of: s) ?? 0) + 1) % steps.count] }

/// Port of prefs + VoiceOutputState + chat VMs, with the fix behind `fixed`.
final class World {
    let fixed: Bool
    var prefs: Float                       // VoiceOutputPreferences.speedMultiplier
    var shown: Float                       // VoiceOutputState.speechSpeed (capsule)
    var active: VM?
    init(saved: Float, fixed: Bool) { prefs = saved; shown = saved; self.fixed = fixed }
    final class VM {
        unowned let w: World
        var speed: Float
        init(_ w: World) { self.w = w; speed = w.prefs }
        func sync() {
            if w.fixed && speed != w.prefs { speed = w.prefs }
            w.shown = speed
        }
        func read() { w.active = self; sync() }
        func disable(resetSpeed: Bool) {
            sync()                                     // stopSpeech()
            if resetSpeed { w.prefs = 1.0; speed = 1.0; if w.fixed { sync() } }
        }
        func nextSpeed() { w.prefs = next(w.prefs); speed = w.prefs; sync() }
    }
    func closeCapsule() { active?.disable(resetSpeed: !fixed) }
    func tapSpeedChip() {
        if let a = active { a.nextSpeed(); return }
        if fixed { prefs = next(prefs); shown = prefs }
    }
    var played: Float { prefs }                        // engines read prefs per unit
}

print("\n▶️  1. close the capsule, turn read-aloud back on")
do {
    // Two chats open; chat A is reading when the capsule is closed, the next
    // reply after switching back on comes from chat B.
    let old = World(saved: 1.5, fixed: false)
    let a = World.VM(old), b = World.VM(old)
    a.read()
    old.closeCapsule()
    check("before: right after closing, the capsule still says 1.5, prefs say 1.0",
          old.shown == 1.5 && old.played == 1.0)
    b.read()                                           // next reply, chat B
    check("before: capsule shows 1.5 but replies play at 1.0 (the report)",
          old.shown == 1.5 && old.played == 1.0)
    old.tapSpeedChip()
    check("before: first tap goes 1.0 -> 1.25 (the field log)", old.played == 1.25)

    let w = World(saved: 1.5, fixed: true)
    let wa = World.VM(w), wb = World.VM(w)
    wa.read()
    w.closeCapsule()
    wb.read()
    check("after: the speed survives closing, shown == played == 1.5", w.shown == 1.5 && w.played == 1.5)
    w.tapSpeedChip()
    check("after: first tap goes 1.5 -> 2.0", w.played == 2.0 && w.shown == 2.0)

    // resetSpeed: true still exists on the protocol; if used, it is published.
    let r = World(saved: 1.5, fixed: true)
    let ra = World.VM(r), rb = World.VM(r)
    ra.read(); ra.disable(resetSpeed: true)
    check("after: an explicit reset is shown at once", r.shown == 1.0 && r.played == 1.0)
    rb.read()
    check("after: an older chat cannot push its stale 1.5 back", r.shown == 1.0 && r.played == 1.0)
}

print("\n▶️  1b. the user's exact repro (device log 2026-10-18 12:44-12:46)")
// 1. speed set to 1.5  2. capsule ✕ (disable, isEnabled=false, not mute)
// 3. turned back on from the composer button under the voice input
// 4. badge said 1.5x, play #267 logged rate=1.00.
// The reply after step 3 may come from the chat that was active (same VM) or
// from another one; the played rate must equal the shown speed either way.
do {
    for fixed in [false, true] {
        for sameChat in [true, false] {
            let w = World(saved: 1.0, fixed: fixed)
            let a = World.VM(w), b = World.VM(w)
            a.read(); a.nextSpeed(); a.nextSpeed()               // 1. 1.0 -> 1.5
            check("\(fixed ? "after" : "before"): set to 1.5 from the chip",
                  w.played == 1.5 && w.shown == 1.5)
            b.read(); w.active = a                                // B also caught up, A active
            w.closeCapsule()                                     // 2. ✕
            // 3. composer toggle: isEnabled = true, no speed code runs
            let badgeOnReopen = w.shown
            (sameChat ? a : b).read()                            // next reply
            let label = "\(fixed ? "after" : "before"), next reply from \(sameChat ? "the same" : "another") chat"
            if fixed {
                check("\(label): badge 1.5 on reopen", badgeOnReopen == 1.5)
                check("\(label): played rate == shown == 1.5", w.played == 1.5 && w.shown == 1.5)
            } else {
                check("\(label): badge 1.5 on reopen while 1.0 is persisted (the report)",
                      badgeOnReopen == 1.5 && w.played == 1.0)
            }
        }
    }
}
check("re-enabling needs no speed code: each new unit reads the persisted speed",
      player.contains("p.rate = VoiceOutputPreferences.speedMultiplier"))
check("enable/disable log carries persisted and shown speed",
      state.contains("speed=\\(VoiceOutputPreferences.speedMultiplier) shown=\\(speechSpeed)"))

print("\n▶️  2. a chat VM older than the last speed change")
do {
    for fixed in [false, true] {
        let w = World(saved: 1.0, fixed: fixed)
        let a = World.VM(w), b = World.VM(w)           // two chats open
        a.read(); a.nextSpeed(); a.nextSpeed()          // 1.0 -> 1.5 in chat A
        b.read()                                        // chat B starts reading
        if fixed { check("after: B shows the persisted 1.5", w.shown == 1.5 && w.played == 1.5) }
        else { check("before: B pushes its stale 1.0 while 1.5 plays", w.shown == 1.0 && w.played == 1.5) }
    }
}

print("\n▶️  3. speed chip with no chat reading yet (fresh launch)")
do {
    let old = World(saved: 1.0, fixed: false)
    old.tapSpeedChip()
    check("before: the tap does nothing", old.played == 1.0 && old.shown == 1.0)
    let w = World(saved: 1.0, fixed: true)
    w.tapSpeedChip()
    check("after: the tap cycles the persisted speed and the capsule", w.played == 1.25 && w.shown == 1.25)
}

print("\n▶️  4. source invariants")
check("capsule close keeps the speed",
      state.contains("activeController?.disableSpeech(resetSpeed: false)")
      && !state.contains("activeController?.disableSpeech(resetSpeed: true)"))
check("speed chip works without an active chat",
      state.contains("if let c = activeController { c.nextSpeechSpeed(); return }")
      && state.contains("VoiceOutputPreferences.speedMultiplier = next\n        VoiceOutputPlayer.shared.setRate(next)\n        speechSpeed = next"))
check("a VM pushes the persisted speed, not its own copy",
      speech.contains("let persisted = VoiceOutputPreferences.speedMultiplier\n        if speechSpeed != persisted { speechSpeed = persisted }"))
check("a speed reset is published",
      speech.contains("speechSpeed = 1.0\n            // stopSpeech() above synced the OLD speed; publish the reset one.\n            syncSpeechStateToGlobal()"))
check("cloud playback reads the persisted speed per unit",
      player.contains("p.enableRate = true\n            p.rate = VoiceOutputPreferences.speedMultiplier"))
check("System voice utterances read the persisted speed",
      speech.contains("let mult = VoiceOutputPreferences.speedMultiplier"))

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
