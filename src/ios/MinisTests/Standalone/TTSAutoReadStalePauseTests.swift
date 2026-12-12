// [T-tts-auto-read-silent] Automatic reply read-aloud was silent for the rest of
// the process.
//
// Field log (iPhone, v1.16, PID 4417, 2026-10-18): at 11:32:57 the app woke in
// the background with nothing being read; the one route change of the day read
// secondaryAudioShouldBeSilencedHint = true and latched an external-audio pause.
// No later route change or hint END ever came. From 12:20 every reply
// synthesized (#0-#41) and was held: one "TTS hold #0" line, no "TTS ▶︎ play",
// the queue only grew, and the UI said "reading" because the pause had latched
// while idle. T-tts-external-pause-stuck had fixed this for explicit read-aloud
// only; automatic reply read-aloud never re-checked the pause.
//
// Fix modelled here: a new reading (empty queue, no player) re-checks a pause
// left over from before it; held audio re-checks the live hint every few
// seconds; a pause that holds a reading is shown in the UI.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift TTSAutoReadStalePauseTests.swift`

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
let player = src("Providers/Voice/VoiceOutputPlayer.swift")
let coord = src("Providers/Voice/AudioSessionCoordinator.swift")
check("sources found", !player.isEmpty && !coord.isEmpty)

enum PauseKind { case none, hint, interruption }

/// Port of the coordinator latch + player gate, with the fix behind `fixed`.
final class Model {
    let fixed: Bool
    init(fixed: Bool) { self.fixed = fixed }
    var latch: PauseKind = .none
    var hintNow = false              // live secondaryAudioShouldBeSilencedHint
    var isPaused = false
    var reading = false
    var uiPaused = false
    var queue: [Int] = []
    var played: [Int] = []
    var playing = false

    func externalPause(_ kind: PauseKind) {
        guard latch == .none else { if kind == .interruption { latch = .interruption }; return }
        latch = kind; isPaused = true
        if reading { uiPaused = true }
    }
    func resumeAfterExternal() {
        guard latch != .none else { return }
        latch = .none; resume()
        if reading { uiPaused = false }
    }
    func resume() {
        latch = .none
        guard isPaused else { return }
        isPaused = false; pump()
    }
    @discardableResult func revalidate() -> Bool {
        guard latch == .hint, !hintNow else { return false }
        resumeAfterExternal(); return true
    }
    func userPause() { isPaused = true; if reading { uiPaused = true } }
    /// stopSession of a session whose unit is not playing: units go, isPaused stays.
    func stopSessionClearingAll() { queue.removeAll(); uiPaused = false }
    func enqueue(_ u: Int) {
        if fixed && isPaused && queue.isEmpty && !playing {
            switch latch {
            case .none: isPaused = false
            case .hint: revalidate()
            case .interruption: break
            }
        }
        reading = true
        queue.append(u); pump()
        if fixed && isPaused && latch != .none { uiPaused = true }
    }
    func recheckTick() { if fixed, isPaused, !queue.isEmpty { revalidate() } }
    func pump() { guard !isPaused else { return }; played += queue; queue.removeAll() }
}

print("\n▶️  1. the field case: hint latched while idle, never cleared")
do {
    let old = Model(fixed: false)
    old.externalPause(.hint)                     // 11:32:57 wake-up route change
    old.hintNow = false                          // the other audio is long gone
    for u in 0...5 { old.enqueue(u) }            // 12:20 replies
    check("before: nothing plays (the reported bug)", old.played.isEmpty && old.queue.count == 6)
    check("before: UI says reading, not paused", old.reading && !old.uiPaused)

    let m = Model(fixed: true)
    m.externalPause(.hint)
    m.hintNow = false
    for u in 0...5 { m.enqueue(u) }
    check("after: the new reading lifts the stale pause and plays", m.played == [0, 1, 2, 3, 4, 5])
    check("after: latch cleared, the next real pause is honoured", m.latch == .none)
    m.externalPause(.hint); m.hintNow = true
    m.enqueue(6)
    check("…a pause during a reading still holds", m.played.count == 6 && m.uiPaused)
}

print("\n▶️  2. outside audio really still active")
do {
    let m = Model(fixed: true)
    m.externalPause(.hint)
    m.hintNow = true                              // e.g. dictation in another app
    m.enqueue(1)
    check("a new reading stays held while the hint is set", m.played.isEmpty)
    check("…and the UI shows paused (resume button works)", m.uiPaused)
    m.recheckTick()
    check("recheck keeps holding while the hint is set", m.played.isEmpty)
    m.hintNow = false                             // ended, no notification
    m.recheckTick()
    check("recheck releases once the hint clears, without a signal", m.played == [1] && !m.uiPaused)
}

print("\n▶️  3. other leftovers")
do {
    let m = Model(fixed: true)
    m.reading = true
    m.userPause()                                 // between units: no player
    m.queue = [1, 2]                              // ready units being held
    m.enqueue(3)
    check("a user pause during a reading holds", m.played.isEmpty && m.queue == [1, 2, 3])
    m.stopSessionClearingAll()                    // new turn of that session
    m.enqueue(4)
    check("a user pause with nothing left to resume is dropped by the next reading", m.played == [4])

    let i = Model(fixed: true)
    i.externalPause(.interruption)
    i.enqueue(1)
    check("an interruption is not lifted by the hint check", i.played.isEmpty && i.uiPaused)
    i.resumeAfterExternal()                       // .ended
    check("…its .ended resumes", i.played == [1])

    let busy = Model(fixed: true)
    busy.externalPause(.hint); busy.hintNow = false
    busy.queue = [1]                              // a reading already held
    busy.enqueue(2)
    check("only a NEW reading triggers the check (held queue not empty)", busy.played.isEmpty)
    busy.recheckTick()
    check("…the held-audio recheck releases it", busy.played == [1, 2])
}

print("\n▶️  4. source invariants")
check("enqueue re-checks a pause when a new reading starts",
      player.contains("if isPaused && queue.isEmpty && player == nil {\n            liftStalePauseForNewReading()"))
check("the re-check runs before the unit is queued",
      (player.range(of: "liftStalePauseForNewReading()\n")?.lowerBound ?? player.endIndex)
      < (player.range(of: "queue.append(unit)")?.lowerBound ?? player.startIndex))
check("enqueue mirrors an outside pause into the UI",
      player.contains("if isPaused && AudioSessionPlatform.externalPauseKind != \"none\" {\n            VoiceOutputState.shared.reflectExternalPause(true)"))
check("held audio schedules the hint recheck", player.contains("scheduleHoldRecheck()\n            }\n            return"))
check("recheck stops when nothing is held",
      player.contains("guard isPaused, !queue.isEmpty, coordinator.externalPauseKind == \"hint\" else {"))
check("stopAll stops the recheck timer", player.contains("queue.removeAll()\n        holdRecheckTimer?.invalidate()"))
check("enqueue log carries the pause state", player.contains("paused=%@ est[") && player.contains("pauseStateLabel, secPerChar"))
check("play() returning false is a logged failure, not a silent stall",
      player.contains("guard p.play() else { throw") && player.contains("TTS play FAILED #"))
check("a stalled player is logged", player.contains("TTS stall #"))
check("decode errors advance the queue", player.contains("func audioPlayerDecodeErrorDidOccur("))
check("coordinator only revalidates hint pauses, from the live hint",
      coord.contains("guard pausedByExternalAudio, !externalPauseFromInterruption else { return false }\n        guard !AVAudioSession.sharedInstance().secondaryAudioShouldBeSilencedHint else { return false }"))
check("interruptions are tagged", coord.contains("pauseTTSForExternalAudio(reason: \"interruption-began\", fromInterruption: true)"))
check("every latch clear resets the interruption tag",
      coord.components(separatedBy: "pausedByExternalAudio = false\n        externalPauseFromInterruption = false").count == 3)

print("")
if failures == 0 { print("✅ ALL PASSED") } else { print("❌ \(failures) FAILURE(S)"); exit(1) }
