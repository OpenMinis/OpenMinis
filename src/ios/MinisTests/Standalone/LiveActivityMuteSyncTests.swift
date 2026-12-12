// [T-la-mute-sync] The Live Activity's speaker button only paused the reply
// being read: the in-app capsule kept showing "not muted", and the next reply
// was read aloud again. The button now toggles the app's persisted
// VoiceOutputState.isMuted - the state the capsule's speaker button toggles -
// and the Live Activity shows that state, refreshed whenever it changes.
//
// Standalone: `cd src/ios/MinisTests/Standalone && swift LiveActivityMuteSyncTests.swift`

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

/// The body of `func <name>` up to the next `func ` declaration.
func body(_ source: String, _ name: String) -> String {
    guard let r = source.range(of: "func \(name)") else { return "" }
    let rest = source[r.upperBound...]
    let end = rest.range(of: "\n    func ")?.lowerBound ?? rest.endIndex
    return String(rest[..<end])
}

let state = src("Providers/Voice/VoiceProviderResolver.swift")
let intent = src("Shared/AudioTogglePlaybackIntent.swift")
let attrs = src("Shared/AgentActivityAttributes.swift")
let widget = src("AgentWidget/AgentLiveActivityWidget.swift")
let manager = src("Agent/Background/AgentLiveActivityManager.swift")
let bka = src("Agent/Background/BackgroundKeepAliveManager.swift")
check("sources found", ![state, intent, attrs, widget, manager, bka].contains { $0.isEmpty })

/// Port of VoiceOutputState's mute / read-aloud gate, the Live Activity's
/// audio fields (currentAudioState + withAudioState) and the start/end rule
/// in _audioStateChanged.
final class Model {
    var isEnabled = true
    var isMuted = false { didSet { persisted = isMuted; if isMuted { reading = false } } }
    var persisted = false
    var reading = false
    var paused = false
    var spoken: [String] = []
    var laPushes = 0
    var canPlay: Bool { isEnabled && !isMuted }

    func reply(_ text: String) {
        guard canPlay else { return }
        reading = true; spoken.append(text); reading = false
    }
    // The capsule's speaker button.
    func capsuleTap() { isMuted.toggle(); laPushes += 1 }
    // The Live Activity's speaker button (handleLiveActivityToggle).
    func liveActivityTap() {
        guard isEnabled else { return }
        isMuted.toggle(); laPushes += 1
    }
    // What the Live Activity shows.
    var laShowsButton: Bool { reading || (isEnabled && isMuted) }
    var laMuted: Bool { isMuted }
    func laKeepsAudioOnlyActivity(sessions: Int) -> Bool { reading || sessions > 0 }
}

print("Live Activity mute = in-app mute")
do {
    let m = Model()
    m.reading = true
    m.liveActivityTap()
    check("tap on the Live Activity mutes the app", m.isMuted)
    check("the mute is persisted", m.persisted)
    check("what was reading stops", !m.reading)
    check("the Live Activity shows muted", m.laMuted)
    m.reply("next reply")
    check("a later reply is not read aloud", m.spoken.isEmpty)
    m.capsuleTap()
    check("un-muting in the app clears the Live Activity's muted state", !m.laMuted)
    m.reply("after un-mute")
    check("replies are read again after un-muting", m.spoken == ["after un-mute"])
    check("each toggle pushes the Live Activity", m.laPushes == 2)
}

print("Visibility")
do {
    let m = Model()
    check("idle, not muted: no button", !m.laShowsButton)
    m.isMuted = true
    check("muted while idle: button stays so the user can un-mute", m.laShowsButton)
    check("muted while idle does not keep an audio-only activity", !m.laKeepsAudioOnlyActivity(sessions: 0))
    check("an Agent task keeps the activity (with the muted button)", m.laKeepsAudioOnlyActivity(sessions: 1))
    m.isEnabled = false
    check("read replies off: no button", !m.laShowsButton)
    let before = m.isMuted
    m.liveActivityTap()
    check("a tap with read replies off changes nothing", m.isMuted == before)
}

print("Source wiring")
let toggle = body(state, "handleLiveActivityToggle")
check("the Live Activity toggle flips isMuted", toggle.contains("isMuted.toggle()"))
check("the Live Activity toggle no longer pauses", !toggle.contains("togglePause()"))
check("the Live Activity toggle is gated on read replies being on", toggle.contains("guard isEnabled else { return }"))
check("the Live Activity toggle still bypasses the push throttle",
      toggle.contains("AgentLiveActivityManager.userAudioToggleSource"))
check("ContentState carries the mute", attrs.contains("var isAudioMuted: Bool = false"))
check("the widget pill shows the mute", widget.contains("AudioTogglePill(isMuted: state.isAudioMuted)")
      && widget.contains("isMuted ? \"speaker.slash.fill\" : \"speaker.wave.2.fill\""))
check("withAudioState writes the mute", manager.contains("s.isAudioMuted = audio.isMuted"))
check("the button shows while muted", manager.contains("isLoaded: v.isReadingAloud || (v.isEnabled && v.isMuted)"))
check("an audio-only activity ends when nothing is read", manager.contains("if !Self.isAudioActive() && sessions.isEmpty {"))
check("an in-app mute or read-replies change refreshes the Live Activity",
      bka.contains("VoiceOutputState.shared.$isMuted") && bka.contains("VoiceOutputState.shared.$isEnabled"))
check("the intent is titled as a mute", intent.contains("\"Mute or Unmute Narration\""))

print(failures == 0 ? "\nALL PASSED" : "\n\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
